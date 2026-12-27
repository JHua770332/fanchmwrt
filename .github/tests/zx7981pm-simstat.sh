#!/bin/sh
# Run from the repository root. Stub all modem I/O and isolate the real cache and locks.
set -eu
src=target/linux/mediatek/filogic/base-files/usr/bin/zx7981pm-simstat
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export work
sed -e 's|^\. /usr/lib/zx7981pm-sim.sh$|. "$work/sim.sh"|' \
    -e 's|/usr/bin/zx7981pm-simstat --refresh|refresh_test_cache --refresh|g' \
    -e 's|/tmp/zx7981pm|$work/zx7981pm|g' "$src" > "$work/simstat"
cp target/linux/mediatek/filogic/base-files/usr/lib/zx7981pm-sim.sh "$work/sim.sh"
cat >> "$work/sim.sh" <<'EOF'
SIM_CACHE=$work/cache
refresh_test_cache() {
	[ -f "$work/allow-refresh" ] && sh "$work/simstat" "$@"
}
sim_norm_slot() { echo 0; }
sim_ucfg() { echo 0; }
sim_slot_name() { echo test; }
sim_at_port() { echo mock; }
sim_modem_vendor() { echo "$vendor"; }
sim_lock_alive() { [ -e "$work/switching" ]; }
sim_io_acquire() { return 0; }
sim_ucfg_default() { echo "$2"; }
sim_iface_up() { return 0; }
sim_modem_is_fibocom() { [ "$vendor" = fibocom ]; }
sim_at() {
	echo "$1" >> "$work/read-at"
	case "$1" in
		'AT+GTDUALSIM?'|'AT+QUIMSLOT?')
			if [ "$changed" = 1 ]; then
				if [ -e "$work/channel" ]; then echo '+QUIMSLOT: 2'; return; fi
				touch "$work/channel"
			fi
			if [ -n "$channel" ]; then printf '%s\n' "$channel"
			elif [ "$vendor" = fibocom ]; then echo '+GTDUALSIM: 0,"SUB1","No Service"'
			else echo '+QUIMSLOT: 1'; fi ;;
		'AT+ICCID'|'AT+QCCID')
			if [ -n "$card" ]; then printf '%s\n' "$card"; else echo '+CCID: "0000000000000000001F"'; fi ;;
		'AT+CCID') printf '%s\n' "$fallback" ;;
		'AT+CPIN?') echo "${pin:-+CPIN: READY}" ;;
		'AT+GTCCINFO?'|'AT+QENG="servingcell"') cat "$work/cell" ;;
		'AT+GTCAINFO?') printf '%s\n' "$ca" ;;
	esac
}
EOF

# Only current-slot data inside the stale window may reach the toolbar.
now=$(date +%s)
cached() { sh "$work/simstat" --cached; }
[ "$(cached)" = null ]
for entry in "$now|1" "$((now - 180))|0" "$((now - 30))|0" "$((now + 180))|0"; do
	echo "$entry|{}" > "$work/cache"
	[ "$(cached)" = null ]
done
for ts in "$now" "$((now - 17))"; do
	echo "$ts|0|{}" > "$work/cache"
	[ "$(cached)" = '{}' ]
done
touch "$work/switching"
cached | python3 -c 'import json, sys; assert json.load(sys.stdin)["busy"] == 1'
rm "$work/switching"
[ ! -e "$work/read-at" ]

check_cell() {
	rm -f "$work/cache"
	cat > "$work/cell"
	sh "$work/simstat" | python3 -c '
import json, sys
stat = json.load(sys.stdin)
assert stat["code"] == "12", stat
actual = "|".join(stat[k] for k in ("rat","band","bw","arfcn","pci","rsrp","rsrq","sinr"))
assert actual == sys.argv[1], (actual,sys.argv[1])
' "$1"
}

export vendor=fibocom ca='+GTCAINFO: "PCC",5078,123,500,500'
check_cell 'NR5G-SA|78|100|636666|0|-91|-10.5|0' <<'EOF'
AT+GTCCINFO?
+GTCCINFO:
NR service cell:
1,9,460,00,ABC,1A,636666,0,5078,0,47,55,66,66
2,9,460,00,DEF,1B,640000,1,5041,500,66,55,60,64
OK
EOF

