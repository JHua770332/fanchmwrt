#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
#
# ZX7981PM 双卡槽 / SIM 卡设置 公共函数
# 由 /usr/bin/zx7981pm-simstat / zx7981pm-simswitch / zx7981pm-simauto / zx7981pm-simcfg 引用
#
# 硬件说明:
#   5gsim (GPIO15, ACTIVE_LOW, sysfs 为逻辑值) 用于切换两个 nano-SIM 卡槽。
#   真机实测 (FM150-AE): 卡槽1 (simsel=0) 对应 5gsim=0, 卡槽2 (simsel=1) 对应 5gsim=1;
#   仅 5gsim=0 时插在卡槽1 的 SIM 能读到 (AT+CPIN? READY), 5gsim=1 为空槽。
#   模组内部 SIM 接口:
#     Quectel RM500U-CN: AT+QUIMSLOT=1 (固定 SIM1)
#     Fibocom FM150-AE:  AT+GTDUALSIM=0 为 SUB1 (卡槽1, 插卡), =1 为 SUB2 (空槽)
#   若实际硬件映射不同, 可在 /etc/config/zx7981pm_sim 中调整:
#     sim_gpio_s0 / sim_gpio_s1   GPIO 输出值
#     sim_qslot_s0 / sim_qslot_s1 模组内部 SIM 接口值 (Quectel=QUIMSLOT, Fibocom=GTDUALSIM)

SIM_CFG_NAME="zx7981pm_sim"
SIM_CFG_SECTION="main"
SIM_LOCK_PID="/tmp/zx7981pm-sim.pid"
SIM_IO_LOCK="/tmp/zx7981pm-sim.io"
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

# BusyBox flock 随文件描述符关闭自动解锁。PID 只供页面和轮询判断切卡进度。
sim_lock_alive() {
	local p
	p=$(cat "$SIM_LOCK_PID" 2>/dev/null)
	case "$p" in ''|*[!0-9]*) return 1 ;; esac
	kill -0 "$p" 2>/dev/null
}

sim_lock_acquire() {
	exec 9>/tmp/zx7981pm-sim.switch
	flock -n 9 || return 1
	echo $$ > "$SIM_LOCK_PID" || return 1
	trap 'rm -f "$SIM_LOCK_PID"' EXIT
	trap 'exit 1' INT TERM
}

# 切卡、采集和下发配置共用串口锁。普通轮询不等待，切卡优先于下一次采集。
sim_io_acquire() {
	local left=$1
	[ -n "$SIM_IO_LOCK" ] || return 1
	exec 8>"$SIM_IO_LOCK"
	while ! flock -n 8; do
		[ "$left" -gt 0 ] || return 1
		left=$((left - 1))
		sleep 1
	done
}

sim_uptime() {
	cut -d. -f1 /proc/uptime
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
	while [ $i -lt "${SIM_AT_TRIES:-4}" ]; do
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
	while [ $i -lt 3 ]; do
		sleep 1
		r=$(sim_at 'AT+CFUN=1' 8)
		case "$r" in *OK*) return 0 ;; esac
		i=$((i + 1))
	done
	return 1
}

# ---------------- 模组厂商 (Quectel / Fibocom) ----------------
# 从 QModem 的 uci 配置读 manufacturer; 读不到时用 AT+CGMI 兜底。
# 兼容: Quectel RM500U (2c7c) / Fibocom FM150-AE (2cb7) 等
sim_modem_vendor() {
	local v
	v=$(uci -q get 'qmodem.@modem-device[0].manufacturer' 2>/dev/null | tr 'A-Z' 'a-z')
	if [ -z "$v" ]; then
		v=$(uci -q get 'qmodem.@modem-device[0].name' 2>/dev/null | tr 'A-Z' 'a-z')
		case "$v" in
			fm150*|fm160*|fm350*|fm650*|fm190*|nl6*) v=fibocom ;;
			rm500*|rm520*|rm510*|ec2*|eg2*) v=quectel ;;
		esac
	fi
	[ -n "$v" ] || v=$(sim_at_raw 'AT+CGMI' 3 2>/dev/null | tr 'A-Z' 'a-z')
	case "$v" in
		*fibocom*) echo fibocom ;;
		*quectel*) echo quectel ;;
		*) echo "${v:-quectel}" ;;
	esac
}

sim_modem_model() {
	uci -q get 'qmodem.@modem-device[0].name' 2>/dev/null
}

# 模组是否 Fibocom (FM150 系列)
sim_modem_is_fibocom() {
	[ "$(sim_modem_vendor)" = "fibocom" ]
}

