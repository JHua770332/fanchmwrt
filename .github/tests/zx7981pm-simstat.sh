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
cat > "$work/sim.sh" <<'EOF'
SIM_CACHE=$work/cache
refresh_test_cache() {
	[ -f "$work/allow-refresh" ] && sh "$work/simstat" "$@"
}
sim_norm_slot() { echo 0; }
sim_ucfg() { echo 0; }
sim_slot_name() { echo test; }
sim_gpio_value() { echo "${gpio:-0}"; }
sim_lock_alive() { [ -e "$work/switching" ]; }
sim_io_acquire() { return 0; }
sim_ucfg_default() { echo "$2"; }
sim_modem_qslot_for() { echo 0; }
sim_modem_get_simslot() { echo "${interface:-0}"; }
sim_iface_up() { return 0; }
sim_modem_is_fibocom() { [ "$vendor" = fibocom ]; }
sim_at() {
	touch "$work/read-at"
	case "$1" in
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
for entry in "$now|1" "$((now - 180))|0" "$((now + 180))|0"; do
	echo "$entry|{}" > "$work/cache"
	[ "$(cached)" = null ]
done
for ts in "$now" "$((now - 30))"; do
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

# Mismatched GPIO/internal slots must not publish the other card's data.
for kind in gpio interface pin error; do
	rm -f "$work/cache"
	case "$kind" in
		gpio) export gpio=1; code=101 ;;
		interface) export interface=1; code=101 ;;
		pin) export pin='+CME ERROR: 100'; code=102 ;;
		error) export pin='ERROR'; code=103 ;;
	esac
	sh "$work/simstat" | python3 -c '
import json, sys
s = json.load(sys.stdin)
assert s["code"] == sys.argv[1] and not s["iccid"] and not s["operator"] and not s["run"], s
' "$code"
	cached | python3 -c 'import sys,json; assert json.load(sys.stdin)["code"] == sys.argv[1]' "$code"
	unset gpio interface pin
done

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
