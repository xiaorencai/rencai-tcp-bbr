#!/bin/sh
# rencai-tcp-bbr: Adaptive Linux TCP/BBR + FQ pacing tuner & iperf3 auto-calibrator
# Strictly POSIX sh compatible (dash, BusyBox ash, bash).
# Project: https://github.com/xiaorencai/rencai-tcp-bbr
# License: MIT

set -eu

RTB_VERSION="1.1.0"
RTB_SYSCTL_FILE="/etc/sysctl.d/99-rencai-tcp-bbr.conf"
RTB_MODULES_FILE="/etc/modules-load.d/rencai-tcp-bbr.conf"
RTB_BACKUP_DIR="/var/lib/rencai-tcp-bbr"
RTB_FQ_SCRIPT="/usr/local/sbin/rencai-tcp-fq.sh"
RTB_SYSTEMD_UNIT="/etc/systemd/system/rencai-tcp-fq.service"
RTB_OPENRC_SCRIPT="/etc/local.d/50-rencai-tcp-fq.start"
RTB_FQ_LIMIT=20000
RTB_FQ_FLOW_LIMIT=4096
RTB_FQ_BUCKETS=4096

# CLI defaults
OPT_MODE="apply"
OPT_BW=1000
OPT_RTT=80
OPT_MAXRATE=""
OPT_IPERF_TARGET=""
OPT_LISTEN_PORT="5201"
OPT_LISTEN_TIMEOUT=180
OPT_NO_P4="no"
OPT_DURATION=6
OPT_MAX_TRIALS=3
OPT_FORWARD="auto"
OPT_SWAP_REQ="no"
OPT_SWAP_MB=0
OPT_INSTALL_IPERF="no"
OPT_CLEANUP_IPERF="no"
OPT_NIC=""
OPT_PERSIST="yes"
OPT_YES="no"

# Host:port parser outputs
HP_HOST=""
HP_PORT=""

# Interactive prompt buffer
READ_VAL=""

# Active listen-mode cleanup handles
RTB_LISTEN_PID=""
RTB_WATCH_PID=""
RTB_TMP_L_OUT=""
RTB_TMP_L_SS=""

# Profile outputs (set by compute_profile)
PROF_TIER=""
PROF_BDP_BYTES=0
PROF_RMEM_MAX=0
PROF_WMEM_MAX=0
PROF_RMEM_CAP=0
PROF_WMEM_CAP=0
PROF_TCP_MEM=""
PROF_FILE_MAX=0
PROF_SOMAXCONN=0
PROF_SYN_BACKLOG=0
PROF_NETDEV_BACKLOG=0
PROF_TW_BUCKETS=0
PROF_SWAPPINESS=""
PROF_IPV6_ACCEPT_RA="no"
PROF_FORWARD=0

# Parsed iperf result globals
# shellcheck disable=SC2034
IPF_STATUS=""
IPF_SEND_MBPS=""
IPF_RECV_MBPS=""
IPF_SENT_MB=""
IPF_RETR=0
IPF_RETR_PCT=""
IPF_RETR_PCT_X100=0

# Parsed ss result globals
SS_MINRTT=""
SS_CWND=""
SS_BBR_BW=""
SS_DELIVERY=""
SS_REORD=""

log_info() {
    printf '[INFO] %s\n' "$*"
}

log_warn() {
    printf '[WARN] %s\n' "$*" >&2
}

log_err() {
    printf '[ERROR] %s\n' "$*" >&2
}

die() {
    log_err "$*"
    exit 1
}

is_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

round10() {
    _r10_val="$1"
    printf '%s\n' $(( ((_r10_val + 5) / 10) * 10 ))
}

clamp_int() {
    _ci_val="$1"
    _ci_min="$2"
    _ci_max="$3"
    if [ "$_ci_val" -lt "$_ci_min" ]; then
        printf '%s\n' "$_ci_min"
    elif [ "$_ci_val" -gt "$_ci_max" ]; then
        printf '%s\n' "$_ci_max"
    else
        printf '%s\n' "$_ci_val"
    fi
}

snap_buf_bytes() {
    _sb_target="$1"
    _sb_cap="$2"
    _sb_min="$3"
    _sb_chosen="$_sb_cap"
    for _sb_step in 8388608 16777216 33554432 67108864 134217728; do
        if [ "$_sb_step" -gt "$_sb_cap" ]; then
            break
        fi
        if [ "$_sb_step" -ge "$_sb_target" ]; then
            _sb_chosen="$_sb_step"
            break
        fi
    done
    if [ "$_sb_chosen" -lt "$_sb_min" ]; then
        _sb_chosen="$_sb_min"
    fi
    if [ "$_sb_chosen" -gt "$_sb_cap" ]; then
        _sb_chosen="$_sb_cap"
    fi
    printf '%s\n' "$_sb_chosen"
}

compute_profile() {
    _cp_ram="$1"
    _cp_bw="$2"
    _cp_rtt="$3"
    _cp_swap="$4"
    _cp_fwd="$5"
    _cp_ra="$6"

    if [ "$_cp_ram" -le 600 ]; then
        PROF_TIER="tiny"
        if [ "$_cp_bw" -le 300 ]; then
            PROF_RMEM_CAP=8388608
            PROF_WMEM_CAP=16777216
            PROF_TCP_MEM="12288 18432 24576"
        else
            PROF_RMEM_CAP=16777216
            PROF_WMEM_CAP=33554432
            PROF_TCP_MEM="16384 24576 32768"
        fi
        PROF_FILE_MAX=262144
        PROF_SOMAXCONN=4096
        PROF_SYN_BACKLOG=4096
        PROF_NETDEV_BACKLOG=4096
        PROF_TW_BUCKETS=16384
    elif [ "$_cp_ram" -le 1536 ]; then
        PROF_TIER="small"
        PROF_RMEM_CAP=33554432
        PROF_WMEM_CAP=67108864
        PROF_TCP_MEM="32768 49152 65536"
        PROF_FILE_MAX=524288
        PROF_SOMAXCONN=8192
        PROF_SYN_BACKLOG=8192
        PROF_NETDEV_BACKLOG=8192
        PROF_TW_BUCKETS=32768
    elif [ "$_cp_ram" -le 4096 ]; then
        PROF_TIER="medium"
        if [ "$_cp_ram" -gt 3000 ]; then
            PROF_RMEM_CAP=67108864
        else
            PROF_RMEM_CAP=33554432
        fi
        PROF_WMEM_CAP=67108864
        PROF_TCP_MEM=""
        PROF_FILE_MAX=1048576
        PROF_SOMAXCONN=16384
        PROF_SYN_BACKLOG=16384
        PROF_NETDEV_BACKLOG=16384
        PROF_TW_BUCKETS=65536
    else
        PROF_TIER="large"
        PROF_RMEM_CAP=67108864
        if [ "$_cp_bw" -ge 2500 ]; then
            PROF_WMEM_CAP=134217728
        else
            PROF_WMEM_CAP=67108864
        fi
        PROF_TCP_MEM=""
        PROF_FILE_MAX=2097152
        PROF_SOMAXCONN=32768
        PROF_SYN_BACKLOG=32768
        PROF_NETDEV_BACKLOG=32768
        PROF_TW_BUCKETS=131072
    fi

    # BDP = Mbps * 10^6 / 8 * (rtt / 1000) = Mbps * 125 * rtt (bytes)
    PROF_BDP_BYTES=$(( _cp_bw * 125 * _cp_rtt ))
    PROF_WMEM_MAX="$(snap_buf_bytes $(( PROF_BDP_BYTES * 4 )) "$PROF_WMEM_CAP" 8388608)"
    PROF_RMEM_MAX="$(snap_buf_bytes $(( PROF_BDP_BYTES * 3 )) "$PROF_RMEM_CAP" 8388608)"

    if [ "$_cp_swap" -gt 0 ]; then
        PROF_SWAPPINESS="10"
    else
        PROF_SWAPPINESS=""
    fi

    if [ "$_cp_fwd" = "1" ]; then
        PROF_FORWARD=1
    else
        PROF_FORWARD=0
    fi

    if [ "$PROF_FORWARD" -eq 1 ] && [ "$_cp_ra" = "yes" ]; then
        PROF_IPV6_ACCEPT_RA="yes"
    else
        PROF_IPV6_ACCEPT_RA="no"
    fi
}

parse_host_port() {
    _hp_raw="$1"
    _hp_def_port="${2:-5201}"
    HP_HOST=""
    HP_PORT=""
    [ -n "$_hp_raw" ] || return 1

    case "$_hp_raw" in
        \[*\]:*)
            _hp_h="${_hp_raw#\[}"
            _hp_h="${_hp_h%%\]:*}"
            _hp_p="${_hp_raw##*\]:}"
            ;;
        \[*\])
            _hp_h="${_hp_raw#\[}"
            _hp_h="${_hp_h%\]}"
            _hp_p="$_hp_def_port"
            ;;
        \[*|*\]*)
            return 1
            ;;
        *:*)
            _hp_colons="$(printf '%s' "$_hp_raw" | awk '{print gsub(/:/, ":")}')"
            if [ "$_hp_colons" -ge 2 ]; then
                # Bare IPv6 address without brackets
                _hp_h="$_hp_raw"
                _hp_p="$_hp_def_port"
            else
                _hp_h="${_hp_raw%:*}"
                _hp_p="${_hp_raw##*:}"
            fi
            ;;
        *)
            _hp_h="$_hp_raw"
            _hp_p="$_hp_def_port"
            ;;
    esac

    [ -n "$_hp_h" ] || return 1
    case "$_hp_h" in
        *[[:space:]]*) return 1 ;;
    esac
    is_uint "$_hp_p" || return 1
    if [ "$_hp_p" -lt 1 ] || [ "$_hp_p" -gt 65535 ]; then
        return 1
    fi
    HP_HOST="$_hp_h"
    HP_PORT="$_hp_p"
    return 0
}

parse_iperf_text() {
    _pi_role_mode="${1:-client}"
    _pi_out="$(awk -v mode="$_pi_role_mode" '
    function is_num(v) { return (v ~ /^[0-9]+(\.[0-9]+)?$/) }
    function to_mb(val, unit) {
        if (unit ~ /^G/) return val * 1024
        if (unit ~ /^K/) return val / 1024
        return val
    }
    function to_mbps(val, unit) {
        if (unit ~ /^G/) return val * 1000
        if (unit ~ /^K/) return val / 1000
        return val
    }
    BEGIN {
        s_retr = -1; s_mb = -1; s_mbps = ""; r_mbps = ""; r_mb = -1
        have_sum_s = 0; have_sum_r = 0
    }
    {
        role = $NF
        if (role != "sender" && role != "receiver") next
        is_sum = ($0 ~ /^\[SUM\]/)
        bytes_val = -1; rate_val = -1; retr_val = -1
        for (i = 1; i <= NF; i++) {
            if (($i == "MBytes" || $i == "GBytes" || $i == "KBytes") && i > 1 && is_num($(i-1))) {
                bytes_val = to_mb($(i-1) + 0, $i)
            }
            if (($i == "Mbits/sec" || $i == "Gbits/sec" || $i == "Kbits/sec") && i > 1 && is_num($(i-1))) {
                rate_val = to_mbps($(i-1) + 0, $i)
                if (i + 1 <= NF && $(i+1) ~ /^[0-9]+$/) {
                    retr_val = $(i+1) + 0
                }
            }
        }
        if (rate_val < 0) next
        if (role == "sender") {
            if (is_sum || !have_sum_s) {
                if (is_sum) have_sum_s = 1
                s_mb = bytes_val
                s_mbps = rate_val
                if (retr_val >= 0) s_retr = retr_val
                else if (is_sum || s_retr < 0) s_retr = 0
            }
        } else if (role == "receiver") {
            if (is_sum || !have_sum_r) {
                if (is_sum) have_sum_r = 1
                r_mb = bytes_val
                r_mbps = rate_val
            }
        }
    }
    END {
        if (mode == "server") {
            if (s_mbps == "" && r_mbps != "") {
                print "WRONG_DIR|receiver_only"
                exit 0
            }
            if (s_mbps == "") {
                print "ERR|missing_sender_summary"
                exit 0
            }
            if (s_retr < 0) s_retr = 0
            pct = 0
            if (s_mb > 0) {
                pct = (s_retr * 1428.0) / (s_mb * 1048576.0) * 100.0
            }
            printf "OK|%.1f|%.1f|%.1f|%d|%.2f\n", s_mbps, s_mbps, (s_mb > 0 ? s_mb : 0), s_retr, pct
            exit 0
        }
        if (s_mbps == "" || r_mbps == "") {
            print "ERR|missing_summary"
            exit 0
        }
        if (s_retr < 0) s_retr = 0
        pct = 0
        if (s_mb > 0) {
            pct = (s_retr * 1428.0) / (s_mb * 1048576.0) * 100.0
        }
        printf "OK|%.1f|%.1f|%.1f|%d|%.2f\n", s_mbps, r_mbps, (s_mb > 0 ? s_mb : 0), s_retr, pct
    }')"

    case "$_pi_out" in
        OK\|*)
            # shellcheck disable=SC2034
            IPF_STATUS="OK"
            _pi_rest="${_pi_out#OK|}"
            IPF_SEND_MBPS="${_pi_rest%%|*}"; _pi_rest="${_pi_rest#*|}"
            IPF_RECV_MBPS="${_pi_rest%%|*}"; _pi_rest="${_pi_rest#*|}"
            IPF_SENT_MB="${_pi_rest%%|*}"; _pi_rest="${_pi_rest#*|}"
            IPF_RETR="${_pi_rest%%|*}"; _pi_rest="${_pi_rest#*|}"
            IPF_RETR_PCT="$_pi_rest"
            IPF_RETR_PCT_X100="$(awk -v p="$IPF_RETR_PCT" 'BEGIN { printf "%d", (p * 100) + 0.5 }')"
            return 0
            ;;
        WRONG_DIR\|*)
            # shellcheck disable=SC2034
            IPF_STATUS="WRONG_DIR"
            IPF_SEND_MBPS=""
            IPF_RECV_MBPS=""
            IPF_SENT_MB=""
            IPF_RETR=0
            IPF_RETR_PCT=""
            IPF_RETR_PCT_X100=0
            return 2
            ;;
        *)
            # shellcheck disable=SC2034
            IPF_STATUS="ERR"
            IPF_SEND_MBPS=""
            IPF_RECV_MBPS=""
            IPF_SENT_MB=""
            IPF_RETR=0
            IPF_RETR_PCT=""
            IPF_RETR_PCT_X100=0
            return 1
            ;;
    esac
}

