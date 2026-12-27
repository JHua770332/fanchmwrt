#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
#
# ZX7981PM 双卡槽 / SIM 卡设置 公共函数
# 由 /usr/bin/zx7981pm-simstat / zx7981pm-simswitch / zx7981pm-simauto / zx7981pm-simcfg 引用
#
# 双卡直连模组 SIM1/SIM2。卡槽只由 AT 通道确定，simsel 仅记录上次确认值。
# 统一槽号 0/1，广和通 GTDUALSIM 为 0/1，移远 QUIMSLOT 为 1/2。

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
	fi
	[ -n "$SIM_AT_PORT" ] && [ -e "$SIM_AT_PORT" ] || return 1
	printf '%s' "$SIM_AT_PORT"
}

# 单次 AT (含 stderr, 便于识别 tom_modem 偶发失败)
#   QModem 的 ubus-at-daemon 常驻并已打开 AT 口 (at-daemon list 的 is_open=1) 时,
#   优先走 `tom_modem -u` (经 ubus 转发, 实测 ~0.03s 且不抢串口/不触发 semaphore 失败);
#   守护进程存在时不抢占串口，避免重复下发切卡命令。
sim_at_raw() {
	local tmo=${2:-4} port
	port=$(sim_at_port) || return 1
	if ubus list at-daemon 2>/dev/null | grep -qx at-daemon; then
		tom_modem -d "$port" -u -o a -c "$1" -t "$tmo" 2>&1 | tr -d '\r'
		return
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
				[ "$i" -ge "${SIM_AT_TRIES:-4}" ] || sleep 1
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
	if [ -n "$SIM_VENDOR" ]; then echo "$SIM_VENDOR"; return; fi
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
		*) echo unknown ;;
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
	local cmd
	case "$(sim_modem_vendor)" in
		fibocom) cmd=GTDUALSIM ;;
		quectel) cmd=QUIMSLOT ;;
		*) return 1 ;;
	esac
	# 拒绝多行相互冲突的结果、异常编号和错误响应。不能把空值当成 SIM1。
	sim_at "AT+$cmd?" 4 2>/dev/null | awk -v cmd="$cmd" '
		{
			line = toupper($0)
			gsub(/[[:space:]"]/, "", line)
			if (line == "ERROR" || line ~ /^[+]CMEERROR:/) bad = 1
			if (index(line, "+" cmd ":") != 1) next
			sub(/^[^:]+:/, "", line)
			split(line, f, ",")
			if (cmd == "GTDUALSIM") {
				if (f[1] !~ /^[01]$/ || (f[2] ~ /^SUB/ && f[2] != "SUB" (f[1]+1))) bad = 1
			} else if (line !~ /^[12]$/) bad = 1
			if (seen && slot != f[1]) bad = 1
			seen = 1; slot = f[1]
		}
		END { if (seen && !bad) print slot; else exit 1 }'
}

# 查询和切卡共用同一组解析规则，兼容回显、空格、带引号的号码与末尾填充 F。
sim_read_iccid() {
	local value
	value=$(sim_at "$1" 4 2>/dev/null | awk '
		{
			# RM500U-CN 的卡号中间可能含十六进制字母。只在带卡号前缀的回复中
			# 接受字母，保留内部字符参与完整比对，避免把其他 AT 回显当作卡号。
			$0 = toupper($0)
			gsub(/[[:space:]]/, "")
			if ($0 == "ERROR" || $0 ~ /^[+]CMEERROR:/) bad = 1
			tagged = sub(/^[+](ICCID|QCCID|CCID):/, "")
			if ($0 ~ /^"[^"]+"$/) $0 = substr($0, 2, length($0)-2)
			sub(/F$/, "")
			if (length($0) >= 18 && length($0) <= 22 &&
			    ($0 ~ /^[0-9]+$/ || (tagged && $0 ~ /^[0-9][0-9][0-9A-F]+$/))) {
				if (seen && ("x" id) != ("x" $0)) conflict = 1
				seen = 1; id = $0
			}
		}
		END { if (conflict || (seen && bad)) exit 1; if (seen) print id }') || return 1
	if [ -n "$value" ]; then printf '%s\n' "$value"; return 0; fi
	[ "$1" != 'AT+CCID' ] && sim_read_iccid 'AT+CCID'
}

sim_pin_code() {
	sim_at 'AT+CPIN?' 4 2>/dev/null | awk '
		{
			line = toupper($0)
			gsub(/[[:space:]"]/, "", line)
			if (line == "+CPIN:READY") code = 12
			else if (line ~ /^[+]CPIN:(SIMPIN|SIMPUK|PH-)/ || line ~ /^[+]CMEERROR:(11|12|SIMPINREQUIRED|SIMPUKREQUIRED)$/) code = 2
			else if (line ~ /SIMLOCK/) code = 3
			else if (line ~ /^[+]CMEERROR:(10|SIMNOTINSERTED)$/ || line == "+CPIN:NOTINSERTED") code = 0
			else if (line ~ /^[+]CMEERROR:(13|15|SIMFAILURE|SIMWRONG)$/) code = 100
			else if (line == "+CPIN:NOTREADY" || line ~ /^[+]CMEERROR:(14|SIMBUSY)$/) code = 10
			else if (line == "ERROR") code = 103
			else if (line ~ /^[+](CMEERROR|CPIN):/) code = 102
			else next
			if (seen && code != last) conflict = 1
			last = code; seen = 1
		}
		END { if (seen && !conflict) print last; else print 102 }'
}

sim_modem_set_simslot() {
	local n=$1
	case "$(sim_modem_vendor):$n" in
		fibocom:[01]) sim_at "AT+GTDUALSIM=$n" 4 2>/dev/null ;;
		quectel:[12]) sim_at "AT+QUIMSLOT=$n" 4 2>/dev/null ;;
		*) return 1 ;;
	esac
}

# 双向转换均拒绝未知厂商和非法值，不能把空读数当作卡槽 1。
sim_modem_qslot_for() {
	case "$(sim_modem_vendor):$1" in
		fibocom:[01]) echo "$1" ;;
		quectel:[01]) echo $(( $1 + 1 )) ;;
		*) return 1 ;;
	esac
}