cached | python3 -c '
import sys,json
s=json.load(sys.stdin)
assert s["plmn"]=="46000" and s["tac"]=="ABC" and s["cellid"]=="1A",s'
check_cell 'LTE|3|20|1850|21|-101|-10|6.5' <<'EOF'
+GTCCINFO: LTE service cell: 1,4,460,01,ABC,1A,1850,21,103,100,60,55,40,20
EOF

check_cell 'NR5G-NSA|41|80|504990|1|-101|-10|6.5' <<'EOF'
+GTCCINFO: LTE-NR service cell:
1,4,460,01,ABC,1A,1850,21,103,100,60,55,40,20
1,9,460,01,ABC,1A,504990,1,5041,400,49,55,65,66
EOF

ca='ERROR'
check_cell 'NR5G-SA|41||504990|0|||' <<'EOF'
+GTCCINFO: NR service cell: 1,9,460,01,ABC,1A,504990,0,5041,0,-,55,,-
EOF

check_cell '|||||||' <<'EOF'
+GTCCINFO:
NR service cell:
2,9,460,00,ABC,1A,636666,3,5078,0,47,55,66,66
EOF

vendor=quectel
check_cell 'LTE|3|20|1850|0|-98|-9.5|0' <<'EOF'
+QENG: "servingcell","NOCONN","LTE","FDD",460,00,1A,0,1850,3,5,5,ABC,-98,-9.5,-70,0
EOF

check_cell 'LTE|7|1.4|2850|22|-98||' <<'EOF'
+QENG: "LTE","FDD",460,00,1A,22,2850,7,5,0,ABC,-98,-,-70,-
EOF

check_cell 'NR5G-SA|78|100|636666|0|-85|-10|16' <<'EOF'
+QENG: "servingcell","CONNECT","NR5G-SA","TDD",460,00,1A,0,ABC,636666,78,12,-85,-10,16
EOF

check_cell 'NR5G-NSA|41|80|504990|0|-98|-9|15' <<'EOF'
+QENG: "servingcell","NOCONN"
+QENG: "LTE","FDD",460,00,1A,22,1850,3,5,5,ABC,-98,-9,-70,15
+QENG: "NR5G-NSA",460,00,0,-90,15,-11,504990,41,10
EOF

check_cell 'NR5G-NSA|78||636666|0|-98|-9|15' <<'EOF'
+QENG: "servingcell","NOCONN"
+QENG: "LTE","FDD",460,00,1A,22,1850,3,5,5,ABC,-98,-9,-70,15
+QENG: "NR5G-NSA",460,00,0,-90,15,-11,636666,78
EOF

cp "$work/cell" "$work/previous-cell"
# The overview reuses the serving-cell reply, including LTE anchor IDs on NSA.
check_cell 'NR5G-NSA|41|80|504990|0|-98|-9|15' <<'EOF_CELL'
+QENG: "servingcell","NOCONN"
+QENG: "LTE","FDD",460,00,01AF,22,1850,3,5,5,00BC,-98,-9,-70,15
+QENG: "NR5G-NSA",460,00,0,-90,15,-11,504990,41,10
EOF_CELL
cached | python3 -c '
import sys,json
s=json.load(sys.stdin)
assert s["plmn"]=="46000" and s["cellid"]=="01AF" and s["tac"]=="00BC" and s["service"]=="NOCONN",s
assert s["anchor"]=="3" and s["anchor_ids"]=="1" and s["rssi"]=="-70",s'
check_cell '|||||||' <<'EOF_CELL'
+QENG: "servingcell","SEARCH"
EOF_CELL
cached | python3 -c '
import sys,json
s=json.load(sys.stdin)
assert s["service"]=="SEARCH" and not s["tac"] and not s["cellid"],s'

