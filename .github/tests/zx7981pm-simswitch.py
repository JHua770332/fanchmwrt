"""Exercise the shipped shell scripts with isolated AT modem, UCI and network I/O."""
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

for path in ("usr/bin/zx7981pm-simswitch", "usr/bin/zx7981pm-simstat", "usr/bin/zx7981pm-simcfg",
             "usr/bin/zx7981pm-simauto", "etc/init.d/zx7981pm-modem", "etc/init.d/zx7981pm-simauto",
             "etc/board.d/03_gpio_switches", "usr/lib/zx7981pm-sim.sh"):
    assert "5gsim" not in (base.parent / path).read_text(), path
assert "/sys/class/gpio/5gsim" not in (base.parent / "etc/uci-defaults/99_zx7981pm_sim").read_text()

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
        show:qmodem) printf 'qmodem.main=main\nqmodem.modem1=modem-device\nqmodem.extra=modem-device\n' ;;
        get:qmodem.modem1.alias) echo cell ;;
        show:network) echo "network.another.modem_config='extra'" ;;
        get:network.cell.proto) echo dhcp ;;
        get:network.cell.modem_config) echo modem1 ;;
        get:*.manufacturer) echo "$vendor" ;;
        get:*.at_port) echo "$w/port" ;;
        get:*.simauto| get:*.simauto_s1) echo 1 ;;
        get:*.simauto_s0) echo 0 ;;
        get:*.simsel) cat "$w/saved" ;;
        get:*.simcfg_roam_0) echo 0 ;;
        get:*.simcfg_roam_1) echo 1 ;;
        get:*.pingaddr) echo 192.0.2.1 ;;
        set:*.simsel=*) echo "${2##*=}" > "$w/new" ;;
        commit:zx7981pm_sim)
            [ "$fault" != commit ] || return 1
            mv "$w/new" "$w/saved" ;;
        revert:*) rm -f "$w/new" ;;
        *) return 1 ;;
    esac
}
ubus() { echo at-daemon; }
which_card() {
    local q
    q=$(cat "$w/qslot")
    if [ "$vendor" = Quectel ]; then echo $((q - 1)); else echo "$q"; fi
}
tom_modem() {
    local cmd slot id
    [ "$2" = "$w/port" ] && [ "$3" = -u ] || return 1
    while [ "$1" != -c ]; do [ $# -gt 0 ] || return 1; shift; done
    cmd=$2
    slot=$(which_card)
    echo "$cmd" >> "$w/at"
    case "$cmd" in
        'AT') echo OK ;;
        'AT+QNWPREFCFG="roam_pref"') echo '+QNWPREFCFG: "roam_pref",1' ;;
        'AT+QNWPREFCFG="roam_pref",0') echo OK ;;
        'AT+GTDUALSIM?')
            if [ "$fault" = delay ] && [ -f "$w/pending" ]; then
                n=$(cat "$w/pending")
                if [ "$n" = 3 ]; then
                    rm "$w/pending"; slot=1; echo 1 > "$w/qslot"
                else
                    echo $((n + 1)) > "$w/pending"
                fi
            fi
            case "$fault" in
                unknown) echo ERROR ;;
                conflict) echo '+GTDUALSIM: 0,"SUB2"' ;;
                multilines) printf '+GTDUALSIM: 0,"SUB1"\n+GTDUALSIM: 1,"SUB2"\n' ;;
                *) echo "+GTDUALSIM: $slot,\"SUB$((slot+1))\",\"No Service\"" ;;
            esac ;;
        'AT+QUIMSLOT?') echo "+QUIMSLOT: $(cat "$w/qslot")" ;;
        AT+GTDUALSIM=*|AT+QUIMSLOT=*)
            if [ "$fault" = delay ]; then echo 0 > "$w/pending"; echo OK; return; fi
            if [ "$fault" = refuse ]; then echo ERROR; return; fi
            [ "$fault" = stuck ] || echo "${cmd##*=}" > "$w/qslot"
            if [ "$fault" = lostreply ]; then echo "Failed to run operation"; else echo OK; fi ;;
        'AT+CFUN=0'|'AT+CFUN=1')
            if [ "$fault:$slot" = radio:1 ]; then echo ERROR; else touch "$w/radio"; echo OK; fi ;;
        'AT+CPIN?')
            if [ "$fault:$slot" = restore:0 ] && [ -e "$w/radio" ]; then echo '+CPIN: SIM PIN'; return; fi
            case "$fault:$slot" in
                empty:1|restore:1|restorenet:1|sourceempty:0) echo '+CME ERROR: 10' ;;
                radio:1) echo ERROR ;;
                refresh:1) if [ -e "$w/radio" ]; then echo '+CPIN: READY'; else echo '+CPIN: NOT READY'; fi ;;
                locked:1) echo '+CPIN: SIM PIN' ;;
                silent:1) echo '+CME ERROR: 100' ;;
                *) echo '+CPIN: READY' ;;
            esac ;;
        'AT+ICCID'|'AT+QCCID'|'AT+CCID')
            if [ "$fault" = ccid ] && [ "$cmd" != AT+CCID ]; then echo ERROR; return; fi
            case "$fault:$slot" in
                missing:1|oldmissing:0|sourceempty:0) echo ERROR; return ;;
                same:1) slot=0 ;;
                changed:0) [ ! -e "$w/probes" ] || slot=1 ;;
                postdial:1) [ ! -f "$w/redial" ] || slot=0 ;;
            esac
            id="000000000000000000$slot"
            if [ "$vendor" = Quectel ]; then
                # Synthetic cards differ only by an internal hex digit.
                if [ "$slot" = 1 ]; then id="000000000000C0000002"; else id="000000000000B0000002"; fi
            fi
            if [ "$cmd" = AT+CCID ]; then echo "$id"; elif [ "$cmd" = AT+ICCID ]; then echo "+ICCID: \"$id\""; else echo "+QCCID: ${id}F"; fi ;;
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
             start=0, stale=False, auto=False):
    with tempfile.TemporaryDirectory() as tmp:
        w = Path(tmp)
        target = 1 - start
        saved = target if stale else start
        env = dict(os.environ, w=tmp, vendor=vendor, fault=fault,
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
                    .replace("BOOT_GRACE=180", "BOOT_GRACE=0")
                    .replace("/tmp/zx7981pm", "$w/zx7981pm"))
        if not shutil.which("flock"):
            write("flock", flock, True)
        for name in ["simswitch", "simauto", "simstat", "simcfg"]:
            write(name, isolated((base / ("bin/zx7981pm-" + name)).read_text()), True)
        write("lib", isolated((base / "lib/zx7981pm-sim.sh").read_text()) + stubs)
        write("saved", saved)
        write("gpio", "untouched")
        if fault != "noport":
            write("port", "")
        write("time", 200)
        write("qslot", start if vendor == "Fibocom" else start+1)
        cache = "zx7981pm-simstat.cache"
        write(cache, f'{int(time.time())}|{saved}|{{"busy":0,"code":"12","slotval":"{start}"}}')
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
manufacturer=$vendor
at_port=$w/port
""" + opts + r"""
echo "$* $sim_slot $apn $pincode $(cat "$w/saved")" >> "$w/redial"
""", True)
        def run(*args):
            return subprocess.run([str(w / args[0]), *map(str, args[1:])], env=env,
                                  timeout=20, capture_output=True, text=True)
        state = "zx7981pm-simswitch.json"
        if fault == "settings":
            proc = run("simcfg", "apply")
            assert proc.returncode == 0 and read("saved") == "0", proc
            settings = json.loads(read("zx7981pm-simcfg.json"))
            assert settings["slot"] == "1" and settings["roam"] == "1" and not settings["fail"], settings
            assert 'AT+QNWPREFCFG="roam_pref",0' in read("at")
            assert "AT+QUIMSLOT=" not in read("at") and read("gpio") == "untouched"
            return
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
            if fault not in ("noport", "unknown", "conflict", "multilines"):
                assert run("simswitch", target, target).returncode == 2
                assert not any("=" in cmd for cmd in read("at").splitlines())
                assert run("simswitch", start, start).returncode == 1
                assert not any("=" in cmd for cmd in read("at").splitlines())
            proc = run("simswitch", target, start)
            assert proc.returncode == rc, (fault, proc, read(state) if (w / state).exists() else "")
        task = json.loads(read(state))
        assert task["phase"] == phase and reason in task["reason"], (fault, task, proc.stderr)
        assert read("gpio") == "untouched"
        if fault in ("noport", "unknown", "conflict", "multilines"):
            assert task["from"] == "" and read("saved") == str(saved)
            assert not (w / "at").exists() or "=" not in read("at")
            if fault != "noport":
                probe = run("dial", "redial", "modem1")
                assert probe.returncode == 0 and read("redial") == f"redial modem1 unknown   {saved}", probe
            return
        assert task["target"] == str(target) and task["from"] == str(start)
        commands = read("at").splitlines()
        prefix = "AT+GTDUALSIM=" if vendor == "Fibocom" else "AT+QUIMSLOT="
        offset = int(vendor == "Quectel")
        if fault == "changed":
            assert not any("=" in cmd for cmd in commands)
            return
        if fault != "oldmissing":
            assert commands.count(prefix + str(target + offset)) == 1, commands
        if fault in ("", "ccid", "lostreply"):
            assert "AT+CFUN=0" not in commands
        if fault == "refresh":
            assert commands.count("AT+CFUN=0") == 1 and commands.count("AT+CFUN=1") == 1
        if fault == "ccid":
            assert "AT+CCID" in commands
        expected = target if phase in ("done", "offline") else start
        assert read("saved") == str(expected) and not (w / "new").exists()
        assert read("qslot") == str(expected + offset)
        if fault != "oldmissing":
            assert not (w / cache).exists() and not (w / "zx7981pm_cellinfo.json").exists()
            assert all("-I wwan0" in line for line in read("probes").splitlines())
            assert "000000000000000000" not in read("log") + read(state) + read("zx7981pm-sim.log")
        if (w / "redial").exists():
            lines = read("redial").splitlines()
            assert 1 <= len(lines) <= 2
            for line in lines:
                assert line in [f"redial modem1 1 apn pincode {saved}", f"redial modem1 2 apn2 pincode2 {saved}"], line
            assert lines[-1].split()[2] == str(expected + 1), lines
        else:
            assert phase == "failed"
        assert not (w / "zx7981pm-sim.pid").exists()

for manufacturer in ("Fibocom", "Quectel"):
    for source in (0, 1):
        exercise(vendor=manufacturer, start=source, stale=bool(source))
for case in ("unknown", "conflict", "multilines"):
    exercise(case, "failed", 1, "无法确认模组")
exercise("settings", start=1, vendor="Quectel", stale=True)
exercise("same", "restored", 1, "仍然读到原卡", vendor="Quectel")
for case in ("fallback", "hold", "sourceempty", "ccid", "refresh", "lostreply", "delay"):
    exercise(case)
exercise("both", "offline", 4)
exercise("noport", "failed", 1, "AT 端口")
exercise("oldmissing", "failed", 1, "原卡身份")
exercise("changed", "failed", 1, "原卡状态已变化")
exercise("restore", "failed", 1, "恢复原卡失败")
exercise("restorenet", "restored_offline", 3, "未检测到")
exercise("empty", "restored", 3, "未检测到 SIM 卡")
for case, message in [("refuse", "拒绝"), ("stuck", "模组未切换"), ("same", "仍然读到原卡"),
                      ("missing", "无法读取"), ("silent", "超时"), ("locked", "锁定"),
                      ("radio", "射频"), ("offline", "未检测到网络"), ("nodev", "未检测到网络"),
                      ("postdial", "重拨后无法确认"), ("commit", "保存卡槽配置失败")]:
    exercise(case, "restored", 1, message)
exercise(auto=True)
exercise(auto=True, stale=True)
exercise("same", "restored", 1, "仍然读到原卡", stale=True)
exercise("both", "offline", 4, auto=True)
exercise("empty", "restored", 3, "未检测到", auto=True)
print("SIM switch, network probes, rollback, concurrency and automatic switching OK", shell)
