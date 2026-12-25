#!/bin/sh
# 只在临时目录模拟 /sys 接口与 AT 命令。
set -eu
src=feeds_patches/qmodem/qmodem/files/usr/share/qmodem
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/wwan0"
sed -n '/^check_dial_prepare()/,/^}/p; /^dial(){/,/^}/p' "$src/modem_dial.sh" |
    sed 's|/sys/class/net/|$work/|g' > "$work/functions"
sed -n '/^get_modem_model()/,/^}/p' "$src/modem_scan.sh" >> "$work/functions"
. "$work/functions"
m_debug() { :; }
set_led() { :; }
set_if() { :; }
exec_pre_dial() { :; }
qmi_dial() { dialed=1; }
mbim_dial() { dialed=1; }
get_sim_status() {
    case "$1" in
        *READY*) sim_state_code=1 ;;
        *) sim_state_code=0 ;;
    esac
}
sleep() {
    elapsed=$((elapsed+$1))
    [ "$elapsed" -le 20 ] || exit 1
}
update_config() {
    modem_netcard=wwan0
    apn=cmnet
    sim=READY
    case "$scenario:$elapsed" in
        no_apn:0) apn="" ;;
        no_device:0) modem_netcard="" ;;
        not_ready:0) sim="NOT READY" ;;
        stale:0) modem_netcard=wwan1 ;;
        stale:5) sim="ERROR" ;;
    esac
}
at() {
    case "$2" in
        'AT+CPIN?') printf 'AT+CPIN?\r\n+CPIN: %s\r\nOK\r\n' "$sim" ;;
        'AT+CFUN=1') [ "$sim" = READY ] || exit 1; cfun=$((cfun+1)) ;;
        *) exit 1 ;;
    esac
}
modem_config=2_1 manufacturer=fibocom state=enabled enable_dial=1
modem_path=/unused at_port=/unused interface_name=2_1 sim_slot=1 dns_list=""
for scenario in ready no_apn no_device not_ready stale bridge en_bridge other mbim; do
    _dial_modem_name=fm150-ae driver=qmi network_bridge=0 en_bridge=0
    elapsed=0 dialed=0 cfun=0 expected=5
    case "$scenario" in
        ready) expected=0 ;;
        stale) expected=10 ;;
        bridge) network_bridge=1 ;;
        en_bridge) en_bridge=1 ;;
        other) _dial_modem_name=other ;;
        mbim) driver=mbim ;;
    esac
    dial
    [ "$dialed:$cfun:$elapsed" = "1:1:$expected" ] || {
        echo "dial prepare $scenario failed: $dialed:$cfun:$elapsed"
        exit 1
    }
done
echo 'FM150 dial preparation OK'

# 其他型号或首条读失败时仍运行完整的型号查询流程。
slot_type=usb
match_config() { case "$1" in *fm150-ae*) modem_name=fm150-ae ;; *OTHER*) modem_name=other ;; esac; }
at() {
    echo "$2" >> "$work/commands"
    case "$scenario:$2" in
        known:AT+CGMM) printf 'AT+CGMM\r\nFM150-AE-00\r\nOK\r\n' ;;
        other:AT+CGMM) printf '+CGMM: OTHER\r\nOK\r\n' ;;
        'retry:AT+CGMM?') printf '+CGMM: "fm150-ae"\r\nOK\r\n' ;;
        *) printf 'ERROR\r\n' ;;
    esac
}
for scenario in known other retry; do
    : > "$work/commands"
    elapsed=0 modem_name=""
    get_modem_model /unused
    count=$(wc -l < "$work/commands" | tr -d ' ')
    case "$scenario" in
        known) [ "$modem_name:$elapsed:$count" = fm150-ae:1:1 ] ;;
        other) [ "$modem_name:$elapsed:$count" = other:3:3 ] ;;
        retry) [ "$modem_name:$elapsed:$count" = fm150-ae:3:3 ] ;;
    esac
done
echo 'FM150 model detection OK'