sim_slot_from_qslot() {
	case "$(sim_modem_vendor):$1" in
		fibocom:[01]) echo "$1" ;;
		quectel:[12]) echo $(( $1 - 1 )) ;;
		*) return 1 ;;
	esac
}

sim_active_slot() {
	sim_slot_from_qslot "$(sim_modem_get_simslot)"
}

# 与上面的 @modem-device[0] 使用同一个 QModem 段。拨号脚本以 alias 或段名建接口。
sim_modem_section() {
	uci -q show qmodem 2>/dev/null | sed -n 's/^qmodem\.\([A-Za-z0-9_]*\)=modem-device$/\1/p' | head -1
}

sim_cell_iface() {
	local modem="$1" alias
	[ -n "$modem" ] || modem=$(sim_modem_section)
	[ -n "$modem" ] || return 1
	alias=$(uci -q get "qmodem.$modem.alias")
	if [ -n "$alias" ]; then printf '%s' "$alias"; else printf '%s' "$modem"; fi
}

sim_iface_up() {
	local ifc
	ifc=$(sim_cell_iface) || return 1
	[ "$(ifstatus "$ifc" 2>/dev/null | jsonfilter -e '@.up')" = true ]
}

# 强制从蜂窝设备探测，避免 LAN/WAN 的默认路由给出假阳性。
sim_online() {
	local status dev addr modem v6
	[ -n "$1" ] || return 1
	status=$(ifstatus "$1" 2>/dev/null)
	if [ "$(printf '%s' "$status" | jsonfilter -e '@.up')" = true ]; then
		dev=$(printf '%s' "$status" | jsonfilter -e '@.l3_device')
		if [ -n "$dev" ]; then
			addr=$(sim_ucfg_default pingaddr 119.29.29.29)
			ping -c 1 -W 3 -I "$dev" "$addr" >/dev/null 2>&1 && return 0
			ping -c 1 -W 3 -I "$dev" 223.5.5.5 >/dev/null 2>&1 && return 0
		fi
	fi
	# A working IPv6-only bearer is not a failed SIM. Do not use another
	# modem's route or the wired WAN as evidence of a successful switch.
	modem=$(sim_modem_section)
	[ -n "$modem" ] || return 1
	case "$(uci -q get "qmodem.$modem.pdp_type")" in smart|ipv4v6|ipv6) ;; *) return 1 ;; esac
	v6=${1}v6
	[ "$(uci -q get "network.$v6.modem_config")" = "$modem" ] || return 1
	status=$(ifstatus "$v6" 2>/dev/null) || return 1
	[ "$(printf '%s' "$status" | jsonfilter -e '@.up')" = true ] || return 1
	dev=$(printf '%s' "$status" | jsonfilter -e '@.l3_device')
	[ -n "$dev" ] || return 1
	ping6 -c 1 -W 3 -I "$dev" 2400:3200::1 >/dev/null 2>&1 ||
		ping6 -c 1 -W 3 -I "$dev" 2402:4e00:: >/dev/null 2>&1
}
