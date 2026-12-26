#!/bin/sh
# Unit, interactive menu, and loopback iperf3 tests for tcp-tune.sh (strict POSIX sh)
set -eu

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)"
TUNE_SH="${SCRIPT_DIR}/tcp-tune.sh"

TESTS_RUN=0
TESTS_FAIL=0

assert_eq() {
    _ae_desc="$1"
    _ae_exp="$2"
    _ae_got="$3"
    TESTS_RUN=$(( TESTS_RUN + 1 ))
    if [ "$_ae_exp" = "$_ae_got" ]; then
        printf '  [PASS] %s\n' "$_ae_desc"
    else
        printf '  [FAIL] %s (expected=%s, got=%s)\n' "$_ae_desc" "$_ae_exp" "$_ae_got" >&2
        TESTS_FAIL=$(( TESTS_FAIL + 1 ))
    fi
}

assert_contains() {
    _ac_desc="$1"
    _ac_hay="$2"
    _ac_needle="$3"
    TESTS_RUN=$(( TESTS_RUN + 1 ))
    case "$_ac_hay" in
        *"$_ac_needle"*)
            printf '  [PASS] %s\n' "$_ac_desc"
            ;;
        *)
            printf '  [FAIL] %s (missing: %s)\n' "$_ac_desc" "$_ac_needle" >&2
            TESTS_FAIL=$(( TESTS_FAIL + 1 ))
            ;;
    esac
}

assert_rc() {
    _ar_desc="$1"
    _ar_exp="$2"
    _ar_got="$3"
    assert_eq "$_ar_desc" "$_ar_exp" "$_ar_got"
}

# Load library functions without executing main
export RENCAI_TCP_LIB_ONLY=1
# shellcheck disable=SC1090
. "$TUNE_SH"
unset RENCAI_TCP_LIB_ONLY

printf '=== Profile Sizing Tests ===\n'
compute_profile 435 200 45 256 1 yes
assert_eq "tiny low-bw tier" "tiny" "$PROF_TIER"
assert_eq "tiny low-bw rmem_max" "8388608" "$PROF_RMEM_MAX"
assert_eq "tiny low-bw wmem_max (4xBDP snapped)" "8388608" "$PROF_WMEM_MAX"
assert_eq "tiny low-bw rmem_cap" "8388608" "$PROF_RMEM_CAP"
assert_eq "tiny low-bw wmem_cap" "16777216" "$PROF_WMEM_CAP"
assert_eq "tiny low-bw tcp_mem" "12288 18432 24576" "$PROF_TCP_MEM"
assert_eq "tiny swap enables swappiness" "10" "$PROF_SWAPPINESS"
assert_eq "ipv6 ra guard active when fwd=1 & ra=yes" "yes" "$PROF_IPV6_ACCEPT_RA"

compute_profile 512 1000 50 0 0 no
assert_eq "tiny high-bw tier" "tiny" "$PROF_TIER"
assert_eq "tiny high-bw rmem_max" "16777216" "$PROF_RMEM_MAX"
assert_eq "tiny high-bw wmem_max" "33554432" "$PROF_WMEM_MAX"
assert_eq "tiny high-bw tcp_mem" "16384 24576 32768" "$PROF_TCP_MEM"
assert_eq "no swap clears swappiness" "" "$PROF_SWAPPINESS"
assert_eq "ipv6 ra guard off when fwd=0" "no" "$PROF_IPV6_ACCEPT_RA"

compute_profile 1024 1000 120 1024 1 no
assert_eq "small tier" "small" "$PROF_TIER"
assert_eq "small rmem_max clamped to 32M" "33554432" "$PROF_RMEM_MAX"
assert_eq "small wmem_max snapped to 64M" "67108864" "$PROF_WMEM_MAX"
assert_eq "small tcp_mem" "32768 49152 65536" "$PROF_TCP_MEM"
assert_eq "ipv6 ra guard off when ra=no" "no" "$PROF_IPV6_ACCEPT_RA"

compute_profile 2048 1000 100 512 0 no
assert_eq "medium 2G tier" "medium" "$PROF_TIER"
assert_eq "medium 2G rmem_cap 32M" "33554432" "$PROF_RMEM_CAP"
assert_eq "medium tcp_mem empty (auto)" "" "$PROF_TCP_MEM"

compute_profile 4096 1000 100 0 0 no
assert_eq "medium 4G rmem_cap 64M" "67108864" "$PROF_RMEM_CAP"

