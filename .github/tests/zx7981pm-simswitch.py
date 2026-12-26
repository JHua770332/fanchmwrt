"""Exercise the shipped shell scripts with isolated GPIO, modem, UCI and network I/O."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time

base = Path("target/linux/mediatek/filogic/base-files/usr")
qmodem = Path("feeds_patches/qmodem/qmodem/files/usr/share/qmodem")
shell = shutil.which(os.getenv("TEST_SHELL", "sh"))
assert shell

# Use real flock(2) on development hosts without the BusyBox/util-linux applet.
flock = """#!/usr/bin/env python3
import fcntl, sys
try:
    fcntl.flock(int(sys.argv[2]), fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit(1)
"""

stubs = r"""
logger() { echo "$*" >> "$w/log"; }
sleep() {
    if [ "$1" = 1 ] && [ -n "$worker" ]; then command sleep 0.1; return; fi
    echo $(( $(sim_uptime) + $1 * 3 )) > "$w/time"
}
sim_uptime() { cat "$w/time"; }
uci() {
    [ "$1" = -q ] && shift
    case "$1:$2" in
        show:network) echo "network.cell.modem_config='modem1'" ;;
        get:network.cell.proto) echo dhcp ;;
        get:network.cell.modem_config) echo modem1 ;;
        get:*.manufacturer) echo "$vendor" ;;
        get:*.sim_gpio_s0) echo "$test_g0" ;;
        get:*.sim_gpio_s1) echo "$test_g1" ;;
        get:*.simauto| get:*.simauto_s1) echo 1 ;;
        get:*.simauto_s0) echo 0 ;;
        get:*.simsel) cat "$w/saved" ;;
        get:*.pingaddr) echo 192.0.2.1 ;;
        set:*.simsel=*) echo "${2##*=}" > "$w/new" ;;
        commit:zx7981pm_sim)
            [ "$fault" != commit ] || return 1
            mv "$w/new" "$w/saved" ;;
        revert:*) rm -f "$w/new" ;;
        *) return 1 ;;
    esac
}
ubus() { return 0; }
which_card() {
    if [ "$(cat "$w/gpio")" = "$test_g0" ]; then echo 0; else echo 1; fi
}
tom_modem() {
    local cmd slot id
    while [ "$1" != -c ]; do [ $# -gt 0 ] || return 1; shift; done
    cmd=$2
    slot=$(which_card)
    echo "$cmd" >> "$w/at"
    case "$cmd" in
        'AT+GTDUALSIM?') echo "+GTDUALSIM: $(cat "$w/qslot"),\"SUB1\"" ;;
        'AT+QUIMSLOT?') echo "+QUIMSLOT: $(cat "$w/qslot")" ;;
        AT+GTDUALSIM=*|AT+QUIMSLOT=*)
            if [ "$fault:$slot" = refuse:1 ]; then echo ERROR; return; fi
            [ "$fault:$slot" = stuck:1 ] || echo "${cmd##*=}" > "$w/qslot"
            echo OK ;;
        'AT+CFUN=0'|'AT+CFUN=1')
            if [ "$fault:$slot" = radio:1 ]; then echo ERROR; else echo OK; fi ;;
        'AT+CPIN?')
            case "$fault:$slot" in
                empty:1|restore:1|restorenet:1|sourceempty:0) echo '+CME ERROR: 10' ;;
                locked:1|restore:0) echo '+CPIN: SIM PIN' ;;
                silent:1) echo '+CME ERROR: 100' ;;
                *) echo '+CPIN: READY' ;;
            esac ;;
        'AT+ICCID'|'AT+QCCID')
            case "$fault:$slot" in
                missing:1|oldmissing:0|sourceempty:0) echo ERROR; return ;;
                same:1) slot=0 ;;
                postdial:1) [ ! -f "$w/redial" ] || slot=0 ;;
            esac
            id="000000000000000000$slot"
            if [ "$cmd" = AT+ICCID ]; then echo "+ICCID: \"$id\""; else echo "+QCCID: ${id}F"; fi ;;
    esac
}
ifstatus() {
    [ "$1" = cell ] || return 1
    echo '{"up":true,"l3_device":"wwan0"}'
}
jsonfilter() {
    if [ "$1" = -i ]; then
        [ ! -e "$2" ] || sed -n 's/.*"ts":\([0-9]*\).*/\1/p' "$2"
        return
    fi
    read -r line
    case "$2" in
        @.up) echo true ;;
        @.l3_device) [ "$fault:$(which_card)" = nodev:1 ] || echo wwan0 ;;
    esac
}
ping() {
    echo "$*" >> "$w/probes"
    [ "$5:$6" = "-I:wwan0" ] || return 1
    if [ "$fault" = hold ] && [ ! -f "$w/go" ]; then
        touch "$w/ready"
        for i in 1 2 3 4 5 6 7 8 9 10; do
            [ ! -f "$w/go" ] || break
            command sleep 0.1
        done
    fi
    case "$fault:$(which_card)" in
        offline:1|both:*|sourceempty:0|oldmissing:0) return 1 ;;
        restorenet:0) [ ! -e "$w/redial" ] || return 1 ;;
        fallback:*) [ "$7" = 223.5.5.5 ] || return 1 ;;
    esac
    return 0
}
"""

def exercise(fault="", phase="done", rc=0, reason="", vendor="Fibocom",
             start=0, reverse=False, auto=False):
    with tempfile.TemporaryDirectory() as tmp:
        w = Path(tmp)
        target = 1 - start
        g = [int(reverse), int(not reverse)]
        env = dict(os.environ, w=tmp, vendor=vendor, fault=fault, test_g0=str(g[0]), test_g1=str(g[1]),
                   PATH=tmp + os.pathsep + os.environ["PATH"])
        def write(name, text, executable=False):
            path = w / name
            path.write_text(str(text) + "\n")
            if executable:
                path.chmod(0o755)
            return path
        def read(name):
            return (w / name).read_text().strip()
        def isolated(text):
            return (text.replace("#!/bin/sh", "#!" + shell)
                    .replace("/usr/lib/zx7981pm-sim.sh", '"$w/lib"')
                    .replace("/usr/bin/zx7981pm-", "$w/")
                    .replace("/etc/init.d/qmodem_network", "$w/dial")
                    .replace("/sys/class/gpio/5gsim/value", "$w/gpio")
                    .replace("/tmp/zx7981pm", "$w/zx7981pm"))
        if not shutil.which("flock"):
            write("flock", flock, True)
        for name in ["simswitch", "simauto", "simstat"]:
            write(name, isolated((base / ("bin/zx7981pm-" + name)).read_text()), True)
        write("lib", isolated((base / "lib/zx7981pm-sim.sh").read_text()) + stubs)
        write("saved", start)
        write("gpio", g[start] if fault != "badgpio" else "")
        write("time", 200)
        write("qslot", start if vendor == "Fibocom" else 1)
        cache = "zx7981pm-simstat.cache"
        write(cache, f'{int(time.time())}|{start}|{{"busy":0,"code":"12"}}')
        write("zx7981pm_cellinfo.json", "{}")
        # Run the actual board dispatch and slot-specific APN/PIN selection at redial.
        util = (qmodem / "modem_util.sh").read_text()
        slot = util[util.index("update_sim_slot()\n"):util.index("at_get_slot()\n")]
        dial = (qmodem / "modem_dial.sh").read_text()
        opts = dial[dial.index("    update_sim_slot\n"):dial.index("    # APN 兜底")]
        write("dial", "#!" + shell + '\n. "$w/lib"\n' + isolated(slot).replace(". /lib/functions.sh", ":") + r"""