parse_ss_snapshot() {
    _ps_out="$(awk '
    /bbr / {
        line = $0
        sent = 0
        if (match(line, /bytes_sent:[0-9]+/)) {
            s = substr(line, RSTART + 11, RLENGTH - 11)
            sent = s + 0
        }
        if (sent >= best_sent) {
            best_sent = sent
            best_line = line
        }
    }
    END {
        if (best_line == "") {
            print "||||"
            exit 0
        }
        minrtt = ""; cwnd = ""; bbrbw = ""; deliv = ""; reord = ""
        if (match(best_line, /minrtt:[0-9.]+/)) {
            minrtt = substr(best_line, RSTART + 7, RLENGTH - 7)
        } else if (match(best_line, /rtt:[0-9.]+/)) {
            minrtt = substr(best_line, RSTART + 4, RLENGTH - 4)
        }
        if (match(best_line, /cwnd:[0-9]+/)) {
            cwnd = substr(best_line, RSTART + 5, RLENGTH - 5)
        }
        if (match(best_line, /bw:[0-9]+bps/)) {
            v = substr(best_line, RSTART + 3, RLENGTH - 6) + 0
            bbrbw = sprintf("%.1fM", v / 1000000)
        }
        if (match(best_line, /delivery_rate[ ]+[0-9]+bps/)) {
            seg = substr(best_line, RSTART, RLENGTH)
            sub(/^delivery_rate[ ]+/, "", seg)
            sub(/bps$/, "", seg)
            deliv = sprintf("%.1fM", (seg + 0) / 1000000)
        }
        if (match(best_line, /reordering:[0-9]+/)) {
            reord = substr(best_line, RSTART + 11, RLENGTH - 11)
        }
        printf "%s|%s|%s|%s|%s\n", minrtt, cwnd, bbrbw, deliv, reord
    }')"
    SS_MINRTT="${_ps_out%%|*}"; _ps_rest="${_ps_out#*|}"
    SS_CWND="${_ps_rest%%|*}"; _ps_rest="${_ps_rest#*|}"
    SS_BBR_BW="${_ps_rest%%|*}"; _ps_rest="${_ps_rest#*|}"
    SS_DELIVERY="${_ps_rest%%|*}"; _ps_rest="${_ps_rest#*|}"
    SS_REORD="$_ps_rest"
}

pick_next_rate() {
    _pn_step="$1"
    _pn_cur="$2"
    _pn_recv="$3"
    _pn_retr="$4"
    _pn_pct100="$5"
    _pn_ceil="$6"
    _pn_tried="$7"

    _pn_max_cap=$(( _pn_ceil * 120 / 100 ))
    if [ "$_pn_max_cap" -lt 1200 ]; then
        _pn_max_cap=1200
    fi
    if [ "$_pn_recv" -lt 20 ]; then
        printf '0\n'
        return 0
    fi

    _pn_cand=0
    if [ "$_pn_step" -eq 0 ]; then
        if [ "$_pn_pct100" -lt 10 ] && [ "$_pn_retr" -le 100 ]; then
            _pn_cand="$(round10 $(( _pn_recv * 108 / 100 )))"
        else
            _pn_cand="$(round10 $(( _pn_recv * 103 / 100 )))"
        fi
        _pn_cand="$(clamp_int "$_pn_cand" 50 "$_pn_max_cap")"
    else
        if [ "$_pn_pct100" -gt 20 ] || [ "$_pn_retr" -gt 1000 ]; then
            _pn_cand="$(round10 $(( _pn_cur * 93 / 100 )))"
            if [ "$_pn_cand" -ge "$_pn_cur" ] && [ "$_pn_cur" -gt 60 ]; then
                _pn_cand=$(( _pn_cur - 10 ))
            fi
            _pn_cand="$(clamp_int "$_pn_cand" 50 "$_pn_max_cap")"
        elif [ "$_pn_pct100" -le 5 ] && [ $(( _pn_recv * 100 )) -ge $(( _pn_cur * 92 )) ] && [ "$_pn_cur" -lt "$_pn_max_cap" ]; then
            _pn_cand=$(( _pn_cur + 50 ))
            _pn_cand="$(clamp_int "$_pn_cand" 50 "$_pn_max_cap")"
        else
            printf '0\n'
            return 0
        fi
    fi

    if [ "$_pn_cand" -eq "$_pn_cur" ]; then
        printf '0\n'
        return 0
    fi
    case ",${_pn_tried}," in
        *",${_pn_cand},"*) printf '0\n' ;;
        *) printf '%s\n' "$_pn_cand" ;;
    esac
}

is_better_result() {
    _ib_crecv="$1"
    _ib_cretr="$2"
    _ib_brecv="$3"
    _ib_bretr="$4"

    if [ "$_ib_brecv" -le 0 ]; then
        return 0
    fi
    if [ $(( _ib_crecv * 100 )) -ge $(( _ib_brecv * 104 )) ] && [ "$_ib_cretr" -le $(( _ib_bretr * 125 / 100 + 200 )) ]; then
        return 0
    fi
    if [ $(( _ib_cretr * 100 )) -le $(( _ib_bretr * 70 )) ] && [ $(( _ib_crecv * 100 )) -ge $(( _ib_brecv * 92 )) ]; then
        return 0
    fi
    if [ "$_ib_cretr" -lt 2000 ] && [ "$_ib_bretr" -lt 2000 ] && [ $(( _ib_crecv * 100 )) -gt $(( _ib_brecv * 101 )) ]; then
        return 0
    fi
    if [ $(( _ib_cretr * 100 )) -lt $(( _ib_bretr * 40 )) ] && [ $(( _ib_crecv * 100 )) -ge $(( _ib_brecv * 85 )) ]; then
        return 0
    fi
    return 1
}

float_to_int() {
    awk -v v="$1" 'BEGIN { printf "%d", (v + 0) + 0.5 }'
}

# Library guard for unit tests
if [ "${RENCAI_TCP_LIB_ONLY:-0}" = "1" ]; then
    # shellcheck disable=SC2317
    return 0 2>/dev/null || exit 0
fi

usage() {
    cat <<EOF
rencai-tcp-bbr v${RTB_VERSION} — Adaptive Linux TCP/BBR + FQ pacing tuner

Usage:
  tcp-tune.sh [OPTIONS]
  (Run with no arguments on a terminal to open the interactive Chinese menu)

Modes:
  --menu                 Open interactive Chinese menu (default on TTY with no args)
  --auto                 Auto-detect hardware, apply tailored sysctl & fq qdisc
  --iperf HOST[:PORT]    Active iperf3 calibration (default port: 5201; supports [IPv6]:port)
  --iperf-listen [PORT]  NAT reverse-listen calibration (VPS listens; home runs -R)
  --test HOST[:PORT]     Read-only iperf3 benchmark (no sysctl/tc modifications)
  --test-listen [PORT]   Read-only NAT reverse-listen iperf3 benchmark
  --status               Read-only report of current TCP/BBR/FQ & system status
  --dry-run              Print planned sysctl/tc/persistence changes without modifying system
  --rollback             Remove managed configs, restore latest backup, reset root qdisc

Options:
  --bw MBPS              Target bottleneck bandwidth in Mbps (default: 1000)
  --rtt MS               Expected RTT in ms (default: 80)
  --maxrate MBPS         Manual per-flow fq maxrate in Mbps (0 disables maxrate)
  --duration SEC         iperf3 trial duration in seconds (default: 6)
  --max-trials N         Max adaptive iperf3 calibration trials (default: 3)
  --listen-timeout SEC   Timeout waiting for each client in listen modes (default: 180)
  --no-p4                Skip final -P 4 check after calibration
  --forward              Enable IPv4/IPv6 forwarding (auto-protects IPv6 accept_ra=2)
  --no-forward           Disable IPv4/IPv6 forwarding
  --swap [SIZE_MB]       Create persistent /swapfile if Swap=0 and RAM <= 2048 MB (safe disk check)
  --install-iperf        Install iperf3 automatically if missing (used with iperf modes)
  --cleanup-iperf        Remove iperf3 installed by this run after iperf modes finish
  --nic IFACE            Override auto-detected primary network interface
  --no-persist           Apply runtime sysctl/qdisc only without writing boot persistence
  -y, --yes              Skip interactive confirmation prompt
  -h, --help             Show this help message
  -v, --version          Show version

Examples:
  sudo sh tcp-tune.sh
  sudo sh tcp-tune.sh --auto
  sudo sh tcp-tune.sh --dry-run
  sudo sh tcp-tune.sh --iperf example.com:5201 --install-iperf --cleanup-iperf -y
  sudo sh tcp-tune.sh --iperf-listen 5201 --install-iperf --cleanup-iperf
  sh tcp-tune.sh --test 203.0.113.10:5201
  sh tcp-tune.sh --status
  sudo sh tcp-tune.sh --rollback
EOF
}

parse_args() {
    OPT_EXPLICIT_MODE="no"
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --menu)
                OPT_MODE="menu"
                OPT_EXPLICIT_MODE="yes"
                shift
                ;;
            --auto)
                OPT_MODE="apply"
                OPT_EXPLICIT_MODE="yes"
                shift
                ;;
            --iperf)
                [ "$#" -ge 2 ] || die "--iperf requires HOST[:PORT]"
                OPT_MODE="iperf"
                OPT_EXPLICIT_MODE="yes"
                OPT_IPERF_TARGET="$2"
                shift 2
                ;;
            --iperf-listen)
                OPT_MODE="iperf-listen"
                OPT_EXPLICIT_MODE="yes"
                if [ "$#" -ge 2 ] && is_uint "$2"; then
                    OPT_LISTEN_PORT="$2"
                    if [ "$OPT_LISTEN_PORT" -lt 1 ] || [ "$OPT_LISTEN_PORT" -gt 65535 ]; then
                        die "Invalid --iperf-listen port: $2"
                    fi
                    shift 2
                else
                    OPT_LISTEN_PORT="5201"
                    shift
                fi
                ;;
            --test)
                [ "$#" -ge 2 ] || die "--test requires HOST[:PORT]"
                OPT_MODE="test"
                OPT_EXPLICIT_MODE="yes"
                OPT_IPERF_TARGET="$2"
                shift 2
                ;;
            --test-listen)
                OPT_MODE="test-listen"
                OPT_EXPLICIT_MODE="yes"
                if [ "$#" -ge 2 ] && is_uint "$2"; then
                    OPT_LISTEN_PORT="$2"
                    if [ "$OPT_LISTEN_PORT" -lt 1 ] || [ "$OPT_LISTEN_PORT" -gt 65535 ]; then
                        die "Invalid --test-listen port: $2"
                    fi
                    shift 2
                else
                    OPT_LISTEN_PORT="5201"
                    shift
                fi
                ;;
            --listen-timeout)
                [ "$#" -ge 2 ] || die "--listen-timeout requires SEC"
                if ! is_uint "$2" || [ "$2" -lt 10 ]; then
                    die "--listen-timeout must be an integer >= 10"
                fi
                OPT_LISTEN_TIMEOUT="$2"
                shift 2
                ;;
            --no-p4)
                OPT_NO_P4="yes"
                shift
                ;;
            --status)
                OPT_MODE="status"
                OPT_EXPLICIT_MODE="yes"
                shift
                ;;
            --dry-run)
                OPT_MODE="dry-run"
                OPT_EXPLICIT_MODE="yes"
                shift
                ;;
            --rollback)
                OPT_MODE="rollback"
                OPT_EXPLICIT_MODE="yes"
                shift
                ;;
            --bw)
                [ "$#" -ge 2 ] || die "--bw requires MBPS"
                if ! is_uint "$2" || [ "$2" -le 0 ]; then
                    die "--bw must be a positive integer"
                fi
                OPT_BW="$2"
                OPT_EXPLICIT_MODE="yes"
                shift 2
                ;;
            --rtt)
                [ "$#" -ge 2 ] || die "--rtt requires MS"
                if ! is_uint "$2" || [ "$2" -le 0 ]; then
                    die "--rtt must be a positive integer"
                fi
                OPT_RTT="$2"
                OPT_EXPLICIT_MODE="yes"
                shift 2
                ;;
            --maxrate)
                [ "$#" -ge 2 ] || die "--maxrate requires MBPS (or 0)"
                is_uint "$2" || die "--maxrate must be a non-negative integer"
                OPT_MAXRATE="$2"
                OPT_EXPLICIT_MODE="yes"
                shift 2
                ;;
            --duration)
                [ "$#" -ge 2 ] || die "--duration requires SEC"
                if ! is_uint "$2" || [ "$2" -lt 2 ]; then
                    die "--duration must be an integer >= 2"
                fi
                OPT_DURATION="$2"
                shift 2
                ;;
            --max-trials)
                [ "$#" -ge 2 ] || die "--max-trials requires N"
                if ! is_uint "$2" || [ "$2" -lt 0 ]; then
                    die "--max-trials must be a non-negative integer"
                fi
                OPT_MAX_TRIALS="$2"
                shift 2
                ;;
            --forward)
                OPT_FORWARD="1"
                OPT_EXPLICIT_MODE="yes"
                shift
                ;;
            --no-forward)
                OPT_FORWARD="0"
                OPT_EXPLICIT_MODE="yes"
                shift
                ;;
            --swap)
                OPT_SWAP_REQ="yes"
                OPT_EXPLICIT_MODE="yes"
                if [ "$#" -ge 2 ] && is_uint "$2"; then
                    OPT_SWAP_MB="$2"
                    shift 2
                else
                    OPT_SWAP_MB=0
                    shift
                fi
                ;;
            --install-iperf)
                OPT_INSTALL_IPERF="yes"
                shift
                ;;
            --cleanup-iperf)
                OPT_CLEANUP_IPERF="yes"
                shift
                ;;
            --nic)
                [ "$#" -ge 2 ] || die "--nic requires IFACE"
                OPT_NIC="$2"
                OPT_EXPLICIT_MODE="yes"
                shift 2
                ;;
            --no-persist)
                OPT_PERSIST="no"
                OPT_EXPLICIT_MODE="yes"
                shift
                ;;
            -y|--yes)
                OPT_YES="yes"
                OPT_EXPLICIT_MODE="yes"
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            -v|--version)
                printf '%s\n' "$RTB_VERSION"
                exit 0
                ;;
            *)
                die "Unknown option: $1 (try --help)"
                ;;
        esac
    done
}