# Run the separate WEB helper with the same isolated lock and a simulated AT port.
sed 's|^\. /usr/lib/zx7981pm-sim.sh$|. "$work/web.sh"|' "$(dirname "$src")/zx7981pm-webquery" > "$work/webquery"
cat > "$work/web.sh" <<'EOF_WEB'
. "$work/sim.sh"
sim_at() {
	echo "$1" >> "$work/web-at"
	case "$1" in
		'AT+CGMR') printf 'AT+CGMR\nRevision: RM500UCN_DEMO1\nOK\n' ;;
		'AT+CCLK?') echo '+CCLK: "26/12/27,13:14:15+32"' ;;
		'AT+CEREG?') echo '+CEREG: 2,5' ;;
		'AT+C5GREG?') echo '+C5GREG: 1,1' ;;
		'AT+QCAINFO') echo '+QCAINFO: "PCC",636666,12,"NR5G BAND 78"' ;;
		'AT+GTCAINFO?') echo '+GTCAINFO: "PCC",5078,123,500,500' ;;
		*) exit 1 ;;
	esac
}
EOF_WEB
touch "$work/switching"
if sh "$work/webquery" profile nr; then exit 1; fi
rm "$work/switching"
if sh "$work/webquery" unknown; then exit 1; fi
if sh "$work/webquery" gcell; then exit 1; fi
[ ! -e "$work/web-at" ]
sh "$work/webquery" profile nr > "$work/result"
grep -q '^FW RM500UCN_DEMO1$' "$work/result"
grep -q '^+C5GREG:' "$work/result"
grep -q '^+QCAINFO:' "$work/result"
[ "$(wc -l < "$work/web-at")" -eq 5 ]
vendor=fibocom sh "$work/webquery" profile > "$work/result"
grep -q '^+GTCAINFO:' "$work/result"
if grep -q '^+C5GREG:' "$work/result"; then exit 1; fi

cat >> "$work/web.sh" <<'EOF_CONFIG'
sim_modem_model() { echo rm500u-cn; }
sim_at() {
	echo "$1" >> "$work/calls"
	case "$1" in
		'AT+QUIMSLOT?') echo '+QUIMSLOT: 2' ;;
		'AT+QNWPREFCFG="nr5g_band"') printf '+QNWPREFCFG: "nr5g_band",'; cat "$work/band" ;;
		'AT+QNWPREFCFG="nr5g_band",78') echo 78 > "$work/band"; echo OK ;;
		'AT+QNWLOCK="common/5g"') printf '+QNWLOCK: "common/5g",'; cat "$work/lock" ;;
		'AT+QNWLOCK="common/5g",1,633984,0') echo '1,633984,0' > "$work/lock"; echo OK ;;
		'AT+CGDCONT?') echo '+CGDCONT: 1,"IP","cmnet"' ;;
		'AT+CGACT?') echo '+CGACT: 1,1' ;;
		'AT+QCFG="usbnet"') echo '+QCFG: "usbnet",1' ;;
		'AT+QENG="neighbourcell"') echo '+QENG: "neighbourcell","NR5G",633984,0,-80,-10' ;;
		*) echo ERROR ;;
	esac
}
EOF_CONFIG
echo '41:78' > "$work/band"
echo 0 > "$work/lock"
if vendor=fibocom sh "$work/webquery" apply nr5g_band 78 41:78 mock; then exit 1; fi
if sh "$work/webquery" apply nr5g_band 78 41:78 wrong; then exit 1; fi
[ ! -f "$work/calls" ]
if sh "$work/webquery" slot wrong; then exit 1; fi
sh "$work/webquery" slot mock | grep -qx 1
sh "$work/webquery" radio > "$work/result"
grep -qx 'PREF nr5g_band 41:78' "$work/result"
grep -qx 'CELL 5g 0' "$work/result"
if sh "$work/webquery" apply nr5g_band 78 41 mock; then exit 1; fi
[ "$(cat "$work/band")" = '41:78' ]
sh "$work/webquery" apply nr5g_band 78 41:78 mock | grep -qx 'PREF nr5g_band 78'
sh "$work/webquery" cell 5g 1,633984,0 0 mock | grep -qx 'CELL 5g 1,633984,0'
sh "$work/webquery" contexts | grep -qx '+CGACT: 1,1'
sh "$work/webquery" neighbors | grep -q '^+QENG:'
echo 'Mock radio reads, constrained writes and post-write verification OK'


