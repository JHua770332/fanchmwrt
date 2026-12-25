#!/bin/sh
# 不访问串口或真实网络。用子进程模拟正常连接、WDS 阻塞和提前退出。
set -eu
src=feeds_patches/qmodem/qmodem/files/usr/share/qmodem/modem_dial.sh
work=$(mktemp -d)
export work
parent=
cleanup() {
    if [ -n "$parent" ]; then
        kill -TERM "$parent" 2>/dev/null || :
        wait "$parent" || :
    fi
    rm -rf "$work"
}
trap cleanup EXIT
sed -n '/^fm150_stack_ready()/,/^at_dial()/p' "$src" | sed -e '$d' -e 's/limit=30/limit=3/' > "$work/functions"
cat > "$work/fake-cm" <<'EOF'
#!/bin/sh
echo "$$ $*" >> "$work/args"
case "$scenario:$2" in
    early:-6) exit 1 ;;
    hang:-6) trap '' TERM ;;
    ready:-6) touch "$work/connected" ;;
esac
exec sleep 25
EOF
chmod +x "$work/fake-cm"
cat > "$work/driver" <<'EOF'
. "$work/functions"
modem_netcard=wwan0
interface6_name=2_1v6
m_debug() { echo "$*" >> "$work/events"; }
ubus() { echo "$*" >> "$work/ubus"; }
ifdown() { echo "$*" >> "$work/down"; }
ip() {
    case "$*" in
        'addr flush dev wwan0 scope global') rm -f "$work/connected" ;;
        '-6 route flush default dev wwan0'|'-6 addr flush dev wwan0 scope global') echo "$*" >> "$work/flushed" ;;
        '-4 addr show dev wwan0 scope global') echo 'inet 192.0.2.1/24' ;;
        '-4 route show default dev wwan0') echo 'default dev wwan0' ;;
        '-6 addr show dev wwan0 scope global')
            case "$scenario" in
                tentative) echo 'inet6 2001:db8::1/64 scope global tentative' ;;
                noroute) echo 'inet6 2001:db8::1/64 scope global' ;;
                *) [ ! -e "$work/connected" ] || echo 'inet6 2001:db8::1/64 scope global' ;;
            esac ;;
        '-6 route show default dev wwan0') [ "$scenario" = noroute ] || echo 'default dev wwan0' ;;
        *) exit 2 ;;
    esac
}
fm150_qmi_dial "$work/fake-cm" -s cmnet -i wwan0 -d -M 11
EOF
export scenario
for scenario in ready hang early tentative noroute cancel; do
    rm -f "$work/down" "$work/args" "$work/events" "$work/ubus" "$work/flushed"
    touch "$work/connected"
    sh "$work/driver" &
    parent=$!
    i=0
    while :; do
        case "$scenario" in
            cancel) [ ! -s "$work/args" ] || break ;;
            ready) grep -q 'dual stack ready' "$work/events" 2>/dev/null && break ;;
            *) grep -q ' -4 -s cmnet' "$work/args" 2>/dev/null && break ;;
        esac
        i=$((i+1))
        [ "$i" -lt 100 ] || { cat "$work/events"; exit 1; }
        sleep 0.1
    done
    kill -TERM "$parent"
    wait "$parent"
    parent=
    grep -qx 'call network.interface.2_1v6 up' "$work/ubus"
    sed 's/^[0-9]* //' "$work/args" > "$work/actual"
    echo '-4 -6 -s cmnet -i wwan0 -d -M 11' > "$work/expected"
    case "$scenario" in
        ready|cancel) [ ! -e "$work/down" ] && [ ! -e "$work/flushed" ] || exit 1 ;;
        *) grep -qx '2_1v6' "$work/down"
           [ "$(wc -l < "$work/flushed")" -eq 2 ]
           echo '-4 -s cmnet -i wwan0 -d -M 11' >> "$work/expected" ;;
    esac
    diff -u "$work/expected" "$work/actual"
    while read -r pid args; do
        if kill -0 "$pid" 2>/dev/null; then echo "leaked child $pid"; exit 1; fi
    done < "$work/args"
    echo "FM150 QMI $scenario OK"
done