# 模组温度 (℃ 整数; 读不到输出空)
#   Quectel: AT+QTEMP -> "+QTEMP: 40,39,42,40,0,0"
#   Fibocom: AT+MTSM=1,6 / AT+GTLADC / AT+MTSM=1
sim_modem_temp() {
	local out tmp v
	case "$(sim_modem_vendor)" in
		fibocom)
			# FM150-AE 实测返回 "+MTSM: 36.3" (带小数), 需取整数部分;
			# 不能 tr -cd 0-9 (会拼成 363 被判越界), 用 sed 取首个数字段再截断
			out=$(sim_at 'AT+MTSM=1,6' 4 2>/dev/null)
			tmp=$(printf '%s\n' "$out" | sed -n 's/^+MTSM:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -1)
			if [ -z "$tmp" ]; then
				out=$(sim_at 'AT+GTLADC' 4 2>/dev/null)
				tmp=$(printf '%s\n' "$out" | grep -i 'cpu' | awk '{print $2}' | sed -n 's/^\([0-9][0-9]*\).*/\1/p' | head -1 | cut -c1-2)
			fi
			if [ -z "$tmp" ]; then
				out=$(sim_at 'AT+MTSM=1' 4 2>/dev/null)
				tmp=$(printf '%s\n' "$out" | sed -n 's/^+MTSM:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -1 | cut -c1-2)
			fi
			if [ -z "$tmp" ]; then
				out=$(sim_at 'AT+GTSENRDTEMP=1' 4 2>/dev/null)
				tmp=$(printf '%s\n' "$out" | sed -n 's/^+GTSENRDTEMP:[[:space:]]*[^,]*,[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -1 | cut -c1-2)
			fi
			;;
		*)
			out=$(sim_at 'AT+QTEMP' 3 2>/dev/null)
			tmp=$(printf '%s\n' "$out" | sed -n 's/^+QTEMP:[[:space:]]*//p' | head -1 | tr -cd '0-9,')
			[ -n "$tmp" ] || return 1
			for v in $(printf '%s' "$tmp" | tr ',' ' '); do
				case "$v" in ''|*[!0-9]*) continue ;; esac
				if [ "$v" -gt 10 ] && [ "$v" -lt 110 ]; then printf '%s' "$v"; return 0; fi
			done
			return 1
			;;
	esac
	case "$tmp" in ''|*[!0-9]*) return 1 ;; esac
	[ "$tmp" -gt 5 ] && [ "$tmp" -lt 120 ] && { printf '%s' "$tmp"; return 0; }
	return 1
}

# 模组内部 SIM 接口读/写
#   Quectel: AT+QUIMSLOT? / AT+QUIMSLOT=<n>   (返回 +QUIMSLOT: <n>)
#   Fibocom: AT+GTDUALSIM? / AT+GTDUALSIM=<n> (返回 +GTDUALSIM: <n>,"SUBx","N")
sim_modem_get_simslot() {
	local out
	case "$(sim_modem_vendor)" in
		fibocom)
			out=$(sim_at 'AT+GTDUALSIM?' 4 2>/dev/null)
			printf '%s\n' "$out" | sed -n 's/^+GTDUALSIM:[[:space:]]*\([0-9]*\).*/\1/p' | head -1
			;;
		*)
			out=$(sim_at 'AT+QUIMSLOT?' 4 2>/dev/null)
			printf '%s\n' "$out" | sed -n 's/^+QUIMSLOT:[[:space:]]*\([0-9]*\).*/\1/p' | head -1
			;;
	esac
}

sim_modem_set_simslot() {
	local n=$1
	case "$(sim_modem_vendor)" in
		fibocom) sim_at "AT+GTDUALSIM=$n" 4 2>/dev/null ;;
		*) sim_at "AT+QUIMSLOT=$n" 4 2>/dev/null ;;
	esac
}

# 把"用户卡槽号 (0=卡槽1, 1=卡槽2)"换算成模组内部 SIM 接口值:
#   Fibocom FM150-AE: 卡槽1 -> GTDUALSIM=0 (SUB1, 插卡), 卡槽2 -> GTDUALSIM=1 (SUB2)
#   Quectel RM500U-CN: 沿用 uci sim_qslot_sN (默认 1, 固定内部 SIM1)
# 真机实测: FM150 在 GTDUALSIM=1 时 AT+CPIN? 返回 ERROR (SUB2 空槽),
# 只有 GTDUALSIM=0 能读到卡, 因此不能再沿用 uci 里 Quectel 的默认值 1。
sim_modem_qslot_for() {
	local target=$1
	case "$(sim_modem_vendor)" in
		fibocom)
			case "$target" in 1) echo 1 ;; *) echo 0 ;; esac
			;;
		*)
			if [ "$target" = "1" ]; then
				sim_ucfg_default sim_qslot_s1 1
			else
				sim_ucfg_default sim_qslot_s0 1
			fi
			;;
	esac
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

# 强制从蜂窝设备探测，避免 LAN/WAN 的默认路由给出假阳性。
sim_online() {
	local status dev addr
	status=$(ifstatus "$1" 2>/dev/null) || return 1
	[ "$(printf '%s' "$status" | jsonfilter -e '@.up')" = true ] || return 1
	dev=$(printf '%s' "$status" | jsonfilter -e '@.l3_device')
	[ -n "$dev" ] || return 1
	addr=$(sim_ucfg_default pingaddr 119.29.29.29)
	ping -c 1 -W 3 -I "$dev" "$addr" >/dev/null 2>&1 ||
		ping -c 1 -W 3 -I "$dev" 223.5.5.5 >/dev/null 2>&1
}

# GPIO 当前逻辑值 (0/1)
sim_gpio_value() {
	cat /sys/class/gpio/5gsim/value 2>/dev/null
}
