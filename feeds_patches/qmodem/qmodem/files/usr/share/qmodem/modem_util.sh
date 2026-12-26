#!/bin/sh
# Copyright (C) 2024 Tom <fjrcn@outlook.com>

# 决定本次 AT 是否走 ubus-at-daemon (输出 "-u" 或空)
#   ubus-at-daemon 常驻并已打开 AT 串口 (at-daemon list is_open=1) 时, 直连
#   tom_modem 会与它抢串口导致 AT 无响应 (FM150-AE 实测: AT+CPIN? 挂死 ->
#   页面 "SIM 错误，错误代码：miss")。只要 at-daemon 在运行就统一走 -u。
qmodem_ubus_flag()
{
	if ubus list at-daemon >/dev/null 2>&1; then
		echo "-u"
	else
		echo ""
	fi
}

at()
{
  local at_port=$1
  local new_str="${2/[$]/$}"
  local atcmd="${new_str/\"/\"}"
  [ "$clear_buffer" == "1" ] && options="$options -M"
  #过滤空行
  if [ "$(uci get qmodem.main.at_tool 2>/dev/null)" == "1" ]; then
   sms_tool_q -d $at_port at "$atcmd"
  else
   tom_modem $(qmodem_ubus_flag)  -d $at_port -o a -c "$atcmd" $options
  fi
}

fastat()
{
  local at_port=$1
  local new_str="${2/[$]/$}"
  local atcmd="${new_str/\"/\"}"
  #过滤空行
  if [ "$(uci get qmodem.main.at_tool 2>/dev/null)" == "1" ]; then
   sms_tool_q -t 1 -d $at_port at "$atcmd"
  else
   tom_modem -d $at_port -o a -c "$atcmd" -t 1
  fi
}

log2file()
{
	local subject="$1"
    local msg="$2"
	local path="$3"

	#打印日志
    local update_time=$(date +"%Y-%m-%d %H:%M:%S")
    echo "[${update_time}] ${subject}:${msg} " >> "${path}"
}

log2sys()
{
    local subject="$1"
    local msg="$2"
    logger -t "$subject" "$msg"
}

m_debug ()
{
	[ -z "$debug_subject" ] && subject="modem_util" || subject="$debug_subject"
	[ -n "$direct_debug" ] && echo "$subject" "$1"
	if [ -n "$log_file" ];then
		log2file "$subject" "$1" "$log_file"
	else
		log2sys "$subject" "$1"
	fi
}

update_sim_slot()
{
	. /lib/functions.sh
	board=$(board_name)
	case $board in
		zhixin,zx7981pm)
			# 在子 shell 中复用卡槽页的 AT 校验，按本次拨号的串口读取。
			# 切卡尚未提交时 simsel 仍是原卡，不能用来选择 PIN。
			local active brand
			brand=$(printf '%s' "$manufacturer" | tr 'A-Z' 'a-z')
			case "$brand" in
				fibocom|quectel)
					active=$(
						. /usr/lib/zx7981pm-sim.sh
						[ -n "$at_port" ] || exit 1
						SIM_AT_PORT=$at_port
						SIM_VENDOR=$brand
						SIM_AT_TRIES=2
						sim_active_slot
					)
					case "$active" in
						0|1) sim_slot=$((active + 1)) ;;
						*) sim_slot=unknown ;;
					esac ;;
				*) at_get_slot ;;
			esac
			;;
		HC,HC-G80*)
			sim_pin="/sys/class/gpio/sim/value"
			sim_pin_value=$(cat $sim_pin)
			[ "$sim_pin_value" == "0" ] && sim_slot="2" || sim_slot="1"
			#电平高表示SIM卡在卡槽1，电平低表示SIM卡在卡槽2
			debug "update_sim_slot:sim_slot=$sim_slot"
			;;
		ailf,gs2410|\
		huasifei,ws3006)
			sim_pin="/sys/class/gpio/dual_sim/value"
			#电平高则都在卡槽1，电平低则需要使用at查询
			[ "$(cat $sim_pin)" == "1" ] && sim_slot="1" || at_get_slot
			;;
		*)
			at_get_slot
			;;
	esac
}