compute_profile 8192 3000 80 0 0 no
assert_eq "large tier" "large" "$PROF_TIER"
assert_eq "large 3G bw wmem_cap 128M" "134217728" "$PROF_WMEM_CAP"
assert_eq "large 3G bw wmem_max 128M" "134217728" "$PROF_WMEM_MAX"
assert_eq "large 3G bw rmem_max 64M" "67108864" "$PROF_RMEM_MAX"

printf '=== Host:Port Parser Tests ===\n'
parse_host_port "203.0.113.10" "5201"
assert_eq "ipv4 default port host" "203.0.113.10" "$HP_HOST"
assert_eq "ipv4 default port" "5201" "$HP_PORT"

parse_host_port "example.com:8080" "5201"
assert_eq "domain custom port host" "example.com" "$HP_HOST"
assert_eq "domain custom port" "8080" "$HP_PORT"

parse_host_port "[2001:db8::1]:9001" "5201"
assert_eq "bracketed ipv6 custom port host" "2001:db8::1" "$HP_HOST"
assert_eq "bracketed ipv6 custom port" "9001" "$HP_PORT"

parse_host_port "[2001:db8::1]" "5201"
assert_eq "bracketed ipv6 default port host" "2001:db8::1" "$HP_HOST"
assert_eq "bracketed ipv6 default port" "5201" "$HP_PORT"

parse_host_port "2001:db8::1" "5201"
assert_eq "bare ipv6 default port host" "2001:db8::1" "$HP_HOST"
assert_eq "bare ipv6 default port" "5201" "$HP_PORT"

_hp_rc=0; parse_host_port "example.com:70000" "5201" || _hp_rc=$?
assert_rc "invalid port > 65535 rejected" "1" "$_hp_rc"
_hp_rc=0; parse_host_port "example.com:0" "5201" || _hp_rc=$?
assert_rc "invalid port 0 rejected" "1" "$_hp_rc"
_hp_rc=0; parse_host_port "[2001:db8::1:5201" "5201" || _hp_rc=$?
assert_rc "malformed bracket rejected" "1" "$_hp_rc"
_hp_rc=0; parse_host_port "" "5201" || _hp_rc=$?
assert_rc "empty target rejected" "1" "$_hp_rc"

printf '=== iperf3 Parser Tests (client & server) ===\n'
parse_iperf_text <<'EOF'
Connecting to host example.com, port 5201
[  5] local 203.0.113.10 port 43000 connected to 203.0.113.20 port 5201
[ ID] Interval           Transfer     Bitrate         Retr  Cwnd
[  5]   0.00-6.00   sec   738 MBytes  1033 Mbits/sec    0   8.12 MBytes
- - - - - - - - - - - - - - - - - - - - - - - - -
[ ID] Interval           Transfer     Bitrate         Retr
[  5]   0.00-6.00   sec   738 MBytes  1033 Mbits/sec    0             sender
[  5]   0.00-6.04   sec   738 MBytes  1024 Mbits/sec                  receiver
EOF
assert_eq "p1 zero retr status" "OK" "$IPF_STATUS"
assert_eq "p1 zero retr send" "1033.0" "$IPF_SEND_MBPS"
assert_eq "p1 zero retr recv" "1024.0" "$IPF_RECV_MBPS"
assert_eq "p1 zero retr count" "0" "$IPF_RETR"
assert_eq "p1 zero retr pct100" "0" "$IPF_RETR_PCT_X100"

parse_iperf_text <<'EOF'
[ ID] Interval           Transfer     Bitrate         Retr
[  5]   0.00-6.00   sec   738.5 MBytes  1032.4 Mbits/sec  131251             sender
[  5]   0.00-6.04   sec   732.1 MBytes  1024.1 Mbits/sec                  receiver
EOF
assert_eq "p1 high retr status" "OK" "$IPF_STATUS"
assert_eq "p1 high retr count" "131251" "$IPF_RETR"
assert_eq "p1 high retr send decimal" "1032.4" "$IPF_SEND_MBPS"
assert_eq "p1 high retr recv decimal" "1024.1" "$IPF_RECV_MBPS"
assert_eq "p1 high retr pct" "24.20" "$IPF_RETR_PCT"

parse_iperf_text <<'EOF'
[ ID] Interval           Transfer     Bitrate         Retr
[  5]   0.00-6.00   sec   200 MBytes  280 Mbits/sec  1000             sender
[  5]   0.00-6.04   sec   195 MBytes  270 Mbits/sec                  receiver
[SUM]   0.00-6.00   sec   800 MBytes  1115.2 Mbits/sec  6400             sender
[SUM]   0.00-6.04   sec   790 MBytes  1097.1 Mbits/sec                  receiver
EOF
assert_eq "p4 SUM prefers aggregate send" "1115.2" "$IPF_SEND_MBPS"
assert_eq "p4 SUM prefers aggregate recv" "1097.1" "$IPF_RECV_MBPS"
assert_eq "p4 SUM prefers aggregate retr" "6400" "$IPF_RETR"