# Environment detection helpers
detect_os() {
    if [ -r /etc/os-release ]; then
        OS_NAME="$(awk -F= '/^PRETTY_NAME=/{v=$2; gsub(/^"|"/,"",v); print v; exit}' /etc/os-release)"
    else
        OS_NAME="Linux"
    fi
}

detect_init() {
    if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
        INIT_SYS="systemd"
    elif command -v rc-update >/dev/null 2>&1 && command -v rc-service >/dev/null 2>&1; then
        INIT_SYS="openrc"
    else
        INIT_SYS="none"
    fi
}

detect_kernel_ok() {
    KERNEL_VER="$(uname -r)"
    _dk_maj="${KERNEL_VER%%.*}"
    _dk_rest="${KERNEL_VER#*.}"
    _dk_min="${_dk_rest%%.*}"
    _dk_min="${_dk_min%%-*}"
    if ! is_uint "$_dk_maj" || ! is_uint "$_dk_min"; then
        return 1
    fi
    if [ "$_dk_maj" -gt 4 ] || { [ "$_dk_maj" -eq 4 ] && [ "$_dk_min" -ge 9 ]; }; then
        return 0
    fi
    return 1
}

detect_hw() {
    RAM_KB="$(awk '/^MemTotal:/{print $2; exit}' /proc/meminfo 2>/dev/null || printf '0')"
    RAM_MB=$(( RAM_KB / 1024 ))
    SWAP_KB="$(awk '/^SwapTotal:/{print $2; exit}' /proc/meminfo 2>/dev/null || printf '0')"
    SWAP_MB=$(( SWAP_KB / 1024 ))
    CPUS="$(getconf _NPROCESSORS_ONLN 2>/dev/null || awk '/^processor/{c++} END{print c+0}' /proc/cpuinfo 2>/dev/null || printf '1')"
    [ "$CPUS" -gt 0 ] || CPUS=1
}

detect_nic() {
    if [ -n "$OPT_NIC" ]; then
        PRIMARY_NIC="$OPT_NIC"
    elif command -v ip >/dev/null 2>&1; then
        PRIMARY_NIC="$(ip -o -4 route show to default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' || true)"
        if [ -z "$PRIMARY_NIC" ]; then
            PRIMARY_NIC="$(ip -o -6 route show to default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' || true)"
        fi
    else
        PRIMARY_NIC=""
    fi

    if [ -n "$PRIMARY_NIC" ] && [ -d "/sys/class/net/${PRIMARY_NIC}/queues" ]; then
        TX_QUEUES=0
        for _tq in "/sys/class/net/${PRIMARY_NIC}/queues"/tx-*; do
            [ -e "$_tq" ] && TX_QUEUES=$(( TX_QUEUES + 1 ))
        done
        [ "$TX_QUEUES" -gt 0 ] || TX_QUEUES=1
    else
        TX_QUEUES=1
    fi
}

detect_forward_state() {
    if [ "$OPT_FORWARD" = "1" ] || [ "$OPT_FORWARD" = "0" ]; then
        EFFECTIVE_FWD="$OPT_FORWARD"
    elif [ -r /proc/sys/net/ipv4/ip_forward ]; then
        EFFECTIVE_FWD="$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || printf '0')"
        [ "$EFFECTIVE_FWD" = "1" ] || EFFECTIVE_FWD=0
    else
        EFFECTIVE_FWD=0
    fi
}

detect_ipv6_ra() {
    HAS_IPV6_RA="no"
    if [ ! -e /proc/sys/net/ipv6/conf/all/accept_ra ] || [ -z "$PRIMARY_NIC" ]; then
        return 0
    fi
    if command -v ip >/dev/null 2>&1; then
        _v6def="$(ip -6 route show default dev "$PRIMARY_NIC" 2>/dev/null || true)"
        case "$_v6def" in
            *"proto ra"*|*"via fe80::"*)
                HAS_IPV6_RA="yes"
                return 0
                ;;
        esac
        _v6glob="$(ip -6 addr show dev "$PRIMARY_NIC" scope global 2>/dev/null || true)"
        if [ -n "$_v6glob" ]; then
            HAS_IPV6_RA="yes"
        fi
    fi
}

check_container_readonly() {
    _cc_is_ct="no"
    if [ -f /.dockerenv ] || [ -f /proc/user_beancounters ]; then
        _cc_is_ct="yes"
    elif command -v systemd-detect-virt >/dev/null 2>&1; then
        if systemd-detect-virt --container --quiet 2>/dev/null; then
            _cc_is_ct="yes"
        fi
    fi
    if [ "$_cc_is_ct" = "yes" ]; then
        log_warn "Container environment detected; kernel TCP sysctl/qdisc changes may be restricted."
    fi
    if [ ! -w /proc/sys/net/ipv4/tcp_congestion_control ] 2>/dev/null; then
        if [ "$OPT_MODE" != "dry-run" ] && [ "$OPT_MODE" != "status" ]; then
            die "/proc/sys/net/ipv4/tcp_congestion_control is not writable (unprivileged container or missing root?)."
        fi
    fi
}

ensure_root() {
    if [ "$(id -u)" -ne 0 ]; then
        die "This mode requires root privileges. Re-run with sudo or use --dry-run / --status."
    fi
}

load_bbr_fq_modules() {
    if command -v modprobe >/dev/null 2>&1; then
        modprobe tcp_bbr 2>/dev/null || true
        modprobe sch_fq 2>/dev/null || true
    fi
    if [ -r /proc/sys/net/ipv4/tcp_available_congestion_control ]; then
        _avail="$(cat /proc/sys/net/ipv4/tcp_available_congestion_control)"
        case " $_avail " in
            *" bbr "*) ;;
            *)
                if [ "$OPT_MODE" = "dry-run" ]; then
                    log_warn "bbr is not currently loaded (available: ${_avail}). Kernel may load tcp_bbr as root."
                else
                    die "BBR congestion control is unavailable in this kernel (available: ${_avail})."
                fi
                ;;
        esac
    fi
}

emit_sysctl_if_exists() {
    _es_key="$1"
    _es_val="$2"
    _es_path="/proc/sys/$(printf '%s' "$_es_key" | tr '.' '/')"
    if [ "$OPT_MODE" = "dry-run" ]; then
        if [ -e "$_es_path" ] || [ "$_es_key" = "net.core.default_qdisc" ] || [ "$_es_key" = "net.ipv4.tcp_congestion_control" ]; then
            printf '%s = %s\n' "$_es_key" "$_es_val"
        fi
    else
        if [ -e "$_es_path" ]; then
            printf '%s = %s\n' "$_es_key" "$_es_val"
        fi
    fi
}

generate_sysctl_content() {
    printf '# Generated by rencai-tcp-bbr v%s\n' "$RTB_VERSION"
    printf '# Profile: tier=%s ram=%sMB swap=%sMB bw=%sMbps rtt=%sms bdp=%sB nic=%s\n' \
        "$PROF_TIER" "$RAM_MB" "$SWAP_MB" "$OPT_BW" "$OPT_RTT" "$PROF_BDP_BYTES" "${PRIMARY_NIC:-unknown}"
    printf '\n'
    emit_sysctl_if_exists "fs.file-max" "$PROF_FILE_MAX"
    emit_sysctl_if_exists "net.core.default_qdisc" "fq"
    emit_sysctl_if_exists "net.ipv4.tcp_congestion_control" "bbr"
    emit_sysctl_if_exists "net.core.rmem_max" "$PROF_RMEM_MAX"
    emit_sysctl_if_exists "net.core.wmem_max" "$PROF_WMEM_MAX"
    emit_sysctl_if_exists "net.core.rmem_default" "262144"
    emit_sysctl_if_exists "net.core.wmem_default" "262144"
    emit_sysctl_if_exists "net.ipv4.tcp_rmem" "4096 87380 ${PROF_RMEM_MAX}"
    emit_sysctl_if_exists "net.ipv4.tcp_wmem" "4096 131072 ${PROF_WMEM_MAX}"
    if [ -n "$PROF_TCP_MEM" ]; then
        emit_sysctl_if_exists "net.ipv4.tcp_mem" "$PROF_TCP_MEM"
    fi
    emit_sysctl_if_exists "net.core.somaxconn" "$PROF_SOMAXCONN"
    emit_sysctl_if_exists "net.ipv4.tcp_max_syn_backlog" "$PROF_SYN_BACKLOG"
    emit_sysctl_if_exists "net.core.netdev_max_backlog" "$PROF_NETDEV_BACKLOG"
    emit_sysctl_if_exists "net.ipv4.tcp_max_tw_buckets" "$PROF_TW_BUCKETS"
    emit_sysctl_if_exists "net.ipv4.ip_local_port_range" "1024 65535"
    emit_sysctl_if_exists "net.ipv4.tcp_tw_reuse" "1"
    emit_sysctl_if_exists "net.ipv4.tcp_fin_timeout" "15"
    emit_sysctl_if_exists "net.ipv4.tcp_rfc1337" "1"
    emit_sysctl_if_exists "net.ipv4.tcp_syncookies" "1"
    emit_sysctl_if_exists "net.ipv4.tcp_abort_on_overflow" "0"
    emit_sysctl_if_exists "net.ipv4.tcp_window_scaling" "1"
    emit_sysctl_if_exists "net.ipv4.tcp_adv_win_scale" "2"
    emit_sysctl_if_exists "net.ipv4.tcp_moderate_rcvbuf" "1"
    emit_sysctl_if_exists "net.ipv4.tcp_sack" "1"
    emit_sysctl_if_exists "net.ipv4.tcp_timestamps" "1"
    emit_sysctl_if_exists "net.ipv4.tcp_frto" "2"
    emit_sysctl_if_exists "net.ipv4.tcp_mtu_probing" "1"
    emit_sysctl_if_exists "net.ipv4.tcp_slow_start_after_idle" "0"
    emit_sysctl_if_exists "net.ipv4.tcp_fastopen" "3"
    emit_sysctl_if_exists "net.ipv4.tcp_notsent_lowat" "524288"
    emit_sysctl_if_exists "net.ipv4.tcp_no_metrics_save" "1"
    emit_sysctl_if_exists "net.ipv4.tcp_ecn" "0"
    emit_sysctl_if_exists "net.ipv4.tcp_reordering" "16"
    emit_sysctl_if_exists "net.ipv4.tcp_max_reordering" "600"
    emit_sysctl_if_exists "net.ipv4.tcp_keepalive_time" "300"
    emit_sysctl_if_exists "net.ipv4.tcp_keepalive_intvl" "30"
    emit_sysctl_if_exists "net.ipv4.tcp_keepalive_probes" "5"
    emit_sysctl_if_exists "net.ipv4.udp_rmem_min" "16384"
    emit_sysctl_if_exists "net.ipv4.udp_wmem_min" "16384"
    emit_sysctl_if_exists "net.ipv4.conf.all.rp_filter" "2"
    emit_sysctl_if_exists "net.ipv4.conf.default.rp_filter" "2"
    emit_sysctl_if_exists "net.ipv4.conf.all.route_localnet" "0"
    emit_sysctl_if_exists "net.ipv4.ip_forward" "$PROF_FORWARD"
    emit_sysctl_if_exists "net.ipv6.conf.all.forwarding" "$PROF_FORWARD"
    if [ "$PROF_FORWARD" -eq 1 ]; then
        emit_sysctl_if_exists "net.ipv6.conf.default.forwarding" "1"
    fi
    if [ "$PROF_IPV6_ACCEPT_RA" = "yes" ]; then
        emit_sysctl_if_exists "net.ipv6.conf.all.accept_ra" "2"
        emit_sysctl_if_exists "net.ipv6.conf.default.accept_ra" "2"
        if [ -n "$PRIMARY_NIC" ]; then
            emit_sysctl_if_exists "net.ipv6.conf.${PRIMARY_NIC}.accept_ra" "2"
        fi
    fi
    if [ -n "$PROF_SWAPPINESS" ]; then
        emit_sysctl_if_exists "vm.swappiness" "$PROF_SWAPPINESS"
    fi
}

