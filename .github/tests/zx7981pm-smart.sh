#!/bin/bash
# Run with mocked netifd, AT, CM and public endpoints. No network access.
set -e
m=feeds_patches/qmodem/qmodem/files/usr/share/qmodem
b=target/linux/mediatek/filogic/base-files/usr
w=$(mktemp -d)
export w
trap 'rm -rf "$w"' EXIT
mkdir "$w/1_1_dir"
. "$m/smart_pdp.sh"
sed -n '/^wan_zone()/,/^flush_if()/p' "$m/modem_dial.sh" | sed '$d' > "$w/func"
sed -n '/^qmi_dial()/,/^at_auto_dial()/p' "$m/modem_dial.sh" | sed '$d' >> "$w/func"
. "$w/func"
modem_config=1_1
MODEM_RUNDIR=$w
interface_name=cell
interface6_name=cellv6
set_modem_netcard=usb0
driver=ecm
manufacturer=quectel
platform=unisoc
_dial_modem_name=rm500u-cn
pdp_index=1
apn=cmnet
m_debug() { echo "$*" >> "$w/log"; }
at() { echo "$2" >> "$w/at"; }
ifup() { echo "up $1" >> "$w/actions"; }
ifdown() { echo "down $1" >> "$w/actions"; }
uci() {
    [ "$1" = -q ] && shift
    case "$1:$2" in
        show:firewall) printf 'firewall.@zone[0]=zone\nfirewall.guest=zone\nfirewall.external=zone\n' ;;
        get:firewall.external.name) echo wan ;;
        get:firewall.guest.name) echo guest ;;
        get:firewall.external.network) echo "wan wan6 cell" ;;
        add_list:firewall.external.network=cellv6) echo added >> "$w/zone" ;;
        get:qmodem.1_1.pdp_type) echo "${configured:-smart}" ;;
        get:qmodem.1_1.enable_dial|get:qmodem.main.enable_dial) echo 1 ;;
        get:qmodem.1_1.state) echo enabled ;;
        get:network.cell.modem_config) echo 1_1 ;;
        get:network.cellv6.modem_config) echo "${owner:-1_1}" ;;
        get:network.cell.device) echo usb0 ;;
        get:*) return 1 ;;
        *) echo "unexpected write $*" >&2; exit 1 ;;
    esac
}
pdp_now() { echo "$clock"; }
ip() {
    case "$*" in
        '-o addr show dev usb0 scope global')
            case "$net" in
                missing) return 1 ;;
                v4|noroute) echo '3: usb0 inet 100.64.0.1/30 scope global' ;;
                v6) echo '3: usb0 inet6 2001:db8::1/64 scope global' ;;
                *) echo '3: usb0 inet6 fd00::1/64 scope global' ;;
            esac ;;
        '-4 route show table all dev usb0'|'-6 route show table all dev usb0')
            if [ "$net" != noroute ]; then echo 'default via gateway'; fi ;;
        *) exit 4 ;;
    esac
}
select_mode() {
    requested_pdp=$1
    pdp_type=$1
    pdp_select
    clock=0
    pdp_start
}
[ "$(wan_zone)" = external ]
append_to_fw_zone external cell
[ ! -f "$w/zone" ]
append_to_fw_zone external cellv6
[ "$(cat "$w/zone")" = added ]
for mode in ip ipv6 ipv4v6; do
    select_mode "$mode"
    [ "$pdp_type:$pdp_reason" = "$mode:manual" ]
done
_dial_modem_name=fm150-ae
for mode in smart ipv4v6; do
    select_mode "$mode"
    [ "$pdp_type:$pdp_reason" = ip:compat ]
done
_dial_modem_name=rm500u-cn
en_bridge=1
select_mode smart
[ "$pdp_reason" = managed ]
en_bridge=0
for net in v4 v6; do
    select_mode smart
    if pdp_fallback_due; then exit 1; fi
    [ "$pdp_reason" = trial ]
    if pdp_fallback_due; then exit 1; fi
    [ "$pdp_reason" = established ]
    net=none
    clock=300
    if pdp_fallback_due; then exit 1; fi