_bad_rc=0
printf 'iperf3: error - unable to connect to server\n' | parse_iperf_text || _bad_rc=$?
assert_rc "empty/error iperf3 returns non-zero" "1" "$_bad_rc"

# Server-side (-R) sender-only fixture
parse_iperf_text server <<'EOF'
Accepted connection from 203.0.113.20, port 55123
[ ID] Interval           Transfer     Bitrate         Retr
[  5]   0.00-6.00   sec   730 MBytes  1020.5 Mbits/sec   12             sender
EOF
assert_eq "server -R sender-only status" "OK" "$IPF_STATUS"
assert_eq "server -R sender-only send" "1020.5" "$IPF_SEND_MBPS"
assert_eq "server -R sender-only retr" "12" "$IPF_RETR"

# Server-side (-R) -P 4 [SUM] fixture
parse_iperf_text server <<'EOF'
[  5]   0.00-6.00   sec   200 MBytes  280.0 Mbits/sec    4             sender
[SUM]   0.00-6.00   sec   800 MBytes  1120.0 Mbits/sec   18             sender
EOF
assert_eq "server -R SUM prefers aggregate send" "1120.0" "$IPF_SEND_MBPS"
assert_eq "server -R SUM prefers aggregate retr" "18" "$IPF_RETR"

# Server-side receiver-only fixture (client forgot -R)
_wdir_rc=0
parse_iperf_text server <<'EOF' || _wdir_rc=$?
Accepted connection from 203.0.113.20, port 55124
[ ID] Interval           Transfer     Bitrate
[  5]   0.00-6.00   sec   35.0 MBytes  48.9 Mbits/sec                  receiver
EOF
assert_rc "server receiver-only returns 2" "2" "$_wdir_rc"
assert_eq "server receiver-only status WRONG_DIR" "WRONG_DIR" "$IPF_STATUS"

printf '=== ss Snapshot Parser Tests ===\n'
parse_ss_snapshot <<'EOF'
ESTAB 0 0 203.0.113.10:40001 203.0.113.20:5201
	 bbr wscale:12,9 rto:244 rtt:43.6/12.5 cwnd:13 bytes_sent:166 bbr:(bw:516136bps,mrtt:43.4,pacing_gain:2.88,cwnd_gain:2.88) delivery_rate 516648bps reordering:16 minrtt:43.4
ESTAB 0 100 203.0.113.10:40002 203.0.113.20:5201
	 bbr wscale:12,9 rto:246 rtt:45.3/0.2 cwnd:8736 bytes_sent:399762925 bbr:(bw:1108476664bps,mrtt:43.587,pacing_gain:1.25,cwnd_gain:2) delivery_rate 1097815256bps reordering:16 minrtt:43.587
EOF
assert_eq "ss picks highest bytes_sent flow minrtt" "43.587" "$SS_MINRTT"
assert_eq "ss cwnd" "8736" "$SS_CWND"
assert_eq "ss bbr bw" "1108.5M" "$SS_BBR_BW"
assert_eq "ss delivery_rate" "1097.8M" "$SS_DELIVERY"
assert_eq "ss reordering" "16" "$SS_REORD"

printf '=== Calibration Logic Tests ===\n'
assert_eq "step 0 clean headroom" "1030" "$(pick_next_rate 0 0 950 50 1 1000 "")"
assert_eq "step 0 high retr" "1050" "$(pick_next_rate 0 0 1024 130000 2450 1000 "")"
assert_eq "step 1 overshoot steps down" "980" "$(pick_next_rate 1 1050 960 5000 80 1000 "1050")"
assert_eq "step 1 clean saturated steps up" "1100" "$(pick_next_rate 1 1050 1004 0 0 1000 "1050")"
assert_eq "step 2 converged stops" "0" "$(pick_next_rate 2 1050 920 100 2 1000 "1050,1100")"
assert_eq "skip already tried rate" "0" "$(pick_next_rate 1 1050 1004 0 0 1000 "1050,1100")"

is_better_result 1024 0 1024 131251
assert_rc "zero retr beats massive retr at same recv" "0" "$?"
is_better_result 1090 0 980 0
assert_rc "higher recv beats lower recv at zero retr" "0" "$?"
_worse_rc=0
is_better_result 800 500 1020 20 || _worse_rc=$?
assert_rc "much lower recv and higher retr loses" "1" "$_worse_rc"

