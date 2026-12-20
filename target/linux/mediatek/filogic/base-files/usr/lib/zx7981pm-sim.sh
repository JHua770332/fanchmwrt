#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
#
# ZX7981PM 双卡槽 / SIM 卡设置 公共函数
# 由 /usr/bin/zx7981pm-simstat / zx7981pm-simswitch / zx7981pm-simauto / zx7981pm-simcfg 引用
#
# 硬件说明:
#   5gsim (GPIO15, ACTIVE_LOW, sysfs 为逻辑值) 用于切换两个 nano-SIM 卡槽。
#   默认映射: 卡槽1 (simsel=0) -> 5gsim=1, 卡槽2 (simsel=1) -> 5gsim=0
#   模组 (RM500U-CN) 固定使用内部 SIM1 接口 (AT+QUIMSLOT=1) 读卡。
#   若实际硬件映射不同, 可在 /etc/config/zx7981pm_sim 中调整:
#     sim_gpio_s0 / sim_gpio_s1   GPIO 输出值
#     sim_qslot_s0 / sim_qslot_s1 模组 AT+QUIMSLOT 值

SIM_CFG_NAME="zx7981pm_sim"
SIM_CFG_SECTION="main"
SIM_LOCK_DIR="/tmp/zx7981pm-sim.lock"
SIM_CACHE="/tmp/zx7981pm-simstat.cache"
SIM_AT_PORT=""

sim_ucfg() {
	uci -q get "${SIM_CFG_NAME}.${SIM_CFG_SECTION}.$1" 2>/dev/null
}

sim_ucfg_default() {
	local v
	v=$(sim_ucfg "$1")
	[ -n "$v" ] || v="$2"
	printf '%s' "$v"
}

# simsel 归一到 0/1
sim_norm_slot() {
	case "$1" in
		1) echo 1 ;;
		*) echo 0 ;;
	esac
}

sim_slot_name() {
	case "$1" in
		0) echo "卡槽1" ;;
		1) echo "卡槽2" ;;
		*) echo "卡槽$1" ;;
	esac
}

# ---------------- 切卡互斥锁 (目录 + pid 文件, 持锁进程不存在视为残留锁) ----------------
sim_lock_alive() {
	local p
	[ -d "$SIM_LOCK_DIR" ] || return 1
	p=$(cat "$SIM_LOCK_DIR/pid" 2>/dev/null)
	case "$p" in ''|*[!0-9]*) return 1 ;; esac
	[ -d "/proc/$p" ] && return 0
	return 1
}

sim_lock_acquire() {
	local w=${1:-0} i=0
	while ! mkdir "$SIM_LOCK_DIR" 2>/dev/null; do
		if sim_lock_alive; then
			[ "$w" -le 0 ] && return 1
			[ "$i" -ge "$w" ] && return 1
			i=$((i + 1))
			sleep 1
		else
			rm -rf "$SIM_LOCK_DIR" 2>/dev/null
			sleep 1
		fi
	done
	echo $$ > "$SIM_LOCK_DIR/pid" 2>/dev/null
	trap 'sim_lock_release' EXIT INT TERM
	return 0
}

sim_lock_release() {
	[ -d "$SIM_LOCK_DIR" ] || return 0
	[ "$(cat "$SIM_LOCK_DIR/pid" 2>/dev/null)" = "$$" ] && rm -rf "$SIM_LOCK_DIR" 2>/dev/null
	return 0
}

# ---------------- AT 口 ----------------
sim_at_port() {
	if [ -z "$SIM_AT_PORT" ]; then
		SIM_AT_PORT=$(uci -q get 'qmodem.@modem-device[0].at_port' 2>/dev/null)
		[ -n "$SIM_AT_PORT" ] || SIM_AT_PORT=/dev/ttyUSB3
		[ -e "$SIM_AT_PORT" ] || SIM_AT_PORT=/dev/ttyUSB3
	fi
	printf '%s' "$SIM_AT_PORT"
}

# 单次 AT (含 stderr, 便于识别 tom_modem 偶发失败)
#   QModem 的 ubus-at-daemon 常驻并已打开 AT 口 (at-daemon list 的 is_open=1) 时,
#   优先走 `tom_modem -u` (经 ubus 转发, 实测 ~0.03s 且不抢串口/不触发 semaphore 失败);
#   at-daemon 不可用或调用失败时回退为直接访问串口。
sim_at_raw() {
	local tmo=${2:-4} port out
	port=$(sim_at_port)
	if ubus list at-daemon >/dev/null 2>&1; then
		out=$(tom_modem -d "$port" -u -o a -c "$1" -t "$tmo" 2>&1 | tr -d '\r')
		case "$out" in
			*"Failed to run operation"*|"") ;;
			*) printf '%s\n' "$out"; return 0 ;;
		esac
	fi
	tom_modem -d "$port" -o a -c "$1" -t "$tmo" 2>&1 | tr -d '\r'
}

# 带重试的 AT: QModem 拨号监控/其它脚本会短时占用 AT 口, tom_modem 偶发
# "[ERR]Failed to run operation 1", 这里自动重试几次。
sim_at() {
	local cmd=$1 tmo=${2:-4} i=0 out
	while [ $i -lt 4 ]; do
		out=$(sim_at_raw "$cmd" "$tmo")
		case "$out" in
			*"Failed to run operation"*)
				i=$((i + 1))
				sleep 1
				continue
				;;
		esac
		printf '%s\n' "$out"
		return 0
	done
	printf '%s\n' "$out"
	return 1
}

# AT+CFUN=1 重试
sim_cfun_on() {
	local i=0 r
	while [ $i -lt 6 ]; do
		sleep 1
		r=$(sim_at 'AT+CFUN=1' 8)
		case "$r" in *OK*) return 0 ;; esac
		i=$((i + 1))
	done
	return 1
}

# 蜂窝拨号接口名 (QModem 生成, 带 modem_config 且 proto=dhcp 的接口)
sim_cell_iface() {
	local i found=""
	for i in $(uci -q show network 2>/dev/null | sed -n 's/^network\.\([^.=]*\)\.modem_config=.*/\1/p' | sort -u); do
		if [ "$(uci -q get "network.$i.proto")" = "dhcp" ]; then
			found=$i
			break
		fi
	done
	[ -n "$found" ] || found=2_1
	printf '%s' "$found"
}

sim_iface_up() {
	local ifc
	ifc=$(sim_cell_iface)
	ifstatus "$ifc" 2>/dev/null | grep -q '"up": true'
}

# GPIO 当前逻辑值 (0/1)
sim_gpio_value() {
	cat /sys/class/gpio/5gsim/value 2>/dev/null | tr -cd '01'
}