done
select_mode smart
at_dial
[ "$pdp_type" = ipv4v6 ]
grep -q 'AT+CGDCONT=1,"IPV4V6","cmnet"' "$w/at"
for clock in 20 35 59; do if pdp_fallback_due; then exit 1; fi; done
clock=61
net=missing
if pdp_fallback_due; then exit 1; fi
net=noroute
for clock in 62 75; do if pdp_fallback_due; then exit 1; fi; done
configured=ip
if pdp_fallback_due; then exit 1; fi
configured=smart
if pdp_fallback_due; then pdp_fallback; else exit 1; fi
at_dial
grep -q 'AT+CGDCONT=1,"IP","cmnet"' "$w/at"
[ "$(cat "$w/actions")" = "$(printf 'down cellv6\nup cell')" ]
[ "$requested_pdp:$pdp_type:$pdp_reason" = smart:ip:fallback ]
if pdp_fallback_due; then exit 1; fi
select_mode smart
[ "$pdp_type" = ipv4v6 ]
owner=another
pdp_fallback
[ "$(grep -c '^down ' "$w/actions")" = 1 ]
# A stale route and a dead, expired or unrelated dial process must not mask a failure.
select_mode smart
net=v4
if pdp_fallback_due; then exit 1; fi
net=none
for clock in 40 55; do if pdp_fallback_due; then exit 1; fi; done
clock=61
if ! pdp_fallback_due; then exit 1; fi
sed -n '/^pdp_grace()/,/^}/p' "$b/bin/zx7981pm-simauto" |
    sed 's|/var/run/qmodem/|$w/|g;s|/proc/|$w/|g' > "$w/grace"
. "$w/grace"
sim_modem_section() { echo 1_1; }
mkdir "$w/$$"
printf '/bin/sh\000/usr/share/qmodem/modem_dial.sh\0001_1\000dial\000' > "$w/$$/cmdline"
pdp_grace 61
pdp_fallback
pdp_grace 119
if pdp_grace 120; then exit 1; fi
echo 'other' > "$w/$$/cmdline"
if pdp_grace 80; then exit 1; fi

# Drive the real supervisor with an accelerated clock. No concurrent or orphan CM.
cat > "$w/cm" <<'STUB'
#!/bin/sh
trap 'echo "stop $$" >> "$w/children"; exit 0' TERM
echo "start $$ $*" >> "$w/children"
while :; do sleep 0.02; done
STUB
chmod +x "$w/cm"
(
    trap - EXIT
    cm_bin="$w/cm"
    select_mode smart
    clock=75
    sleep() { command sleep 0.1; }
    pdp_run_cm -i usb0
) &
supervisor=$!
for ((i=0; i<100; i++)); do
    if grep -q ' -4 -i usb0' "$w/children" 2>/dev/null; then break; fi
    sleep 0.05
done
kill -TERM "$supervisor"
wait "$supervisor"
awk 'NR==1 && $1=="start" && $3=="-4" && $4=="-6" {a=$2}
     NR==2 && $1=="stop" && $2==a {ok=1}
     NR==3 && $1=="start" && $3=="-4" && $4=="-i" {b=$2}
     NR==4 && $1=="stop" && $2==b {ok++}
     END {exit !(NR==4 && ok==2 && a && b && a!=b)}' "$w/children"

# Verify actual CM argument boundaries. Authentication must not leak into logs.
pdp_run_cm() { printf '%s\n' "$@" > "$w/args"; }
modem_netcard=wwan1_1
username='user name'
password='secret*'
qmi_dial
grep -Fxq 'user name' "$w/args"
grep -Fxq 'secret*' "$w/args"
grep -Fxq 'wwan1' "$w/args"
if grep -q secret "$w/log"; then exit 1; fi