printf '=== CLI Integration Tests ===\n'
_help="$(sh "$TUNE_SH" --help)"
assert_contains "--help shows Usage" "$_help" "Usage:"
assert_contains "--help shows --iperf-listen" "$_help" "--iperf-listen"
assert_contains "--help shows --test" "$_help" "--test"
assert_contains "--help shows example.com" "$_help" "example.com:5201"

_ver="$(sh "$TUNE_SH" --version)"
assert_eq "--version returns 1.1.0" "1.1.0" "$_ver"

_dry="$(sh "$TUNE_SH" --dry-run --bw 500 --rtt 150 --maxrate 480 --forward)"
assert_contains "--dry-run header" "$_dry" "Dry Run (no changes made)"
assert_contains "--dry-run sets bbr" "$_dry" "net.ipv4.tcp_congestion_control = bbr"
assert_contains "--dry-run sets fq" "$_dry" "net.core.default_qdisc = fq"
assert_contains "--dry-run sets maxrate 480mbit" "$_dry" "maxrate 480mbit"
assert_contains "--dry-run enables ip_forward" "$_dry" "net.ipv4.ip_forward = 1"

_st="$(sh "$TUNE_SH" --status)"
assert_contains "--status header" "$_st" "Status ==="
assert_contains "--status shows OS / Kernel" "$_st" "OS / Kernel:"

printf '=== Interactive Menu Tests ===\n'
_menu7="$(printf '7\n0\n' | RENCAI_TCP_USE_STDIO=1 sh "$TUNE_SH" --menu 2>&1)"
assert_contains "menu shows Chinese title" "$_menu7" "调优工具"
assert_contains "menu option 4 mentions NAT" "$_menu7" "NAT"
assert_contains "menu option 7 runs status" "$_menu7" "Status ==="
assert_contains "menu option 0 exits cleanly" "$_menu7" "已退出"

_menu6="$(printf '6\n\n\n\n0\n' | RENCAI_TCP_USE_STDIO=1 sh "$TUNE_SH" --menu 2>&1)"
assert_contains "menu option 6 runs dry-run" "$_menu6" "Dry Run (no changes made)"

if [ "$(id -u)" -ne 0 ]; then
    _menu1="$(printf '1\n0\n' | RENCAI_TCP_USE_STDIO=1 sh "$TUNE_SH" --menu 2>&1)"
    assert_contains "menu option 1 warns non-root" "$_menu1" "root"
fi

if command -v iperf3 >/dev/null 2>&1; then
    printf '=== Live Loopback iperf3 Server/Client Tests ===\n'
    _lb_srv1="$(mktemp /tmp/rtb-lb1.XXXXXX)"
    iperf3 -s -p 15201 -1 -f m > "$_lb_srv1" 2>&1 &
    _lb_pid1="$!"
    sleep 1
    iperf3 -c 127.0.0.1 -p 15201 -R -t 2 -P 1 >/dev/null 2>&1 || true
    wait "$_lb_pid1" 2>/dev/null || true
    _lb_rc1=0
    parse_iperf_text server < "$_lb_srv1" || _lb_rc1=$?
    rm -f "$_lb_srv1"
    assert_rc "live loopback -R server parse returns 0" "0" "$_lb_rc1"
    assert_eq "live loopback -R server status OK" "OK" "$IPF_STATUS"
    assert_eq "live loopback -R send mbps non-empty" "yes" "$([ -n "$IPF_SEND_MBPS" ] && printf 'yes' || printf 'no')"

    _lb_srv2="$(mktemp /tmp/rtb-lb2.XXXXXX)"
    iperf3 -s -p 15202 -1 -f m > "$_lb_srv2" 2>&1 &
    _lb_pid2="$!"
    sleep 1
    iperf3 -c 127.0.0.1 -p 15202 -t 2 -P 1 >/dev/null 2>&1 || true
    wait "$_lb_pid2" 2>/dev/null || true
    _lb_rc2=0
    parse_iperf_text server < "$_lb_srv2" || _lb_rc2=$?
    rm -f "$_lb_srv2"
    assert_rc "live loopback no -R server parse returns 2" "2" "$_lb_rc2"
    assert_eq "live loopback no -R status WRONG_DIR" "WRONG_DIR" "$IPF_STATUS"
else
    printf '=== Live Loopback iperf3 Tests SKIPPED (iperf3 not installed) ===\n'
fi

printf '\n=== Summary: %s passed, %s failed ===\n' "$(( TESTS_RUN - TESTS_FAIL ))" "$TESTS_FAIL"
[ "$TESTS_FAIL" -eq 0 ]