backup_existing_configs() {
    _bk_ts="$(date -u +%Y%m%d%H%M%S)"
    _bk_path="${RTB_BACKUP_DIR}/${_bk_ts}"
    mkdir -p "$_bk_path"
    chmod 700 "$RTB_BACKUP_DIR" "$_bk_path"
    if [ -f "$RTB_SYSCTL_FILE" ]; then
        cp -a "$RTB_SYSCTL_FILE" "$_bk_path/"
    fi
    if [ -f "$RTB_MODULES_FILE" ]; then
        cp -a "$RTB_MODULES_FILE" "$_bk_path/"
    fi
    for _bk_f in /etc/sysctl.d/*.conf; do
        [ -f "$_bk_f" ] || continue
        [ "$_bk_f" = "$RTB_SYSCTL_FILE" ] && continue
        if grep -qE '^[[:space:]]*net\.ipv4\.tcp_congestion_control[[:space:]]*=|^[[:space:]]*net\.core\.default_qdisc[[:space:]]*=' "$_bk_f" 2>/dev/null; then
            mkdir -p "$_bk_path/conflicts"
            cp -a "$_bk_f" "$_bk_path/conflicts/"
        fi
    done
    printf '%s\n' "$_bk_path" > "${RTB_BACKUP_DIR}/latest"
    log_info "Backed up existing sysctl/module configs to ${_bk_path}"
}

apply_sysctl_runtime_or_persist() {
    _as_content="$(generate_sysctl_content)"
    if [ "$OPT_PERSIST" = "yes" ]; then
        mkdir -p /etc/sysctl.d /etc/modules-load.d
        printf '%s\n' "$_as_content" > "$RTB_SYSCTL_FILE"
        chmod 644 "$RTB_SYSCTL_FILE"
        cat > "$RTB_MODULES_FILE" <<EOF
tcp_bbr
sch_fq
EOF
        chmod 644 "$RTB_MODULES_FILE"
        if sysctl -p "$RTB_SYSCTL_FILE" >/dev/null 2>&1; then
            log_info "Applied ${RTB_SYSCTL_FILE}"
        else
            log_warn "Some sysctl keys reported warnings; running sysctl --system to inspect."
            sysctl -p "$RTB_SYSCTL_FILE" || true
        fi
    else
        _as_tmp="$(mktemp /tmp/rencai-tcp-bbr.XXXXXX)"
        printf '%s\n' "$_as_content" > "$_as_tmp"
        sysctl -p "$_as_tmp" >/dev/null 2>&1 || sysctl -p "$_as_tmp" || true
        rm -f "$_as_tmp"
        log_info "Applied runtime sysctl profile (--no-persist)"
    fi
}

maybe_setup_swap() {
    if [ "$OPT_SWAP_REQ" != "yes" ]; then
        return 0
    fi
    if [ "$SWAP_MB" -gt 0 ]; then
        log_info "Swap already active (${SWAP_MB} MB); skipping swap creation."
        return 0
    fi
    if [ "$RAM_MB" -gt 2048 ] && [ "$OPT_SWAP_MB" -eq 0 ]; then
        log_info "RAM is ${RAM_MB} MB (> 2048 MB); skipping automatic swap creation."
        return 0
    fi
    _sw_mb="$OPT_SWAP_MB"
    if [ "$_sw_mb" -eq 0 ]; then
        if [ "$RAM_MB" -le 1024 ]; then
            _sw_mb=1024
        else
            _sw_mb=2048
        fi
    fi
    _sw_free_kb="$(df -Pk / | awk 'NR==2{print $4}')"
    _sw_free_mb=$(( _sw_free_kb / 1024 ))
    _sw_need_mb=$(( _sw_mb + 1024 ))
    if [ "$_sw_free_mb" -lt "$_sw_need_mb" ]; then
        log_warn "Insufficient free disk on / (${_sw_free_mb} MB free, need >= ${_sw_need_mb} MB); skipping swapfile creation."
        return 0
    fi
    if [ -e /swapfile ]; then
        log_warn "/swapfile already exists; skipping swap creation."
        return 0
    fi
    log_info "Creating ${_sw_mb} MB persistent /swapfile..."
    if command -v fallocate >/dev/null 2>&1; then
        fallocate -l "${_sw_mb}M" /swapfile || dd if=/dev/zero of=/swapfile bs=1M count="$_sw_mb" status=none
    else
        dd if=/dev/zero of=/swapfile bs=1M count="$_sw_mb"
    fi
    chmod 600 /swapfile
    mkswap /swapfile >/dev/null
    swapon /swapfile
    if ! grep -q '^/swapfile ' /etc/fstab 2>/dev/null; then
        printf '/swapfile none swap sw 0 0\n' >> /etc/fstab
    fi
    SWAP_MB="$_sw_mb"
    log_info "Swapfile active (${SWAP_MB} MB) and persisted in /etc/fstab."
}

fq_rate_arg() {
    _fr_rate="$1"
    if [ -n "$_fr_rate" ] && [ "$_fr_rate" != "0" ]; then
        printf 'maxrate %smbit' "$_fr_rate"
    else
        printf ''
    fi
}

apply_fq_qdisc() {
    _af_nic="$1"
    _af_rate="$2"
    if [ -z "$_af_nic" ]; then
        log_warn "No primary network interface detected; skipping tc fq configuration."
        return 0
    fi
    if ! command -v tc >/dev/null 2>&1; then
        log_warn "'tc' (iproute2) not found; skipping fq pacing configuration."
        return 0
    fi

    _af_rarg="$(fq_rate_arg "$_af_rate")"
    _af_nq=0
    if [ -d "/sys/class/net/${_af_nic}/queues" ]; then
        for _af_qdir in "/sys/class/net/${_af_nic}/queues"/tx-*; do
            [ -e "$_af_qdir" ] && _af_nq=$(( _af_nq + 1 ))
        done
    fi

    if [ "$_af_nq" -gt 1 ]; then
        if tc qdisc replace dev "$_af_nic" root handle 1: mq 2>/dev/null; then
            _af_ok=1
            _af_i=1
            while [ "$_af_i" -le "$_af_nq" ]; do
                if [ -n "$_af_rarg" ]; then
                    # shellcheck disable=SC2086
                    tc qdisc replace dev "$_af_nic" parent "1:${_af_i}" fq limit "$RTB_FQ_LIMIT" flow_limit "$RTB_FQ_FLOW_LIMIT" buckets "$RTB_FQ_BUCKETS" $_af_rarg 2>/dev/null || _af_ok=0
                else
                    tc qdisc replace dev "$_af_nic" parent "1:${_af_i}" fq limit "$RTB_FQ_LIMIT" flow_limit "$RTB_FQ_FLOW_LIMIT" buckets "$RTB_FQ_BUCKETS" 2>/dev/null || _af_ok=0
                fi
                _af_i=$(( _af_i + 1 ))
            done
            if [ "$_af_ok" -eq 1 ]; then
                log_info "Applied mq(${_af_nq}) + fq on ${_af_nic} (${_af_rarg:-no maxrate})"
                return 0
            fi
        fi
    fi

    if [ -n "$_af_rarg" ]; then
        # shellcheck disable=SC2086
        tc qdisc replace dev "$_af_nic" root fq limit "$RTB_FQ_LIMIT" flow_limit "$RTB_FQ_FLOW_LIMIT" buckets "$RTB_FQ_BUCKETS" $_af_rarg
    else
        tc qdisc replace dev "$_af_nic" root fq limit "$RTB_FQ_LIMIT" flow_limit "$RTB_FQ_FLOW_LIMIT" buckets "$RTB_FQ_BUCKETS"
    fi
    log_info "Applied root fq on ${_af_nic} (${_af_rarg:-no maxrate})"
}

write_fq_runner_body() {
    _wf_nic_def="$1"
    _wf_rate="$2"
    _wf_rarg="$(fq_rate_arg "$_wf_rate")"
    cat <<EOF
#!/bin/sh
# Generated by rencai-tcp-bbr v${RTB_VERSION}
set -eu
IP_BIN="\$(command -v ip || printf '/sbin/ip')"
TC_BIN="\$(command -v tc || printf '/sbin/tc')"
[ -x "\$IP_BIN" ] || exit 0
[ -x "\$TC_BIN" ] || exit 0

NIC="\$( "\$IP_BIN" -o -4 route show to default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if(\$i=="dev"){print \$(i+1); exit}}' || true )"
[ -n "\$NIC" ] || NIC="${_wf_nic_def}"
[ -n "\$NIC" ] || exit 0

NQ=0
if [ -d "/sys/class/net/\${NIC}/queues" ]; then
    for qd in "/sys/class/net/\${NIC}/queues"/tx-*; do
        [ -e "\$qd" ] && NQ=\$(( NQ + 1 ))
    done
fi

if [ "\$NQ" -gt 1 ] && "\$TC_BIN" qdisc replace dev "\$NIC" root handle 1: mq 2>/dev/null; then
    OK=1
    i=1
    while [ "\$i" -le "\$NQ" ]; do
        "\$TC_BIN" qdisc replace dev "\$NIC" parent "1:\${i}" fq limit ${RTB_FQ_LIMIT} flow_limit ${RTB_FQ_FLOW_LIMIT} buckets ${RTB_FQ_BUCKETS} ${_wf_rarg} 2>/dev/null || OK=0
        i=\$(( i + 1 ))
    done
    [ "\$OK" -eq 1 ] && exit 0
fi

"\$TC_BIN" qdisc replace dev "\$NIC" root fq limit ${RTB_FQ_LIMIT} flow_limit ${RTB_FQ_FLOW_LIMIT} buckets ${RTB_FQ_BUCKETS} ${_wf_rarg}
EOF
}

persist_fq_service() {
    _pf_nic="$1"
    _pf_rate="$2"
    if [ "$OPT_PERSIST" != "yes" ]; then
        return 0
    fi
    if [ -z "$_pf_nic" ] || ! command -v tc >/dev/null 2>&1; then
        return 0
    fi
    case "$INIT_SYS" in
        systemd)
            mkdir -p /usr/local/sbin /etc/systemd/system
            write_fq_runner_body "$_pf_nic" "$_pf_rate" > "$RTB_FQ_SCRIPT"
            chmod 755 "$RTB_FQ_SCRIPT"
            cat > "$RTB_SYSTEMD_UNIT" <<EOF
[Unit]
Description=Apply tuned fq per-flow pacing qdisc on primary NIC (rencai-tcp-bbr)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${RTB_FQ_SCRIPT}
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
            chmod 644 "$RTB_SYSTEMD_UNIT"
            systemctl daemon-reload
            systemctl enable rencai-tcp-fq.service >/dev/null
            systemctl restart rencai-tcp-fq.service
            log_info "Persisted fq pacing via systemd (rencai-tcp-fq.service)"
            ;;
        openrc)
            mkdir -p /etc/local.d
            write_fq_runner_body "$_pf_nic" "$_pf_rate" > "$RTB_OPENRC_SCRIPT"
            chmod 755 "$RTB_OPENRC_SCRIPT"
            rc-update add local default >/dev/null 2>&1 || true
            rc-service local restart >/dev/null 2>&1 || rc-service local start >/dev/null 2>&1 || true
            log_info "Persisted fq pacing via OpenRC (${RTB_OPENRC_SCRIPT})"
            ;;
        *)
            log_warn "Unsupported init system; fq qdisc applied at runtime only (not persisted)."
            ;;
    esac
}

# iperf3 package management
IPERF_INSTALLED_BY_US="no"

install_iperf_pkg() {
    if command -v iperf3 >/dev/null 2>&1; then
        return 0
    fi
    if [ "$OPT_INSTALL_IPERF" != "yes" ]; then
        die "iperf3 is not installed. Install it manually or pass --install-iperf."
    fi
    log_info "Installing temporary iperf3 package..."
    if command -v apt-get >/dev/null 2>&1; then
        apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq iperf3 >/dev/null
        PKG_MGR="apt"
    elif command -v apk >/dev/null 2>&1; then
        apk add --no-cache iperf3 >/dev/null
        PKG_MGR="apk"
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y -q iperf3 >/dev/null
        PKG_MGR="dnf"
    elif command -v yum >/dev/null 2>&1; then
        yum install -y -q iperf3 >/dev/null
        PKG_MGR="yum"
    elif command -v pacman >/dev/null 2>&1; then
        pacman -Sy --noconfirm iperf3 >/dev/null
        PKG_MGR="pacman"
    else
        die "No supported package manager found to install iperf3."
    fi
    IPERF_INSTALLED_BY_US="yes"
}

cleanup_iperf_pkg() {
    if [ "$OPT_CLEANUP_IPERF" != "yes" ] || [ "$IPERF_INSTALLED_BY_US" != "yes" ]; then
        return 0
    fi
    log_info "Removing temporary iperf3 package..."
    case "${PKG_MGR:-}" in
        apt)
            DEBIAN_FRONTEND=noninteractive apt-get purge -y -qq iperf3 >/dev/null 2>&1 || true
            apt-get clean >/dev/null 2>&1 || true
            ;;
        apk)
            apk del iperf3 >/dev/null 2>&1 || true
            rm -f /var/cache/apk/* 2>/dev/null || true
            ;;
        dnf) dnf remove -y -q iperf3 >/dev/null 2>&1 || true ;;
        yum) yum remove -y -q iperf3 >/dev/null 2>&1 || true ;;
        pacman) pacman -Rns --noconfirm iperf3 >/dev/null 2>&1 || true ;;
    esac
}

run_iperf_once() {
    _ri_host="$1"
    _ri_port="$2"
    _ri_dur="$3"
    _ri_par="$4"
    _ri_ss_file="$(mktemp /tmp/rtb-ss.XXXXXX)"
    _ri_out_file="$(mktemp /tmp/rtb-ipf.XXXXXX)"
    _ri_ss_delay=$(( _ri_dur / 2 + 1 ))
    if [ "$_ri_ss_delay" -ge "$_ri_dur" ]; then
        _ri_ss_delay=2
    fi

    _ri_ss_pid=""
    if command -v ss >/dev/null 2>&1; then
        (
            sleep "$_ri_ss_delay"
            ss -tin "dport = :${_ri_port}" > "$_ri_ss_file" 2>/dev/null || true
        ) &
        _ri_ss_pid="$!"
    fi

    _ri_rc=0
    if [ "$_ri_par" -gt 1 ]; then
        iperf3 -c "$_ri_host" -p "$_ri_port" -t "$_ri_dur" -P "$_ri_par" -f m > "$_ri_out_file" 2>&1 || _ri_rc=$?
    else
        iperf3 -c "$_ri_host" -p "$_ri_port" -t "$_ri_dur" -P 1 -f m > "$_ri_out_file" 2>&1 || _ri_rc=$?
    fi

    if [ -n "$_ri_ss_pid" ]; then
        wait "$_ri_ss_pid" 2>/dev/null || true
    fi

    _ri_ok=1
    if [ "$_ri_rc" -eq 0 ] && parse_iperf_text < "$_ri_out_file"; then
        _ri_ok=0
    else
        log_warn "iperf3 run failed (rc=${_ri_rc}): $(head -n 5 "$_ri_out_file" | tr '\n' ' ')"
    fi
    if [ -s "$_ri_ss_file" ]; then
        parse_ss_snapshot < "$_ri_ss_file"
    else
        SS_MINRTT=""; SS_CWND=""; SS_BBR_BW=""; SS_DELIVERY=""; SS_REORD=""
    fi
    rm -f "$_ri_ss_file" "$_ri_out_file"
    return "$_ri_ok"
}

run_iperf_calibration() {
    if ! parse_host_port "$OPT_IPERF_TARGET" "5201"; then
        die "Invalid --iperf target: ${OPT_IPERF_TARGET} (expected HOST[:PORT] or [IPv6]:PORT)"
    fi
    _rc_host="$HP_HOST"
    _rc_port="$HP_PORT"

    install_iperf_pkg
    trap 'cleanup_iperf_pkg' EXIT

    log_info "Applying baseline sysctl & unthrottled fq before calibration..."
    backup_existing_configs
    compute_profile "$RAM_MB" "$OPT_BW" "$OPT_RTT" "$SWAP_MB" "$EFFECTIVE_FWD" "$HAS_IPV6_RA"
    apply_sysctl_runtime_or_persist
    apply_fq_qdisc "$PRIMARY_NIC" "0"

    log_info "Running baseline iperf3 (-P 1, ${OPT_DURATION}s) -> ${_rc_host}:${_rc_port}"
    if ! run_iperf_once "$_rc_host" "$_rc_port" "$OPT_DURATION" 1; then
        cleanup_iperf_pkg
        trap - EXIT
        die "Baseline iperf3 failed; check server reachability and port."
    fi
    _rc_base_recv_int="$(float_to_int "$IPF_RECV_MBPS")"
    log_info "BASELINE  (no maxrate): send=${IPF_SEND_MBPS}M recv=${IPF_RECV_MBPS}M sent=${IPF_SENT_MB}MB retr=${IPF_RETR} (${IPF_RETR_PCT}%) minrtt=${SS_MINRTT:-n/a}ms bw=${SS_BBR_BW:-n/a} deliv=${SS_DELIVERY:-n/a} cwnd=${SS_CWND:-n/a} reord=${SS_REORD:-n/a}"

    # Refine BDP sysctl buffers from measured RTT & throughput
    if [ -n "$SS_MINRTT" ]; then
        _rc_meas_rtt="$(float_to_int "$SS_MINRTT")"
        if [ "$_rc_meas_rtt" -gt 0 ]; then
            OPT_RTT="$_rc_meas_rtt"
        fi
    fi
    if [ "$_rc_base_recv_int" -gt 0 ]; then
        OPT_BW="$_rc_base_recv_int"
    fi
    compute_profile "$RAM_MB" "$OPT_BW" "$OPT_RTT" "$SWAP_MB" "$EFFECTIVE_FWD" "$HAS_IPV6_RA"
    apply_sysctl_runtime_or_persist

    _rc_best_rate="0"
    _rc_best_recv="$_rc_base_recv_int"
    _rc_best_retr="$IPF_RETR"
    _rc_cur_rate=0
    _rc_cur_recv="$_rc_base_recv_int"
    _rc_cur_retr="$IPF_RETR"
    _rc_cur_pct100="$IPF_RETR_PCT_X100"
    _rc_tried=""

    _rc_step=0
    while [ "$_rc_step" -lt "$OPT_MAX_TRIALS" ]; do
        _rc_next="$(pick_next_rate "$_rc_step" "$_rc_cur_rate" "$_rc_cur_recv" "$_rc_cur_retr" "$_rc_cur_pct100" "$OPT_BW" "$_rc_tried")"
        if [ "$_rc_next" -eq 0 ]; then
            log_info "Calibration converged at step ${_rc_step}."
            break
        fi
        if [ -z "$_rc_tried" ]; then
            _rc_tried="$_rc_next"
        else
            _rc_tried="${_rc_tried},${_rc_next}"
        fi
        apply_fq_qdisc "$PRIMARY_NIC" "$_rc_next"
        sleep 1
        log_info "Trial $(( _rc_step + 1 ))/${OPT_MAX_TRIALS}: maxrate=${_rc_next}mbit (-P 1, ${OPT_DURATION}s)"
        if ! run_iperf_once "$_rc_host" "$_rc_port" "$OPT_DURATION" 1; then
            log_warn "Trial at ${_rc_next}mbit failed; stopping calibration."
            break
        fi
        _rc_trecv_int="$(float_to_int "$IPF_RECV_MBPS")"
        log_info "TRIAL     (${_rc_next}mbit): send=${IPF_SEND_MBPS}M recv=${IPF_RECV_MBPS}M retr=${IPF_RETR} (${IPF_RETR_PCT}%) minrtt=${SS_MINRTT:-n/a}ms"

        if is_better_result "$_rc_trecv_int" "$IPF_RETR" "$_rc_best_recv" "$_rc_best_retr"; then
            _rc_best_rate="$_rc_next"
            _rc_best_recv="$_rc_trecv_int"
            _rc_best_retr="$IPF_RETR"
        fi
        _rc_cur_rate="$_rc_next"
        _rc_cur_recv="$_rc_trecv_int"
        _rc_cur_retr="$IPF_RETR"
        _rc_cur_pct100="$IPF_RETR_PCT_X100"
        _rc_step=$(( _rc_step + 1 ))
    done

    apply_fq_qdisc "$PRIMARY_NIC" "$_rc_best_rate"
    persist_fq_service "$PRIMARY_NIC" "$_rc_best_rate"

    if [ "$OPT_NO_P4" != "yes" ]; then
        log_info "Final multi-stream verification (-P 4, ${OPT_DURATION}s) with maxrate=${_rc_best_rate}mbit"
        if run_iperf_once "$_rc_host" "$_rc_port" "$OPT_DURATION" 4; then
            log_info "FINAL P4  (${_rc_best_rate}mbit): send=${IPF_SEND_MBPS}M recv=${IPF_RECV_MBPS}M retr=${IPF_RETR} (${IPF_RETR_PCT}%)"
        fi
    fi

    cleanup_iperf_pkg
    trap - EXIT

    printf '\n=== Calibration Complete ===\n'
    printf 'NIC:            %s (tx queues: %s)\n' "${PRIMARY_NIC:-n/a}" "$TX_QUEUES"
    printf 'Profile tier:   %s (rmem_max=%s, wmem_max=%s)\n' "$PROF_TIER" "$PROF_RMEM_MAX" "$PROF_WMEM_MAX"
    printf 'Winning rate:   %s (0 = unthrottled fq)\n' "${_rc_best_rate}mbit"
    printf 'Best P1 result: recv~%sM, retrans=%s\n' "$_rc_best_recv" "$_rc_best_retr"
}

has_tty() {
    if [ "${RENCAI_TCP_USE_STDIO:-0}" = "1" ]; then
        return 0
    fi
    if [ -r /dev/tty ] && [ -w /dev/tty ] && ( : </dev/tty ) 2>/dev/null; then
        return 0
    fi
    return 1
}

prompt_read() {
    _pr_msg="$1"
    _pr_def="${2:-}"
    READ_VAL=""
    if [ "${RENCAI_TCP_USE_STDIO:-0}" = "1" ]; then
        printf '%s' "$_pr_msg"
        IFS= read -r _pr_in || return 1
    else
        printf '%s' "$_pr_msg" >/dev/tty
        IFS= read -r _pr_in </dev/tty || return 1
    fi
    if [ -z "$_pr_in" ]; then
        READ_VAL="$_pr_def"
    else
        READ_VAL="$_pr_in"
    fi
    return 0
}

detect_public_ipv4_hint() {
    _dp_ip=""
    if command -v ip >/dev/null 2>&1 && [ -n "${PRIMARY_NIC:-}" ]; then
        _dp_cand="$(ip -o -4 addr show dev "$PRIMARY_NIC" scope global 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4}' || true)"
        for _dp_a in $_dp_cand; do
            case "$_dp_a" in
                10.*|127.*|169.254.*|192.168.*) continue ;;
                172.1[6-9].*|172.2[0-9].*|172.3[0-1].*) continue ;;
                100.6[4-9].*|100.[7-9][0-9].*|100.1[0-1][0-9].*|100.12[0-7].*) continue ;;
                *) _dp_ip="$_dp_a"; break ;;
            esac
        done
    fi
    if [ -n "$_dp_ip" ]; then
        printf '%s\n' "$_dp_ip"
    else
        printf '<VPS_PUBLIC_IP>\n'
    fi
}

print_firewall_hint() {
    _pfh_port="$1"
    _pfh_fw=""
    if command -v nft >/dev/null 2>&1; then
        _pfh_fw="${_pfh_fw}nftables "
    fi
    if command -v ufw >/dev/null 2>&1; then
        _pfh_fw="${_pfh_fw}ufw "
    fi
    if command -v firewall-cmd >/dev/null 2>&1; then
        _pfh_fw="${_pfh_fw}firewalld "
    fi
    printf '\n[提示] 临时监听端口: TCP %s\n' "$_pfh_port"
    if [ -n "$_pfh_fw" ]; then
        printf '[提示] 检测到本机防火墙工具: %s— 请确保本机防火墙与云厂商安全组临时放行 TCP %s。\n' "$_pfh_fw" "$_pfh_port"
    else
        printf '[提示] 请确保云厂商安全组或上级防火墙已临时放行入站 TCP %s。\n' "$_pfh_port"
    fi
    printf '[提示] 测试结束后本脚本会自动停止监听，请记得及时关闭临时放行的端口。\n'
}

cleanup_listen_procs() {
    if [ -n "$RTB_WATCH_PID" ]; then
        kill "$RTB_WATCH_PID" 2>/dev/null || true
        wait "$RTB_WATCH_PID" 2>/dev/null || true
        RTB_WATCH_PID=""
    fi
    if [ -n "$RTB_LISTEN_PID" ]; then
        kill "$RTB_LISTEN_PID" 2>/dev/null || true
        wait "$RTB_LISTEN_PID" 2>/dev/null || true
        RTB_LISTEN_PID=""
    fi
    if [ -n "$RTB_TMP_L_OUT" ]; then
        rm -f "$RTB_TMP_L_OUT"
        RTB_TMP_L_OUT=""
    fi
    if [ -n "$RTB_TMP_L_SS" ]; then
        rm -f "$RTB_TMP_L_SS"
        RTB_TMP_L_SS=""
    fi
}

run_iperf_listen_once() {
    _rl_port="$1"
    _rl_timeout="$2"
    _rl_retries=0

    while [ "$_rl_retries" -le 2 ]; do
        RTB_TMP_L_OUT="$(mktemp /tmp/rtb-srv.XXXXXX)"
        RTB_TMP_L_SS="$(mktemp /tmp/rtb-sss.XXXXXX)"

        if command -v timeout >/dev/null 2>&1; then
            timeout "$_rl_timeout" iperf3 -s -p "$_rl_port" -1 -f m > "$RTB_TMP_L_OUT" 2>&1 &
        else
            iperf3 -s -p "$_rl_port" -1 -f m > "$RTB_TMP_L_OUT" 2>&1 &
        fi
        RTB_LISTEN_PID="$!"

        if command -v ss >/dev/null 2>&1; then
            (
                _w_best=100000
                while kill -0 "$RTB_LISTEN_PID" 2>/dev/null; do
                    _w_snap="$(ss -tin "sport = :${_rl_port}" 2>/dev/null || true)"
                    _w_cur="$(printf '%s\n' "$_w_snap" | awk '
                        /bbr / {
                            if (match($0, /bytes_sent:[0-9]+/)) {
                                v = substr($0, RSTART + 11, RLENGTH - 11) + 0
                                if (v > max) max = v
                            }
                        }
                        END { print max + 0 }')"
                    if [ "$_w_cur" -gt "$_w_best" ]; then
                        _w_best="$_w_cur"
                        printf '%s\n' "$_w_snap" > "$RTB_TMP_L_SS"
                    fi
                    sleep 1
                done
            ) &
            RTB_WATCH_PID="$!"
        fi

        _rl_rc=0
        wait "$RTB_LISTEN_PID" 2>/dev/null || _rl_rc=$?
        RTB_LISTEN_PID=""

        if [ -n "$RTB_WATCH_PID" ]; then
            kill "$RTB_WATCH_PID" 2>/dev/null || true
            wait "$RTB_WATCH_PID" 2>/dev/null || true
            RTB_WATCH_PID=""
        fi

        _rl_prc=0
        if [ "$_rl_rc" -eq 0 ]; then
            parse_iperf_text server < "$RTB_TMP_L_OUT" || _rl_prc=$?
        else
            _rl_prc=1
        fi

        if [ -s "$RTB_TMP_L_SS" ]; then
            parse_ss_snapshot < "$RTB_TMP_L_SS"
        else
            SS_MINRTT=""; SS_CWND=""; SS_BBR_BW=""; SS_DELIVERY=""; SS_REORD=""
        fi

        if [ "$_rl_prc" -eq 0 ]; then
            rm -f "$RTB_TMP_L_OUT" "$RTB_TMP_L_SS"
            RTB_TMP_L_OUT=""
            RTB_TMP_L_SS=""
            return 0
        elif [ "$_rl_prc" -eq 2 ]; then
            rm -f "$RTB_TMP_L_OUT" "$RTB_TMP_L_SS"
            RTB_TMP_L_OUT=""
            RTB_TMP_L_SS=""
            _rl_retries=$(( _rl_retries + 1 ))
            log_warn "检测到客户端方向相反（忘记加 -R）。请在家里设备上务必加上 -R 参数！重新等待连接 (${_rl_retries}/2)..."
            continue
        else
            if [ "$_rl_rc" -eq 124 ]; then
                log_warn "等待客户端连接超时（${_rl_timeout}s）。"
            else
                log_warn "iperf3 监听运行异常 (rc=${_rl_rc}): $(head -n 5 "$RTB_TMP_L_OUT" | tr '\n' ' ')"
            fi
            rm -f "$RTB_TMP_L_OUT" "$RTB_TMP_L_SS"
            RTB_TMP_L_OUT=""
            RTB_TMP_L_SS=""
            return 1
        fi
    done

    return 1
}

run_iperf_listen_calibration() {
    _lc_port="$OPT_LISTEN_PORT"
    if ! is_uint "$_lc_port" || [ "$_lc_port" -lt 1 ] || [ "$_lc_port" -gt 65535 ]; then
        die "Invalid listen port: ${_lc_port}"
    fi
    _lc_vip="$(detect_public_ipv4_hint)"

    install_iperf_pkg
    trap 'cleanup_listen_procs; cleanup_iperf_pkg' EXIT INT TERM

    log_info "Applying baseline sysctl & unthrottled fq before NAT reverse calibration..."
    backup_existing_configs
    compute_profile "$RAM_MB" "$OPT_BW" "$OPT_RTT" "$SWAP_MB" "$EFFECTIVE_FWD" "$HAS_IPV6_RA"
    apply_sysctl_runtime_or_persist
    apply_fq_qdisc "$PRIMARY_NIC" "0"

    print_firewall_hint "$_lc_port"
    printf '\n=== NAT 反向监听模式（基线测速）===\n'
    printf '请在家里电脑/NAS/路由器上执行（注意务必带 -R）：\n'
    printf '  iperf3 -c %s -p %s -R -t %s -P 1\n\n' "$_lc_vip" "$_lc_port" "$OPT_DURATION"
    log_info "正在监听 TCP ${_lc_port}，等待家里设备连接（超时 ${OPT_LISTEN_TIMEOUT}s）..."

    if ! run_iperf_listen_once "$_lc_port" "$OPT_LISTEN_TIMEOUT"; then
        cleanup_listen_procs
        cleanup_iperf_pkg
        trap - EXIT INT TERM
        die "NAT reverse-listen baseline failed."
    fi

    _lc_base_int="$(float_to_int "$IPF_SEND_MBPS")"
    log_info "BASELINE  (no maxrate): send=${IPF_SEND_MBPS}M sent=${IPF_SENT_MB}MB retr=${IPF_RETR} (${IPF_RETR_PCT}%) minrtt=${SS_MINRTT:-n/a}ms bw=${SS_BBR_BW:-n/a} deliv=${SS_DELIVERY:-n/a} cwnd=${SS_CWND:-n/a} reord=${SS_REORD:-n/a}"

    if [ -n "$SS_MINRTT" ]; then
        _lc_meas_rtt="$(float_to_int "$SS_MINRTT")"
        if [ "$_lc_meas_rtt" -gt 0 ]; then
            OPT_RTT="$_lc_meas_rtt"
        fi
    fi
    if [ "$_lc_base_int" -gt 0 ]; then
        OPT_BW="$_lc_base_int"
    fi
    compute_profile "$RAM_MB" "$OPT_BW" "$OPT_RTT" "$SWAP_MB" "$EFFECTIVE_FWD" "$HAS_IPV6_RA"
    apply_sysctl_runtime_or_persist

    _lc_best_rate="0"
    _lc_best_recv="$_lc_base_int"
    _lc_best_retr="$IPF_RETR"
    _lc_cur_rate=0
    _lc_cur_recv="$_lc_base_int"
    _lc_cur_retr="$IPF_RETR"
    _lc_cur_pct100="$IPF_RETR_PCT_X100"
    _lc_tried=""

    _lc_step=0
    while [ "$_lc_step" -lt "$OPT_MAX_TRIALS" ]; do
        _lc_next="$(pick_next_rate "$_lc_step" "$_lc_cur_rate" "$_lc_cur_recv" "$_lc_cur_retr" "$_lc_cur_pct100" "$OPT_BW" "$_lc_tried")"
        if [ "$_lc_next" -eq 0 ]; then
            log_info "Calibration converged at step ${_lc_step}."
            break
        fi
        if [ -z "$_lc_tried" ]; then
            _lc_tried="$_lc_next"
        else
            _lc_tried="${_lc_tried},${_lc_next}"
        fi
        apply_fq_qdisc "$PRIMARY_NIC" "$_lc_next"

        printf '\n=== 第 %s/%s 轮校准：fq maxrate=%smbit ===\n' "$(( _lc_step + 1 ))" "$OPT_MAX_TRIALS" "$_lc_next"
        if [ "$OPT_YES" != "yes" ] && has_tty; then
            if ! prompt_read "按 Enter 开始监听下一轮（或输入 q 提前结束并使用当前最优参数）: " ""; then
                break
            fi
            case "$READ_VAL" in
                q|Q|quit|exit) log_info "用户选择提前结束校准。"; break ;;
            esac
        fi
        printf '请在家里设备上再次执行：\n  iperf3 -c %s -p %s -R -t %s -P 1\n\n' "$_lc_vip" "$_lc_port" "$OPT_DURATION"
        log_info "正在监听 TCP ${_lc_port}，等待第 $(( _lc_step + 1 )) 轮连接..."

        if ! run_iperf_listen_once "$_lc_port" "$OPT_LISTEN_TIMEOUT"; then
            log_warn "Trial at ${_lc_next}mbit did not complete; stopping calibration."
            break
        fi
        _lc_trecv_int="$(float_to_int "$IPF_SEND_MBPS")"
        log_info "TRIAL     (${_lc_next}mbit): send=${IPF_SEND_MBPS}M sent=${IPF_SENT_MB}MB retr=${IPF_RETR} (${IPF_RETR_PCT}%) minrtt=${SS_MINRTT:-n/a}ms"

        if is_better_result "$_lc_trecv_int" "$IPF_RETR" "$_lc_best_recv" "$_lc_best_retr"; then
            _lc_best_rate="$_lc_next"
            _lc_best_recv="$_lc_trecv_int"
            _lc_best_retr="$IPF_RETR"
        fi
        _lc_cur_rate="$_lc_next"
        _lc_cur_recv="$_lc_trecv_int"
        _lc_cur_retr="$IPF_RETR"
        _lc_cur_pct100="$IPF_RETR_PCT_X100"
        _lc_step=$(( _lc_step + 1 ))
    done

    apply_fq_qdisc "$PRIMARY_NIC" "$_lc_best_rate"
    persist_fq_service "$PRIMARY_NIC" "$_lc_best_rate"

    cleanup_listen_procs
    cleanup_iperf_pkg
    trap - EXIT INT TERM

    printf '\n=== NAT Reverse Calibration Complete ===\n'
    printf 'NIC:            %s (tx queues: %s)\n' "${PRIMARY_NIC:-n/a}" "$TX_QUEUES"
    printf 'Profile tier:   %s (rmem_max=%s, wmem_max=%s)\n' "$PROF_TIER" "$PROF_RMEM_MAX" "$PROF_WMEM_MAX"
    printf 'Winning rate:   %s (0 = unthrottled fq)\n' "${_lc_best_rate}mbit"
    printf 'Best P1 result: send~%sM, retrans=%s\n' "$_lc_best_recv" "$_lc_best_retr"
    printf '[提醒] iperf3 监听已自动停止，如曾临时放行安全组/防火墙端口 TCP %s，请及时关闭。\n' "$_lc_port"
}

run_iperf_test_only() {
    _to_target="$1"
    _to_with_p4="${2:-no}"
    if ! parse_host_port "$_to_target" "5201"; then
        die "Invalid --test target: ${_to_target} (expected HOST[:PORT] or [IPv6]:PORT)"
    fi
    _to_host="$HP_HOST"
    _to_port="$HP_PORT"

    install_iperf_pkg
    trap 'cleanup_iperf_pkg' EXIT

    log_info "Read-only iperf3 benchmark (-P 1, ${OPT_DURATION}s) -> ${_to_host}:${_to_port} (no system changes)"
    if run_iperf_once "$_to_host" "$_to_port" "$OPT_DURATION" 1; then
        printf '\n=== iperf3 单流测速结果（只读，未修改任何配置）===\n'
        printf '目标:     %s:%s\n' "$_to_host" "$_to_port"
        printf '吞吐:     send=%s Mbps | recv=%s Mbps | sent=%s MB\n' "$IPF_SEND_MBPS" "$IPF_RECV_MBPS" "$IPF_SENT_MB"
        printf '重传:     %s 包 (%s%%)\n' "$IPF_RETR" "$IPF_RETR_PCT"
        printf 'TCP 状态: minrtt=%sms | bbr_bw=%s | deliv=%s | cwnd=%s | reord=%s\n' \
            "${SS_MINRTT:-n/a}" "${SS_BBR_BW:-n/a}" "${SS_DELIVERY:-n/a}" "${SS_CWND:-n/a}" "${SS_REORD:-n/a}"
    else
        log_warn "Single-stream benchmark failed."
    fi

    if [ "$_to_with_p4" = "yes" ]; then
        log_info "Read-only multi-stream benchmark (-P 4, ${OPT_DURATION}s) -> ${_to_host}:${_to_port}"
        if run_iperf_once "$_to_host" "$_to_port" "$OPT_DURATION" 4; then
            printf '四流(-P4): send=%s Mbps | recv=%s Mbps | retr=%s (%s%%)\n' \
                "$IPF_SEND_MBPS" "$IPF_RECV_MBPS" "$IPF_RETR" "$IPF_RETR_PCT"
        fi
    fi

    cleanup_iperf_pkg
    trap - EXIT
}

run_iperf_listen_test_only() {
    _lt_port="$1"
    if ! is_uint "$_lt_port" || [ "$_lt_port" -lt 1 ] || [ "$_lt_port" -gt 65535 ]; then
        die "Invalid --test-listen port: ${_lt_port}"
    fi
    _lt_vip="$(detect_public_ipv4_hint)"

    install_iperf_pkg
    trap 'cleanup_listen_procs; cleanup_iperf_pkg' EXIT INT TERM

    print_firewall_hint "$_lt_port"
    printf '\n=== 只读 NAT 反向监听测速（不修改任何配置）===\n'
    printf '请在家里电脑/NAS/路由器上执行（注意带 -R）：\n'
    printf '  iperf3 -c %s -p %s -R -t %s -P 1\n\n' "$_lt_vip" "$_lt_port" "$OPT_DURATION"
    log_info "正在监听 TCP ${_lt_port}，等待连接（超时 ${OPT_LISTEN_TIMEOUT}s）..."

    if run_iperf_listen_once "$_lt_port" "$OPT_LISTEN_TIMEOUT"; then
        printf '\n=== 反向监听测速结果（只读，未修改任何配置）===\n'
        printf '吞吐:     send=%s Mbps | sent=%s MB\n' "$IPF_SEND_MBPS" "$IPF_SENT_MB"
        printf '重传:     %s 包 (%s%%)\n' "$IPF_RETR" "$IPF_RETR_PCT"
        printf 'TCP 状态: minrtt=%sms | bbr_bw=%s | deliv=%s | cwnd=%s | reord=%s\n' \
            "${SS_MINRTT:-n/a}" "${SS_BBR_BW:-n/a}" "${SS_DELIVERY:-n/a}" "${SS_CWND:-n/a}" "${SS_REORD:-n/a}"
    else
        log_warn "NAT reverse-listen benchmark failed."
    fi

    cleanup_listen_procs
    cleanup_iperf_pkg
    trap - EXIT INT TERM
}

show_status() {
    detect_os
    detect_init
    detect_kernel_ok || true
    detect_hw
    detect_nic
    detect_forward_state
    detect_ipv6_ra

    printf '=== rencai-tcp-bbr v%s Status ===\n' "$RTB_VERSION"
    printf 'OS / Kernel:    %s | %s\n' "$OS_NAME" "$KERNEL_VER"
    printf 'Init system:    %s\n' "$INIT_SYS"
    printf 'Hardware:       %s vCPU | %s MB RAM | %s MB Swap\n' "$CPUS" "$RAM_MB" "$SWAP_MB"
    printf 'Primary NIC:    %s (tx queues: %s)\n' "${PRIMARY_NIC:-none}" "$TX_QUEUES"
    printf 'IPv6 RA detect: %s\n' "$HAS_IPV6_RA"
    printf 'Managed sysctl: %s\n' "$([ -f "$RTB_SYSCTL_FILE" ] && printf 'present' || printf 'absent')"

    for _st_k in \
        net.core.default_qdisc \
        net.ipv4.tcp_congestion_control \
        net.ipv4.tcp_available_congestion_control \
        net.core.rmem_max \
        net.core.wmem_max \
        net.ipv4.tcp_rmem \
        net.ipv4.tcp_wmem \
        net.ipv4.tcp_mem \
        net.ipv4.tcp_notsent_lowat \
        net.ipv4.tcp_reordering \
        net.ipv4.tcp_max_reordering \
        net.ipv4.ip_forward \
        net.ipv6.conf.all.forwarding \
        net.ipv6.conf.all.accept_ra \
        vm.swappiness; do
        _st_p="/proc/sys/$(printf '%s' "$_st_k" | tr '.' '/')"
        if [ -r "$_st_p" ]; then
            printf '  %s = %s\n' "$_st_k" "$(cat "$_st_p")"
        fi
    done

    if [ -n "$PRIMARY_NIC" ] && command -v tc >/dev/null 2>&1; then
        printf 'Qdisc (%s):\n' "$PRIMARY_NIC"
        tc qdisc show dev "$PRIMARY_NIC" | sed 's/^/  /'
    fi

    if [ "$INIT_SYS" = "systemd" ]; then
        _fq_en="$(systemctl is-enabled rencai-tcp-fq.service 2>/dev/null || true)"
        printf 'FQ persistence: systemd rencai-tcp-fq.service (%s)\n' "${_fq_en:-not installed}"
    elif [ "$INIT_SYS" = "openrc" ]; then
        printf 'FQ persistence: openrc %s (%s)\n' \
            "$RTB_OPENRC_SCRIPT" "$([ -x "$RTB_OPENRC_SCRIPT" ] && printf 'present' || printf 'absent')"
    fi
}

do_dry_run() {
    compute_profile "$RAM_MB" "$OPT_BW" "$OPT_RTT" "$SWAP_MB" "$EFFECTIVE_FWD" "$HAS_IPV6_RA"
    _dr_rate="${OPT_MAXRATE:-0}"
    _dr_rarg="$(fq_rate_arg "$_dr_rate")"

    printf '=== rencai-tcp-bbr v%s Dry Run (no changes made) ===\n' "$RTB_VERSION"
    printf 'OS / Kernel:    %s | %s\n' "$OS_NAME" "$KERNEL_VER"
    printf 'Init system:    %s\n' "$INIT_SYS"
    printf 'Hardware:       %s vCPU | %s MB RAM | %s MB Swap\n' "$CPUS" "$RAM_MB" "$SWAP_MB"
    printf 'Primary NIC:    %s (tx queues: %s)\n' "${PRIMARY_NIC:-none}" "$TX_QUEUES"
    printf 'Profile tier:   %s (BDP=%s bytes, bw=%s Mbps, rtt=%s ms)\n' "$PROF_TIER" "$PROF_BDP_BYTES" "$OPT_BW" "$OPT_RTT"
    printf 'IPv6 RA guard:  %s (forwarding=%s, detected=%s)\n' "$PROF_IPV6_ACCEPT_RA" "$PROF_FORWARD" "$HAS_IPV6_RA"
    printf '\n--- Planned %s ---\n' "$RTB_SYSCTL_FILE"
    generate_sysctl_content
    printf '\n--- Planned tc qdisc ---\n'
    if [ "$TX_QUEUES" -gt 1 ]; then
        printf 'tc qdisc replace dev %s root handle 1: mq  (with per-queue fq limit %s flow_limit %s buckets %s %s; falls back to root fq)\n' \
            "${PRIMARY_NIC:-eth0}" "$RTB_FQ_LIMIT" "$RTB_FQ_FLOW_LIMIT" "$RTB_FQ_BUCKETS" "$_dr_rarg"
    else
        printf 'tc qdisc replace dev %s root fq limit %s flow_limit %s buckets %s %s\n' \
            "${PRIMARY_NIC:-eth0}" "$RTB_FQ_LIMIT" "$RTB_FQ_FLOW_LIMIT" "$RTB_FQ_BUCKETS" "$_dr_rarg"
    fi
    printf '\n--- Planned persistence ---\n'
    if [ "$OPT_PERSIST" = "no" ]; then
        printf 'Disabled (--no-persist)\n'
    elif [ "$INIT_SYS" = "systemd" ]; then
        printf 'Write %s and enable %s\n' "$RTB_FQ_SCRIPT" "$RTB_SYSTEMD_UNIT"
    elif [ "$INIT_SYS" = "openrc" ]; then
        printf 'Write %s and run: rc-update add local default\n' "$RTB_OPENRC_SCRIPT"
    else
        printf 'Runtime only (unsupported init system: %s)\n' "$INIT_SYS"
    fi
}

do_rollback() {
    ensure_root
    detect_init
    detect_nic

    if [ -f "$RTB_SYSCTL_FILE" ]; then
        rm -f "$RTB_SYSCTL_FILE"
        log_info "Removed ${RTB_SYSCTL_FILE}"
    fi
    if [ -f "$RTB_MODULES_FILE" ]; then
        rm -f "$RTB_MODULES_FILE"
        log_info "Removed ${RTB_MODULES_FILE}"
    fi
    if [ "$INIT_SYS" = "systemd" ] && [ -f "$RTB_SYSTEMD_UNIT" ]; then
        systemctl disable --now rencai-tcp-fq.service >/dev/null 2>&1 || true
        rm -f "$RTB_SYSTEMD_UNIT" "$RTB_FQ_SCRIPT"
        systemctl daemon-reload
        log_info "Removed rencai-tcp-fq.service"
    fi
    if [ -f "$RTB_OPENRC_SCRIPT" ]; then
        rm -f "$RTB_OPENRC_SCRIPT"
        log_info "Removed ${RTB_OPENRC_SCRIPT}"
    fi

    if [ -f "${RTB_BACKUP_DIR}/latest" ]; then
        _rb_dir="$(cat "${RTB_BACKUP_DIR}/latest")"
        if [ -d "$_rb_dir/conflicts" ]; then
            for _rb_f in "$_rb_dir/conflicts"/*.conf; do
                [ -f "$_rb_f" ] || continue
                cp -a "$_rb_f" /etc/sysctl.d/
                log_info "Restored $(basename "$_rb_f") from ${_rb_dir}"
            done
        fi
    fi

    if [ -n "$PRIMARY_NIC" ] && command -v tc >/dev/null 2>&1; then
        tc qdisc del dev "$PRIMARY_NIC" root 2>/dev/null || true
        log_info "Reset root qdisc on ${PRIMARY_NIC}"
    fi
    sysctl --system >/dev/null 2>&1 || true
    log_info "Rollback complete."
}

confirm_or_exit() {
    if [ "$OPT_YES" = "yes" ]; then
        return 0
    fi
    if ! has_tty; then
        return 0
    fi
    if ! prompt_read "Apply TCP/BBR + FQ tuning on ${PRIMARY_NIC:-unknown} (${RAM_MB} MB RAM, tier=${PROF_TIER})? [y/N] " "n"; then
        log_info "Aborted."
        exit 0
    fi
    case "$READ_VAL" in
        y|Y|yes|YES) return 0 ;;
        *) log_info "Aborted."; exit 0 ;;
    esac
}

menu_require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        log_warn "此操作需要 root 权限，请使用 sudo 重新运行本脚本。"
        return 1
    fi
    return 0
}

menu_prompt_uint() {
    _mp_label="$1"
    _mp_def="$2"
    _mp_min="$3"
    while true; do
        if ! prompt_read "${_mp_label} [默认 ${_mp_def}]: " "$_mp_def"; then
            return 1
        fi
        if is_uint "$READ_VAL" && [ "$READ_VAL" -ge "$_mp_min" ]; then
            return 0
        fi
        log_warn "请输入不小于 ${_mp_min} 的整数。"
    done
}

menu_prompt_yn() {
    _myn_label="$1"
    _myn_def="$2"
    if ! prompt_read "${_myn_label}: " "$_myn_def"; then
        return 1
    fi
    case "$READ_VAL" in
        y|Y|yes|YES) READ_VAL="yes" ;;
        *) READ_VAL="no" ;;
    esac
    return 0
}

apply_tuning_now() {
    backup_existing_configs
    apply_sysctl_runtime_or_persist
    _at_rate="${OPT_MAXRATE:-0}"
    apply_fq_qdisc "$PRIMARY_NIC" "$_at_rate"
    persist_fq_service "$PRIMARY_NIC" "$_at_rate"

    printf '\n=== Tuning Applied ===\n'
    printf 'OS / Kernel:    %s | %s\n' "$OS_NAME" "$KERNEL_VER"
    printf 'Profile tier:   %s (rmem_max=%s, wmem_max=%s, tcp_mem=%s)\n' \
        "$PROF_TIER" "$PROF_RMEM_MAX" "$PROF_WMEM_MAX" "${PROF_TCP_MEM:-auto}"
    printf 'NIC / FQ rate:  %s | %s\n' "${PRIMARY_NIC:-none}" "$([ "$_at_rate" = "0" ] && printf 'unthrottled' || printf '%smbit' "$_at_rate")"
    printf 'IPv6 RA guard:  %s\n' "$PROF_IPV6_ACCEPT_RA"
    printf 'Rollback cmd:   sudo sh %s --rollback\n' "$0"
}

run_menu() {
    while true; do
        detect_os
        detect_init
        detect_kernel_ok || true
        detect_hw
        detect_nic
        detect_forward_state
        detect_ipv6_ra

        _m_cc="$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || printf 'unknown')"
        _m_qd="$(cat /proc/sys/net/core/default_qdisc 2>/dev/null || printf 'unknown')"

        printf '\n==========================================================\n'
        printf '  rencai-tcp-bbr v%s  —  Linux TCP/BBR + FQ 调优工具\n' "$RTB_VERSION"
        printf '==========================================================\n'
        printf '  系统 / 内核 : %s | %s\n' "$OS_NAME" "$KERNEL_VER"
        printf '  硬件 / Init : %s vCPU | %s MB RAM | %s MB Swap | %s\n' "$CPUS" "$RAM_MB" "$SWAP_MB" "$INIT_SYS"
        printf '  主网卡      : %s (tx 队列: %s) | 当前: %s + %s\n' "${PRIMARY_NIC:-none}" "$TX_QUEUES" "$_m_cc" "$_m_qd"
        printf '%s\n' '----------------------------------------------------------'
        printf '  1) 自动模式 — 自动检测硬件并应用 BBR + FQ 调优\n'
        printf '  2) 手动模式 — 自定义带宽、RTT、maxrate、转发与 Swap\n'
        printf '  3) iperf3 实测校准（VPS 主动连接测试端，可自选 IP/端口）\n'
        printf '  4) iperf3 反向监听校准（家里是 NAT / 无公网 IP 专用）\n'
        printf '  5) 仅运行 iperf3 测速体检（不修改任何系统配置）\n'
        printf '  6) 预览模式（Dry-Run，查看计划修改）\n'
        printf '  7) 查看当前 TCP / BBR / FQ 状态\n'
        printf '  8) 一键回滚（恢复备份并清除脚本配置）\n'
        printf '  0) 退出\n'
        printf '%s\n' '----------------------------------------------------------'

        if ! prompt_read "请选择操作 [0-8]: " ""; then
            printf '\n'
            break
        fi
        _m_choice="$READ_VAL"

        case "$_m_choice" in
            1)
                menu_require_root || continue
                detect_kernel_ok || { log_err "BBR 需要 Linux 内核 >= 4.9（当前: ${KERNEL_VER}）。"; continue; }
                check_container_readonly
                load_bbr_fq_modules
                OPT_BW=1000; OPT_RTT=80; OPT_MAXRATE="0"; OPT_FORWARD="auto"; OPT_PERSIST="yes"; OPT_SWAP_REQ="no"; OPT_SWAP_MB=0
                detect_forward_state
                if [ "$SWAP_MB" -eq 0 ] && [ "$RAM_MB" -le 2048 ]; then
                    menu_prompt_yn "检测到当前无 Swap 且内存 <= 2048 MB，是否安全创建 /swapfile？[y/N]" "n" || break
                    if [ "$READ_VAL" = "yes" ]; then
                        OPT_SWAP_REQ="yes"
                        OPT_SWAP_MB=0
                    fi
                fi
                compute_profile "$RAM_MB" "$OPT_BW" "$OPT_RTT" "$SWAP_MB" "$EFFECTIVE_FWD" "$HAS_IPV6_RA"
                menu_prompt_yn "确认应用自动调优（tier=${PROF_TIER}, rmem=${PROF_RMEM_MAX}, wmem=${PROF_WMEM_MAX}）？[y/N]" "n" || break
                if [ "$READ_VAL" = "yes" ]; then
                    maybe_setup_swap
                    compute_profile "$RAM_MB" "$OPT_BW" "$OPT_RTT" "$SWAP_MB" "$EFFECTIVE_FWD" "$HAS_IPV6_RA"
                    apply_tuning_now
                else
                    log_info "已取消。"
                fi
                ;;
            2)
                menu_require_root || continue
                detect_kernel_ok || { log_err "BBR 需要 Linux 内核 >= 4.9（当前: ${KERNEL_VER}）。"; continue; }
                check_container_readonly
                load_bbr_fq_modules
                OPT_SWAP_REQ="no"; OPT_SWAP_MB=0
                menu_prompt_uint "目标带宽 (Mbps)" "$OPT_BW" 1 || break
                OPT_BW="$READ_VAL"
                menu_prompt_uint "预估 RTT (ms)" "$OPT_RTT" 1 || break
                OPT_RTT="$READ_VAL"
                menu_prompt_uint "fq 单流 maxrate (Mbps，0=不限速)" "${OPT_MAXRATE:-0}" 0 || break
                OPT_MAXRATE="$READ_VAL"
                if ! prompt_read "是否开启 IPv4/IPv6 转发？(y=开启 / n=关闭 / Enter=保持当前=${EFFECTIVE_FWD}): " ""; then
                    break
                fi
                case "$READ_VAL" in
                    y|Y|yes|YES) OPT_FORWARD="1" ;;
                    n|N|no|NO) OPT_FORWARD="0" ;;
                    *) OPT_FORWARD="auto" ;;
                esac
                detect_forward_state
                if [ "$SWAP_MB" -eq 0 ]; then
                    menu_prompt_yn "当前无 Swap，是否创建 /swapfile？[y/N]" "n" || break
                    if [ "$READ_VAL" = "yes" ]; then
                        OPT_SWAP_REQ="yes"
                        menu_prompt_uint "Swap 大小 (MB，0=自动)" "0" 0 || break
                        OPT_SWAP_MB="$READ_VAL"
                    fi
                fi
                menu_prompt_yn "是否开机持久化（写入 sysctl.d 与开机服务）？[Y/n]" "y" || break
                OPT_PERSIST="$READ_VAL"
                compute_profile "$RAM_MB" "$OPT_BW" "$OPT_RTT" "$SWAP_MB" "$EFFECTIVE_FWD" "$HAS_IPV6_RA"
                printf '\n计划参数: tier=%s rmem_max=%s wmem_max=%s maxrate=%smbit fwd=%s ra_guard=%s persist=%s\n' \
                    "$PROF_TIER" "$PROF_RMEM_MAX" "$PROF_WMEM_MAX" "$OPT_MAXRATE" "$PROF_FORWARD" "$PROF_IPV6_ACCEPT_RA" "$OPT_PERSIST"
                menu_prompt_yn "确认应用以上手动配置？[y/N]" "n" || break
                if [ "$READ_VAL" = "yes" ]; then
                    maybe_setup_swap
                    compute_profile "$RAM_MB" "$OPT_BW" "$OPT_RTT" "$SWAP_MB" "$EFFECTIVE_FWD" "$HAS_IPV6_RA"
                    apply_tuning_now
                else
                    log_info "已取消。"
                fi
                ;;
            3)
                menu_require_root || continue
                detect_kernel_ok || { log_err "BBR 需要 Linux 内核 >= 4.9（当前: ${KERNEL_VER}）。"; continue; }
                check_container_readonly
                load_bbr_fq_modules
                if ! prompt_read "请输入 iperf3 服务端地址 (IP/域名[:端口] 或 [IPv6]:端口，默认端口 5201): " ""; then
                    break
                fi
                if ! parse_host_port "$READ_VAL" "5201"; then
                    log_warn "地址或端口格式无效: ${READ_VAL}"
                    continue
                fi
                OPT_IPERF_TARGET="$READ_VAL"
                menu_prompt_uint "单次测速时长 (秒)" "$OPT_DURATION" 2 || break
                OPT_DURATION="$READ_VAL"
                menu_prompt_uint "最多自适应迭代轮数" "$OPT_MAX_TRIALS" 0 || break
                OPT_MAX_TRIALS="$READ_VAL"
                OPT_INSTALL_IPERF="no"; OPT_CLEANUP_IPERF="no"
                if ! command -v iperf3 >/dev/null 2>&1; then
                    menu_prompt_yn "未检测到 iperf3，是否临时自动安装并在测完后卸载？[Y/n]" "y" || break
                    if [ "$READ_VAL" = "yes" ]; then
                        OPT_INSTALL_IPERF="yes"
                        OPT_CLEANUP_IPERF="yes"
                    fi
                fi
                OPT_YES="yes"
                ( run_iperf_calibration ) || log_warn "iperf3 校准未完成。"
                OPT_YES="no"
                ;;
            4)
                menu_require_root || continue
                detect_kernel_ok || { log_err "BBR 需要 Linux 内核 >= 4.9（当前: ${KERNEL_VER}）。"; continue; }
                check_container_readonly
                load_bbr_fq_modules
                menu_prompt_uint "VPS 临时监听端口 (1-65535)" "$OPT_LISTEN_PORT" 1 || break
                if [ "$READ_VAL" -gt 65535 ]; then
                    log_warn "端口必须 <= 65535"
                    continue
                fi
                OPT_LISTEN_PORT="$READ_VAL"
                menu_prompt_uint "每轮等待家里连接超时 (秒)" "$OPT_LISTEN_TIMEOUT" 10 || break
                OPT_LISTEN_TIMEOUT="$READ_VAL"
                menu_prompt_uint "建议家里测速时长 (秒)" "$OPT_DURATION" 2 || break
                OPT_DURATION="$READ_VAL"
                menu_prompt_uint "最多自适应迭代轮数" "$OPT_MAX_TRIALS" 0 || break
                OPT_MAX_TRIALS="$READ_VAL"
                OPT_INSTALL_IPERF="no"; OPT_CLEANUP_IPERF="no"
                if ! command -v iperf3 >/dev/null 2>&1; then
                    menu_prompt_yn "未检测到 iperf3，是否临时自动安装并在测完后卸载？[Y/n]" "y" || break
                    if [ "$READ_VAL" = "yes" ]; then
                        OPT_INSTALL_IPERF="yes"
                        OPT_CLEANUP_IPERF="yes"
                    fi
                fi
                OPT_YES="no"
                ( run_iperf_listen_calibration ) || log_warn "NAT 反向监听校准未完成。"
                ;;
            5)
                printf '\n  1) 主动连接 iperf3 服务端（目标有公网 IP / 域名 / IPv6）\n'
                printf '  2) NAT 反向监听测速（家里是 NAT / 无公网 IP）\n'
                if ! prompt_read "请选择测速方式 [1-2]: " "1"; then
                    break
                fi
                _t_mode="$READ_VAL"
                menu_prompt_uint "测速时长 (秒)" "$OPT_DURATION" 2 || break
                OPT_DURATION="$READ_VAL"
                OPT_INSTALL_IPERF="no"; OPT_CLEANUP_IPERF="no"
                if ! command -v iperf3 >/dev/null 2>&1; then
                    if [ "$(id -u)" -eq 0 ]; then
                        menu_prompt_yn "未检测到 iperf3，是否临时自动安装并在测完后卸载？[Y/n]" "y" || break
                        if [ "$READ_VAL" = "yes" ]; then
                            OPT_INSTALL_IPERF="yes"
                            OPT_CLEANUP_IPERF="yes"
                        fi
                    else
                        log_warn "未安装 iperf3 且当前非 root，请先手动安装 iperf3。"
                        continue
                    fi
                fi
                if [ "$_t_mode" = "2" ]; then
                    menu_prompt_uint "临时监听端口 (1-65535)" "$OPT_LISTEN_PORT" 1 || break
                    [ "$READ_VAL" -le 65535 ] || { log_warn "端口必须 <= 65535"; continue; }
                    _t_lport="$READ_VAL"
                    menu_prompt_uint "等待连接超时 (秒)" "$OPT_LISTEN_TIMEOUT" 10 || break
                    OPT_LISTEN_TIMEOUT="$READ_VAL"
                    ( run_iperf_listen_test_only "$_t_lport" ) || log_warn "反向监听测速未完成。"
                else
                    if ! prompt_read "请输入 iperf3 服务端地址 (IP/域名[:端口] 或 [IPv6]:端口): " ""; then
                        break
                    fi
                    if ! parse_host_port "$READ_VAL" "5201"; then
                        log_warn "地址或端口格式无效: ${READ_VAL}"
                        continue
                    fi
                    _t_addr="$READ_VAL"
                    menu_prompt_yn "是否同时加测四流并发 (-P 4)？[y/N]" "n" || break
                    ( run_iperf_test_only "$_t_addr" "$READ_VAL" ) || log_warn "测速未完成。"
                fi
                ;;
            6)
                menu_prompt_uint "预览带宽 (Mbps)" "$OPT_BW" 1 || break
                OPT_BW="$READ_VAL"
                menu_prompt_uint "预览 RTT (ms)" "$OPT_RTT" 1 || break
                OPT_RTT="$READ_VAL"
                menu_prompt_uint "预览 maxrate (Mbps，0=不限速)" "${OPT_MAXRATE:-0}" 0 || break
                OPT_MAXRATE="$READ_VAL"
                OPT_MODE="dry-run"
                load_bbr_fq_modules
                do_dry_run
                OPT_MODE="menu"
                ;;
            7)
                show_status
                ;;
            8)
                menu_require_root || continue
                menu_prompt_yn "确认移除本脚本管理的所有配置并恢复备份？[y/N]" "n" || break
                if [ "$READ_VAL" = "yes" ]; then
                    do_rollback
                else
                    log_info "已取消回滚。"
                fi
                ;;
            0|q|Q)
                log_info "已退出。"
                break
                ;;
            *)
                log_warn "无效选项: ${_m_choice}（请输入 0-8）"
                ;;
        esac
    done
}

main() {
    parse_args "$@"

    if [ "$OPT_MODE" = "menu" ] || { [ "$OPT_EXPLICIT_MODE" = "no" ] && has_tty; }; then
        run_menu
        exit 0
    fi

    if [ "$OPT_MODE" = "status" ]; then
        show_status
        exit 0
    fi
    if [ "$OPT_MODE" = "rollback" ]; then
        do_rollback
        exit 0
    fi

    if [ "$OPT_MODE" = "test" ]; then
        detect_os
        detect_init
        detect_hw
        detect_nic
        run_iperf_test_only "$OPT_IPERF_TARGET" "$([ "$OPT_NO_P4" = "yes" ] && printf 'no' || printf 'yes')"
        exit 0
    fi
    if [ "$OPT_MODE" = "test-listen" ]; then
        detect_os
        detect_init
        detect_hw
        detect_nic
        run_iperf_listen_test_only "$OPT_LISTEN_PORT"
        exit 0
    fi

    detect_os
    detect_init
    detect_kernel_ok || die "Linux kernel >= 4.9 is required for BBR (current: ${KERNEL_VER})."
    detect_hw
    detect_nic
    detect_forward_state
    detect_ipv6_ra
    check_container_readonly

    if [ "$OPT_MODE" = "dry-run" ]; then
        load_bbr_fq_modules
        do_dry_run
        exit 0
    fi

    ensure_root
    load_bbr_fq_modules
    maybe_setup_swap
    compute_profile "$RAM_MB" "$OPT_BW" "$OPT_RTT" "$SWAP_MB" "$EFFECTIVE_FWD" "$HAS_IPV6_RA"

    if [ "$OPT_MODE" = "iperf" ]; then
        confirm_or_exit
        run_iperf_calibration
        exit 0
    fi
    if [ "$OPT_MODE" = "iperf-listen" ]; then
        confirm_or_exit
        run_iperf_listen_calibration
        exit 0
    fi

    confirm_or_exit
    apply_tuning_now
}

main "$@"