at_get_slot()
{
	# modem_dial.sh / modem_hook.sh 里只定义了 manufacturer, 没有 vendor;
	# 之前 case $vendor 走 *) 分支, 对 Fibocom 也发 AT+QSIMDET? (FM150 不支持),
	# 在直连串口模式下会挂死 AT 口。这里用 manufacturer 兜底。
	local vendor="${vendor:-$manufacturer}"
	case $vendor in
		"quectel")
			at_res=$(at $at_port AT+QSIMDET? |grep +QSIMDET: |awk -F: '{print $2}')
			case "$at_res" in
				"1")
					sim_slot="1"
					;;
				"2")
					sim_slot="2"
					;;
				*)
					sim_slot="1"
					;;
			*)
				sim_slot="1"
				;;
			esac
			;;
		"fibocom")
			# FM150-AE 返回 "+GTDUALSIM: 0,\"SUB1\",\"No Service\"",
			# 用 awk -F: 取到的第 2 段含引号/逗号, 匹配不到 "0"/"1",
			# 这里只取首个数字 (0=SUB1/卡槽1, 1=SUB2/卡槽2)
			at_res=$(at $at_port AT+GTDUALSIM? | grep "+GTDUALSIM:" | sed -n 's/^+GTDUALSIM:[ ]*\([0-9]*\).*/\1/p' | head -1)
			case $at_res in
				"0")
					sim_slot="1"
					;;
				"1")
					sim_slot="2"
					;;
				*)
					sim_slot="1"
					;;
			*)
				sim_slot="1"
				;;
			esac
			;;
		"simcom")
			at_res=$(at $at_port AT+SMSIMCFG? | grep "+SMSIMCFG:" | awk -F',' '{print $2}' | sed 's/\r//g')
			case $at_res in
				"1")
					sim_slot="1"
					;;
				"2")
					sim_slot="2"
					;;
				*)
					sim_slot="1"
					;;
			*)
				sim_slot="1"
				;;
			esac
			;;
		"meig")
			at_res=$(at $at_port AT^SIMSLOT? | grep "\^SIMSLOT:" | awk -F': ' '{print $2}' | awk -F',' '{print $2}')
			case $at_res in
				"1")
					sim_slot="1"
					;;
				"0")
					sim_slot="2"
					;;
				*)
					sim_slot="1"
					;;
			*)
				sim_slot="1"
				;;
			esac
			;;
		"neoway")
			at_res=$(at $at_port 'AT+SIMCROSS?' | grep "+SIMCROSS:" | awk -F'[ ,]' '{print $2}' | sed 's/\r//g')
			case $at_res in
				"1")
					sim_slot="1"
					;;
				"2")
					sim_slot="2"
					;;
				*)
					sim_slot="1"
					;;
			*)
				sim_slot="1"
				;;
			esac
			;;
		"telit")
			at_res=$(at $at_port AT#QSS? | grep "#QSS:" | awk -F',' '{print $3}' | sed 's/\r//g')
			case $at_res in
				"0")
					sim_slot="1"
					;;
				"1")
					sim_slot="2"
					;;
				*)
					sim_slot="1"
					;;
			*)
				sim_slot="1"
				;;
			esac
			;;
		*)
			at_q_res=$(at $at_port AT+QSIMDET? |grep +QSIMDET: |awk -F: '{print $2}')
			at_f_res=$(at $at_port AT+GTDUALSIM? |grep +GTDUALSIM: |awk -F: '{print $2}')
			[ "$at_q_res" == "1" ] && sim_slot="1" && return
			[ "$at_q_res" == "2" ] && sim_slot="2" && return
			[ "$at_f_res" == "0" ] && sim_slot="1" && return
			[ "$at_f_res" == "1" ] && sim_slot="2" && return
			sim_slot="1"
		;;

	esac
}