mv "$work/previous-cell" "$work/cell"
# Live requests must bypass even fresh cache and never refill invalid samples.
export channel='+QUIMSLOT: 2' pin=' +CPIN: "READY" ' card=ERROR fallback='0000000000000000002F'
sh "$work/simstat" --live | python3 -c '
import sys,json
s=json.load(sys.stdin)
assert s["slotval"]=="1" and s["qslot"]=="2" and s["iccid"].endswith("002") and s["pin_code"]=="12",s'
# RM500U-CN: both QCCID and CCID can contain a letter inside the identifier.
export card='+QCCID: "000000000000c0000002"' fallback=ERROR
for source in primary secondary; do
	if [ "$source" = secondary ]; then card=ERROR; fallback='+CCID: 000000000000C0000002'; fi
	sh "$work/simstat" --live | python3 -c '
import sys,json
s=json.load(sys.stdin)
assert s["slotval"]=="1" and s["qslot"]=="2" and s["pin_code"]=="12"
assert s["code"]=="12" and s["iccid"]=="000000000000C0000002" and s["run"]==1 and s["rat"]=="NR5G-NSA",s'
done
unset channel pin card fallback
for kind in silent conflict invalid pin locked absent error missing mixed hexconflict garbage untagged changed; do
	case "$kind" in
		silent) export channel=ERROR; code=102 ;;
		conflict) export channel="$(printf '+QUIMSLOT: 1\n+QUIMSLOT: 2')"; code=102 ;;
		invalid) export channel='+QUIMSLOT: 0'; code=102 ;;
		pin) export pin='+CME ERROR: 100'; code=102 ;;
		locked) export pin='+CME ERROR: SIM PIN required'; code=2 ;;
		absent) export pin='+CME ERROR: 10'; code=0 ;;
		error) export pin='ERROR'; code=103 ;;
		missing) export card=ERROR; code=104 ;;
		mixed) export card="$(printf '+QCCID: 0000000000000000001\n+QCCID: 0000000000000000002')" fallback=0000000000000000003; code=104 ;;
		hexconflict) export card="$(printf '+QCCID: 000000000000C0000002\n+QCCID: 000000000000B0000002')" fallback=0000000000000000003; code=104 ;;
		garbage) export card='+QCCID: 000000000000Z0000002'; code=104 ;;
		untagged) export card='000000000000C0000002'; code=104 ;;
		changed) export changed=1; code=102 ;;
	esac
	sh "$work/simstat" --live | python3 -c '
import json, sys
s = json.load(sys.stdin)
assert s["code"] == sys.argv[1] and not any(s[k] for k in ("iccid","imei","imsi")), s
if s["code"] == "104":
    assert s["pin_code"]=="12" and s["run"]==1 and s["rat"]=="NR5G-NSA" and s["rsrp"]=="-98",s
else:
    assert not any(s[k] for k in ("rsrp","rat","operator","run")), s
if sys.argv[2] in ("silent","conflict","invalid","changed"): assert not s["slotval"] and not s["qslot"]
' "$code" "$kind"
	cached | python3 -c 'import sys,json; assert json.load(sys.stdin)["code"] == sys.argv[1]' "$code"
	unset channel pin card changed fallback
done
! grep -E 'AT[+](QUIMSLOT|GTDUALSIM|CFUN)=' "$work/read-at" || exit 1

# A cold toolbar request returns immediately. The next poll sees the background result.
rm -f "$work/cache"
touch "$work/allow-refresh"
[ "$(cached)" = null ]
for i in 1 2 3 4 5; do
	[ ! -s "$work/cache" ] || break
	sleep 1
done
cached | python3 -c 'import json, sys; assert json.load(sys.stdin)["rat"] == "NR5G-NSA"'
echo 'SIM status cache and serving cells OK'

python3 .github/tests/zx7981pm-simswitch.py
sh .github/tests/zx7981pm-theme.sh
sh .github/tests/zx7981pm-fan.sh