board_name() { echo zhixin,zx7981pm; }
config_get() { export "$1=$3"; }
modem_config=modem1
""" + opts + r"""
echo "$* $sim_slot $apn $pincode $(cat "$w/saved")" >> "$w/redial"
""", True)
        def run(*args):
            return subprocess.run([str(w / args[0]), *map(str, args[1:])], env=env,
                                  timeout=20, capture_output=True, text=True)
        state = "zx7981pm-simswitch.json"
        if fault == "hold":
            proc = run("simswitch", "--start", target, start)
            assert proc.returncode == 0, proc
            try:
                assert run("simswitch", target, start).returncode == 2
                assert json.loads(run("simstat", "--cached").stdout)["busy"] == 1
                assert read("saved") == str(start)
            finally:
                write("go", 1)
            for _ in range(200):
                if not (w / "zx7981pm-sim.pid").exists():
                    break
                time.sleep(.025)
            assert json.loads(read(state))["id"] == proc.stdout.strip()
        elif auto:
            proc = run("simauto", "once")
            assert proc.returncode == 0, proc
            summary = json.loads(read("zx7981pm-simauto.json"))
            assert summary["switches_1h"] == 1 and summary["cur"] == str(target if rc in (0, 4) else start)
        else:
            assert run("simswitch", target, target).returncode == 2
            proc = run("simswitch", target, start)
            assert proc.returncode == rc, (fault, proc, read(state) if (w / state).exists() else "")
        task = json.loads(read(state))
        assert task["phase"] == phase and reason in task["reason"], (fault, task, proc.stderr)
        assert task["target"] == str(target) and task["from"] == str(start)
        expected = target if phase in ("done", "offline") else start
        assert read("saved") == str(expected) and not (w / "new").exists()
        if fault != "badgpio":
            assert read("gpio") == str(g[expected])
        if fault not in ("badgpio", "oldmissing"):
            assert not (w / cache).exists() and not (w / "zx7981pm_cellinfo.json").exists()
            assert all("-I wwan0" in line for line in read("probes").splitlines())
            assert "000000000000000000" not in read("log") + read(state) + read("zx7981pm-sim.log")
        if (w / "redial").exists():
            lines = read("redial").splitlines()
            assert 1 <= len(lines) <= 2
            for line in lines:
                assert line in [f"redial modem1 1 apn pincode {start}", f"redial modem1 2 apn2 pincode2 {start}"], line
            assert lines[-1].split()[2] == str(expected + 1), lines
        else:
            assert phase == "failed"
        assert not (w / "zx7981pm-sim.pid").exists()

for manufacturer in ("Fibocom", "Quectel"):
    for source in (0, 1):
        exercise(vendor=manufacturer, start=source, reverse=bool(source))
for case in ("fallback", "hold", "sourceempty"):
    exercise(case)
exercise("both", "offline", 4)
exercise("badgpio", "failed", 1, "GPIO")
exercise("oldmissing", "failed", 1, "原卡身份")
exercise("restore", "failed", 1, "恢复原卡失败")
exercise("restorenet", "restored_offline", 3, "未检测到")
exercise("empty", "restored", 3, "未检测到 SIM 卡")
for case, message in [("refuse", "拒绝"), ("stuck", "模组未切换"), ("same", "仍然读到原卡"),
                      ("missing", "无法读取"), ("silent", "超时"), ("locked", "锁定"),
                      ("radio", "射频"), ("offline", "未检测到网络"), ("nodev", "未检测到网络"),
                      ("postdial", "重拨后无法确认"), ("commit", "保存卡槽配置失败")]:
    exercise(case, "restored", 1, message)
exercise(auto=True)
exercise("both", "offline", 4, auto=True)
exercise("empty", "restored", 3, "未检测到", auto=True)
print("SIM switch, network probes, rollback, concurrency and automatic switching OK", shell)