# Run the interface setup without touching system UCI or services.
(
    set +e
    set_led() { :; }
    handle_5gethernet() { :; }
    uci() {
        [ "$1" = -q ] && shift
        case "$1:$2" in
            show:firewall) echo firewall.external=zone ;;
            get:firewall.external.name) echo wan ;;
            get:firewall.external.network) echo "wan wan6 cell cellv6" ;;
            get:*) return 1 ;;
            *) echo "$*" >> "$w/uci" ;;
        esac
    }
    modem_netcard=usb0
    for mode in smart ip ipv6 ipv4v6; do
        select_mode "$mode"
        : > "$w/uci"
        : > "$w/actions"
        set_if || exit 1
        case "$mode" in
            smart)
                grep -Fxq "set network.cellv6.device=usb0" "$w/uci" || exit 1
                if grep -q 'network.lan' "$w/uci"; then exit 1; fi
                [ "$(cat "$w/actions")" = "$(printf 'up cell\nup cellv6')" ] || exit 1 ;;
            ip) [ "$(cat "$w/actions")" = 'up cell' ] || exit 1 ;;
            ipv6)
                grep -Fxq "set network.cellv6.device=usb0" "$w/uci" || exit 1
                [ "$(cat "$w/actions")" = 'up cellv6' ] || exit 1 ;;
            ipv4v6) grep -Fxq "set network.cellv6.device=@cell" "$w/uci" || exit 1 ;;
        esac
    done
)

# Exercise the packaged probe with per-family routing, DNS and ICMP failures.
sed 's|/var/lock/|$w/|g' "$b/bin/zx7981pm-pdp-probe" > "$w/probe"
cat > "$w/ip" <<'STUB'
#!/bin/sh
case "$*" in
    '-o -4 addr show dev usb0 scope global') echo '2: usb0 inet 100.64.2.3/24 scope global' ;;
    '-o -6 addr show dev usb0 scope global') echo '2: usb0 inet6 fd01::1/64 scope global'
        [ "$fault" = v4 ] || echo '2: usb0 inet6 2001:db8::1/64 scope global' ;;
    '-4 route show table all dev usb0'|'-6 route show table all dev usb0')
        [ "$fault" = offline ] || echo default ;;
    *) exit 1 ;;
esac
STUB
cat > "$w/ping" <<'STUB'
#!/bin/sh
[ "$5:$6" = '-I:usb0' ] || exit 1
[ "$fault" != blocked ] && [ "$7" = 119.29.29.29 ] || exit 1
echo "64 bytes from $7: seq=0 ttl=64 time=17.5 ms"
STUB
cp "$w/ping" "$w/ping6"
cat > "$w/curl" <<'STUB'
#!/bin/sh
[ "$3:$4" = '--interface:if!usb0' ] || exit 1
case "$fault" in blocked) echo 1.2.3.4; exit 7 ;; bad) echo '<html>|200' ;; redirect) echo '203.0.113.1|302' ;; *)
    case "$2" in -4) echo '203.0.113.1|200' ;; -6) echo '2001:db8::1|200' ;; esac ;;
esac
STUB
printf '#!/bin/sh\nexit 0\n' > "$w/flock"
chmod +x "$w/"{ip,ping,ping6,curl,flock}
export PATH="$w:$PATH"
for fault in good v4 offline blocked bad redirect; do
    export fault
    data=$(sh "$w/probe" usb0)
    case "$fault" in
        good) expr='.v4.latency=="17.5" and .v4.address=="100.64.2.3" and .v4.public=="203.0.113.1" and .v6.state=="https"' ;;
        v4) expr='.v6.state=="no_address" and .v4.state=="ping"' ;;
        offline) expr='.v4.state=="no_route" and .v6.state=="no_route"' ;;
        blocked) expr='.v4.state=="unconfirmed" and .v6.state=="unconfirmed"' ;;
        bad|redirect) expr='.v4.public=="" and .v6.public==""' ;;
    esac
    echo "$data" | jq -e "$expr" >/dev/null
done
if sh "$w/probe" 'bad name'; then exit 1; fi
echo "Smart PDP, modem isolation, firewall mapping and dual-family probes OK"
