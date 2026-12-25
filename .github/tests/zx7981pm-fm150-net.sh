#!/bin/sh
# 只在临时目录模拟 UCI 和 ubus。验证拨号配置、迁移和重拨，不访问路由器。
set -eu
src=feeds_patches/qmodem/qmodem/files/usr/share/qmodem/modem_dial.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
sed -n '/^qm_set()/,/^flush_if()/p' "$src" | sed -e '$d' -e 's|/etc/init.d/firewall|mock_firewall|g' -e 's|/etc/init.d/odhcpd|mock_odhcpd|g' > "$work/functions"
. "$work/functions"
mock_firewall() { echo "firewall $*" >> "$work/events"; }
mock_odhcpd() { echo "odhcpd $*" >> "$work/events"; }
set_led() { :; }
handle_5gethernet() { :; }
m_debug() { :; }
ubus() { echo "ubus $*" >> "$work/events"; }
uci() {
    [ "$1" != -q ] || shift
    local path="$work/${2%%=*}" value="${2#*=}"
    case "$1" in
        set|add_list|delete) echo "$1 $2" >> "$work/events" ;;
    esac
    case "$1" in
        get) [ -f "$path" ] && cat "$path" ;;
        show) [ "$2" = firewall ] && cat "$work/firewall" ;;
        set) printf '%s\n' "$value" > "$path" ;;
        add_list)
            if [ -s "$path" ]; then value="$(cat "$path") $value"; fi
            printf '%s\n' "$value" > "$path"
            ;;
        delete) [ -f "$path" ] || return 1; rm -f "$path" "$path".* ;;
        commit) echo "commit $2" >> "$work/events" ;;
        *) echo "unknown command $*" >&2; return 1 ;;
    esac
}
modem_config=2_1 interface_name=2_1 interface6_name=2_1v6
manufacturer=fibocom driver=qmi platform=qualcomm _dial_modem_name=fm150-ae
extend_prefix=1 ra_master=0 modem_netcard=wwan0 pdp_type=ipv4v6 metric=11
network_bridge=0 en_bridge=0 dns_list="" ethernet_5g=""
run() {
    : > "$work/events"
    set_if || { cat "$work/events"; exit 1; }
}
same() {
    [ "$(uci get "$1" || :)" = "$2" ] || { echo "wrong UCI $1 expected $2 got $(uci get "$1")"; exit 1; }
}
quiet_config() {
    if grep -Ev '^ubus call network\.interface\..* up$' "$work/events"; then echo "Unnecessary updates" >&2; exit 1; fi
}
cat > "$work/firewall" <<'ZONES'
firewall.@zone[0]=zone
firewall.guest=zone
firewall.custom=zone
firewall.rule=rule
ZONES
uci set 'firewall.@zone[0].name=lan'
uci set 'firewall.@zone[0].network=lan'
uci set firewall.guest.name=guest
uci set firewall.guest.network=guest
uci set firewall.custom.name=wan
uci set 'firewall.custom.network=wan wan6'
uci set network.lan=interface
uci set network.lan.ip6assign=60
run
same firewall.custom.network 'wan wan6 2_1 2_1v6'
same firewall.guest.network guest
same network.2_1.proto dhcp
same network.2_1.device wwan0
same network.2_1v6.proto dhcpv6
same network.2_1v6.reqaddress none
same network.2_1v6.reqprefix no
same network.2_1v6.extendprefix 1
same network.2_1v6.device @2_1
same network.lan.ip6assign 64
[ "$(grep -c '^ubus call network reload$' "$work/events")" = 1 ]
[ "$(grep -c '^firewall reload$' "$work/events")" = 1 ]
run
quiet_config
echo 'new dual stack and idempotency OK'
uci delete network.2_1v6.reqprefix
uci set network.2_1v6.reqaddress=try
uci set network.lan.ip6assign=62
metric=15
dns_list='192.0.2.1 192.0.2.2'
run
same network.2_1v6.reqaddress try
same network.2_1v6.reqprefix no
same network.lan.ip6assign 62
same network.2_1.metric 15
same network.2_1v6.metric 15
same network.2_1.dns "$dns_list"
same network.2_1.peerdns 0
! grep -q firewall "$work/events" || exit 1
run
quiet_config
dns_list=''
run
same network.2_1.dns ''
same network.2_1.peerdns ''
uci set network.2_1.dns=192.0.2.5
run
same network.2_1.dns 192.0.2.5
quiet_config
echo 'migration, metric and DNS OK'
uci set firewall.custom.network=wan
uci set 'firewall.guest.network=guest 2_1'
uci set firewall.custom.name=external
run
same firewall.custom.network wan
same firewall.guest.network 'guest 2_1'
quiet_config
echo 'preserve custom zone and missing WAN OK'
uci set 'firewall.@zone[0].name=wan'
uci set 'firewall.@zone[0].network=wan'
run
same 'firewall.@zone[0].network' 'wan 2_1v6'
same firewall.guest.network 'guest 2_1'
run
quiet_config
echo 'anonymous WAN OK'
pdp_type=ipv6
run
same network.2_1 ''
same network.2_1v6.device wwan0
run
quiet_config
pdp_type=ip
run
same network.2_1v6 ''
same network.2_1.device wwan0
run
quiet_config
echo 'explicit single stack OK'

# 只针对 FM150 非桥接 QMI 扩展前缀模式自动设置 RA 参数。
pdp_type=ipv4v6
for scenario in bridge en_bridge other mbim no_extend; do
    network_bridge=0 en_bridge=0 _dial_modem_name=fm150-ae driver=qmi extend_prefix=1
    case "$scenario" in
        bridge) network_bridge=1 ;;
        en_bridge) en_bridge=1 ;;
        other) _dial_modem_name=other ;;
        mbim) driver=mbim ;;
        no_extend) extend_prefix=0 ;;
    esac
    run
    same network.2_1v6.reqprefix ''
    same network.2_1v6.reqaddress ''
    run
    quiet_config
    uci delete network.2_1v6
done
echo 'FM150 QMI RA defaults limited to supported mode OK'


# 两个别名都要先检查。未由此模块管理的接口发生冲突时，不允许留下未提交的写入。
uci set network.lan.proto=static
uci set network.lan.device=br-lan
interface_name=lan interface6_name=lanv6
: > "$work/events"
if set_if; then echo 'claimed LAN interface'; exit 1; fi
[ ! -s "$work/events" ]
same network.lan.proto static
same network.lan.device br-lan
interface_name=usbwan interface6_name=usbwanv6
uci set network.usbwanv6=interface
uci set network.usbwanv6.modem_config=3_4
: > "$work/events"
if set_if; then echo 'claimed second modem'; exit 1; fi
[ ! -s "$work/events" ]
same network.usbwan ''
same network.usbwanv6.modem_config 3_4
echo 'no writes on alias conflict OK'
sed -n '/^hang()/,/^}/p' "$src" > "$work/hang"
. "$work/hang"
wwan_hang() { :; }
ifdown() { echo "stop $1" >> "$work/events"; }
flush_if() { echo flush >> "$work/events"; }
interface_name=2_1 interface6_name=2_1v6 state=enabled enable_dial=1 modem_path=/unused
extend_prefix=1
run
uci set network.2_1v6.reqaddress=try
: > "$work/events"
hang
[ "$(cat "$work/events")" = "$(printf 'stop 2_1v6\nstop 2_1')" ]
run
quiet_config
same network.2_1v6.reqaddress try
state=disabled
: > "$work/events"
hang
[ "$(cat "$work/events")" = flush ]
echo 'keep managed interfaces across QMI redial OK'
