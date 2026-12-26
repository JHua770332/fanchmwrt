#!/bin/sh
# Exercise the real fan controller against temporary GPIO and thermal files.
set -eu
src=target/linux/mediatek/filogic/base-files/usr/sbin/zx7981pm-fanctl
test -x "$src"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export work
mkdir -p "$work/proc/212"
sed -e 's|^FAN_GPIO=.*|FAN_GPIO="$work/gpio"|' \
    -e 's|^TEMP_FILE=.*|TEMP_FILE="$work/temperature"|' \
    -e 's|/tmp/zx7981pm-fan|$work/fan|g' -e 's|/proc/|$work/proc/|g' "$src" > "$work/controller"
cat > "$work/uci" <<'EOF'
#!/bin/sh
case "$3" in
	*.enabled) echo "$mock_enabled" ;;
	*.mode) echo "$mock_mode" ;;
	*.on_temp) echo 55 ;;
	*.off_temp) echo 45000 ;;
	*.interval) echo 5 ;;
	*) exit 1 ;;
esac
EOF
for name in logger pidof; do printf '#!/bin/sh\nexit 0\n' > "$work/$name"; done
chmod +x "$work/uci" "$work/logger" "$work/pidof"
export PATH="$work:$PATH" mock_enabled=1 mock_mode=auto
run() { "${TEST_SHELL:-sh}" "$work/controller" "$1"; }
check() {
	printf '%s\n' "$1" > "$work/temperature"
	run apply
	test "$(cat "$work/gpio")" = "$2"
	run status | python3 -c '
import json,sys
s=json.load(sys.stdin)
assert s["state_reason"]==sys.argv[1] and s["state_fan"]==s["fan"]==1-int(sys.argv[2]),s
assert s["on_temp"]==55000 and s["off_temp"]==45000 and s["interval"]==5
if sys.argv[1]=="sensor_error": assert s["temp"] is None
' "$3" "$2"
}
echo 1 > "$work/gpio"
check 54999 1 auto_keep_off
check 55000 0 auto_on
check 45001 0 auto_keep_on
check 45000 1 auto_off
check invalid 0 sensor_error
check 0 0 sensor_error
check 40000 1 auto_off
rm "$work/temperature"
run apply
test "$(cat "$work/gpio")" = 0
mock_mode=off
check 63000 1 manual_off
mock_mode=on
check 21000 0 manual_on
mock_enabled=0
mock_mode=off
check 41000 0 disabled
echo 1 > "$work/gpio"
check 65000 1 disabled
mock_enabled=1
echo 212 > "$work/fan.pid"
printf 'another\000daemon\000' > "$work/proc/212/cmdline"
run status | python3 -c 'import json,sys; assert json.load(sys.stdin)["daemon_running"]==0'
printf '/bin/sh\000/usr/sbin/zx7981pm-fanctl\000daemon\000' > "$work/proc/212/cmdline"
run status | python3 -c 'import json,sys; assert json.load(sys.stdin)["daemon_running"]==1'
# Unexpected GPIO read-back must be reported even if the write returned success.
sed 's/echo 0 > "$FAN_GPIO"/:/' "$work/controller" > "$work/stuck"
mock_mode=on
if "${TEST_SHELL:-sh}" "$work/stuck" apply; then exit 1; fi
test "$(cat "$work/gpio")" = 1
run status | python3 -c 'import json,sys; assert json.load(sys.stdin)["state_reason"]=="gpio_error"'
rm "$work/gpio"
if run apply; then exit 1; fi
run status | python3 -c '
import json,sys
s=json.load(sys.stdin)
assert s["fan"] is None and s["state_reason"]=="gpio_error",s
'
echo 'Fan thresholds, hysteresis, manual modes, pause, sensor loss, daemon and GPIO checks OK'
