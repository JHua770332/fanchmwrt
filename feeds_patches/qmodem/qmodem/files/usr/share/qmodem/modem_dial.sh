#!/bin/sh
source /lib/functions.sh
#运行目录
MODEM_RUNDIR="/var/run/qmodem"
SCRIPT_DIR="/usr/share/qmodem"

modem_config=$1
mkdir -p "${MODEM_RUNDIR}/${modem_config}_dir"
log_file="${MODEM_RUNDIR}/${modem_config}_dir/dial_log"
debug_subject="modem_dial"
source "${SCRIPT_DIR}/generic.sh"
touch $log_file

exec_pre_dial()
{
    section=$1
    /usr/share/qmodem/modem_hook.sh $section pre_dial
}

get_led()
{
    config_foreach get_led_by_slot modem-slot
}

get_led_by_slot()
{
    local cfg="$1"
    config_get slot "$cfg" slot
    if [ "$modem_slot" = "$slot" ];then
        config_get sim_led "$cfg" sim_led
        config_get net_led "$cfg" net_led
    fi
}

get_associate_ethernet_by_path()
{
    local cfg="$1"
    config_get slot "$cfg" slot
    config_get ethernet "$cfg" ethernet
    if [ "$modem_slot" = "$slot" ];then
        config_get ethernet_5g "$cfg" ethernet_5g
    fi
}

set_led()
{
    local type=$1
    local modem_config=$2
    local value=$3
    get_led "$modem_slot"
    case $type in
        sim)
            [ -z "$sim_led" ] && return
            echo $value > /sys/class/leds/$sim_led/brightness
            ;;
        net)
            [ -z "$net_led" ] && return
            cfg_name=$(echo $net_led |tr ":" "_") 
            uci batch << EOF
set system.n${cfg_name}=led
set system.n${cfg_name}.name=${modem_slot}_net_indicator
set system.n${cfg_name}.sysfs=${net_led}
set system.n${cfg_name}.trigger=netdev
set system.n${cfg_name}.dev=${modem_netcard}
set system.n${cfg_name}.mode="link tx rx"
commit system
EOF

            /etc/init.d/led restart
            ;;
    esac
}

unlock_sim()
{
    pin=$1
    sim_lock_file="/var/run/qmodem/${modem_config}_dir/pincode"
    lock ${sim_lock_file}.lock
    if [ -f $sim_lock_file ] && [ "$pin" == "$(cat $sim_lock_file)"];then
        m_debug "pin code is already try"
    else
        
        res=$(at "$at_port" "AT+CPIN=\"$pin\"")
        case "$?" in
            0)
                m_debug "unlock sim card with pin code $pin success"
                ;;
            *)
                echo $pin > $sim_lock_file
                m_debug "info" "unlock sim card with pin code $pin failed,block try until nextboot"
                ;;
        esac
    fi
    lock -u ${sim_lock_file}.lock

}

get_platform_suggest_pdp_index()
{
    case $manufacturer in
    quectel)
        case $platform in
            lte)
                echo 3
                ;;
            *)
                echo 1
                ;;
        esac
    ;;
    fibocom)
        case $platform in
            mediatek)
                echo 3
                ;;
            *)
                echo 1
                ;;
        esac
    ;;
    *)
        echo 1
        ;;
    esac
}

update_config()
{
    config_load qmodem
    config_get state $modem_config state
    config_get enable_dial $modem_config enable_dial
    config_get modem_path $modem_config path
    config_get dial_tool $modem_config dial_tool
    config_get pdp_type $modem_config pdp_type
    config_get network_bridge $modem_config network_bridge
    config_get metric $modem_config metric
    config_get at_port $modem_config at_port
    config_get manufacturer $modem_config manufacturer
    # modem_util.sh 的 at_get_slot() 用 $vendor 分派 AT 指令, 这里补上别名
    vendor="$manufacturer"
    config_get platform $modem_config platform
    config_get use_ubus $modem_config use_ubus
    # 兼容历史脏值: 旧版 uci-defaults 曾把 use_ubus 写成 "'1'" (值里带单引号),
    # 直接比较会判为未启用; 这里去掉引号再参与判断。
    use_ubus=$(printf '%s' "$use_ubus" | tr -d "'\"")
    config_get _dial_modem_name "$modem_config" name
    case "$_dial_modem_name:$pdp_type" in
        fm150*:) pdp_type="ipv4v6" ;;
    esac

    config_get force_set_apn $modem_config force_set_apn
    config_get pdp_index $modem_config pdp_index
    [ -n "$pdp_index" ] && userset_pdp_index="1" || userset_pdp_index="0"
    config_get suggest_pdp_index $modem_config suggest_pdp_index
    [ -z "$suggest_pdp_index" ] && suggest_pdp_index=$(get_platform_suggest_pdp_index)
    [ -z "$pdp_index" ] && pdp_index=$suggest_pdp_index
    config_get ra_master $modem_config ra_master
    config_get extend_prefix $modem_config extend_prefix
    config_get en_bridge $modem_config en_bridge
    config_get do_not_add_dns $modem_config do_not_add_dns
    config_get dns_list $modem_config dns_list
    config_get huawei_dial_mode $modem_config huawei_dial_mode
    config_get donot_nat $modem_config donot_nat 0
    config_get global_dial main enable_dial
    # config_get ethernet_5g u$modem_config ethernet 转往口获取命令更新，待测试
    config_foreach get_associate_ethernet_by_path modem-slot
    modem_slot=$(basename $modem_path)
    config_get alias $modem_config alias
    # use_ubus_flag 要在 update_sim_slot (内部会发 AT 查卡槽) 之前就设好,
    # 否则 at_get_slot 里的 at 会走直连串口与 ubus-at-daemon 冲突挂死
    if [ "$use_ubus" = "1" ]; then
        use_ubus_flag="-u"
    else
        use_ubus_flag=""
    fi
    driver=$(get_driver)
    update_sim_slot
    case $sim_slot in
        1)
        config_get apn $modem_config apn
        config_get username $modem_config username
        config_get password $modem_config password
        config_get auth $modem_config auth
        config_get pincode $modem_config pincode
        ;;
        2)
        config_get apn $modem_config apn2
        config_get username $modem_config username2
        config_get password $modem_config password2
        config_get auth $modem_config auth2
        config_get pincode $modem_config pincode2
        [ -z "$apn" ] && config_get apn $modem_config apn
        [ -z "$username" ] && config_get username $modem_config username
        [ -z "$password" ] && config_get password $modem_config password
        [ -z "$auth" ] && config_get auth $modem_config auth
        [ -z "$pin" ] && config_get pincode $modem_config pincode
        ;;
        *)
            config_get apn $modem_config apn
            config_get username $modem_config username
            config_get password $modem_config password
            config_get auth $modem_config auth
            config_get pincode $modem_config pincode
            ;;
    esac
    # APN 兜底: 配置里没填 apn 时, 用 IMSI 前 5 位 (MCC+MNC) 推断国内运营商 APN。
    # FM150-AE 出厂 profile 1 的 APN 为空, quectel-CM-M 不带 -s 时会用这个空
    # profile, 拨号日志显示 "requestGetProfile[pdp:1 index:1] ///0/IPV4V6" 且
    # 永远 Detached。用户显式配置了 apn 的以配置为准。
    if [ -z "$apn" ]; then
        _imsi=$(at "$at_port" "AT+CIMI?" | tr -d '\r' | grep -oE '[0-9]{14,15}' | head -1)
        [ -z "$_imsi" ] && _imsi=$(at "$at_port" "AT+CIMI" | tr -d '\r' | grep -oE '[0-9]{14,15}' | head -1)
        _plmn=$(printf '%s' "$_imsi" | cut -c1-5)
        case "$_plmn" in
            46000|46002|46004|46007|46008) apn="cmnet" ;;
            46001|46006|46009|46010)       apn="3gnet" ;;
            46003|46005|46011|46012)       apn="ctnet" ;;
            46015)                         apn="cbn" ;;
        esac
        [ -n "$apn" ] && m_debug "apn auto by imsi($_plmn): $apn"
    fi
    modem_net=$(find $modem_path -name net |tail -1)
    modem_netcard=""
    [ -d "$modem_net" ] && modem_netcard=$(ls "$modem_net")
    interface_name=$modem_config
    [ -n "$alias" ] && interface_name=$alias
    interface6_name=${interface_name}v6
    if [ "$use_ubus" = "1" ]; then
        use_ubus_flag="-u"
    else
        use_ubus_flag=""
    fi
}

check_dial_prepare()
{
    local sim_fullfill=0 config_fullfill=0 netdev_fullfill=0
    cpin=$(at "$at_port" "AT+CPIN?")
    get_sim_status "$cpin"
    # 上游匹配 *READY*，不能把冷启动时的 NOT READY 当作可拨号。
    case "$_dial_modem_name:$driver:$sim_state_code" in
        fm150*:qmi:1)
            printf '%s\n' "$cpin" | grep -Eq '^[[:space:]]*[+]CPIN:[[:space:]]*READY[[:space:]]*$' || sim_state_code=0
            ;;
    esac
    [ "$manufacturer" = "neoway" ] && {
        local res
        res=$(at $at_port 'AT+SIMCROSS=1,1;$MYCCID' | grep -q "ERROR")
        if [ $? -ne 0 ]; then
            sim_state_code="1"
        else
            sim_state_code="0"
        fi
    }
    case $sim_state_code in
        "0")
            m_debug "info sim card is miss"
            ;;
        "1")
            m_debug "info sim card is ready"
            sim_fullfill=1
            ;;
        "2")
            m_debug "pin code required"
            [ -n "$pincode" ] && unlock_sim $pincode
            ;;
        *)
            m_debug "info sim card state is $sim_state_code"
            ;;
    esac
    
    if [ "$sim_fullfill" = "1" ];then
        set_led "sim" $modem_config 255
    else
        set_led "sim" $modem_config 0
    fi
    if [ -n "$modem_netcard" ] && [ -d "/sys/class/net/$modem_netcard" ];then
        netdev_fullfill=1
    else
        netdev_fullfill=0
    fi

    if [ "$enable_dial" = "1" ] && [ "$sim_fullfill" = "1" ] && [ "$state" != "disabled" ] ;then
        config_fullfill=1
    fi
    if [ "$config_fullfill" = "1" ] && [ "$sim_fullfill" = "1" ] && [ "$netdev_fullfill" = "1" ] ;then
        at "$at_port" "AT+CFUN=1"
        return 1
    else
        return 0
    fi
}

check_ip()
{
    case $manufacturer in
            "simcom")
                case $platform in
                    "qualcomm")
                        check_ip_command="AT+CGPADDR=6"
                        ;;
                esac
                ;;
            "neoway")
                case $platform in
                    "unisoc")
                        check_ip_command="AT+CGPADDR=1"
                        ;;
                esac
                ;;
            *)
                check_ip_command="AT+CGPADDR=$pdp_index"
                ;;
        esac

        if [ "$driver" = "mtk_pcie" ]; then
            mbim_port=$(echo "$at_port" | sed 's/at/mbim/g')
            local config=$(umbim -d $mbim_port config)
            ipaddr=$(echo "$config" | grep "ipv4address:" | awk '{print $2}' | cut -d'/' -f1)
            ipaddr="$ipaddr $(echo "$config" | grep "ipv6address:" | awk '{print $2}' | cut -d'/' -f1)"
        else
            ipaddr=$(at "$at_port" "$check_ip_command" | grep +CGPADDR:)
        fi

        if [ -n "$ipaddr" ];then
            ipv6=$(echo $ipaddr | grep -oE "\b([0-9a-fA-F]{0,4}:){2,7}[0-9a-fA-F]{0,4}\b")
            ipv4=$(echo $ipaddr | grep -oE "\b([0-9]{1,3}\.){3}[0-9]{1,3}\b")
            if [ "$manufacturer" = "simcom" ];then
                ipv4=$(echo $ipaddr | grep -oE "\b([0-9]{1,3}\.){3}[0-9]{1,3}\b" | grep -v "0\.0\.0\.0" | head -n 1)
                ipv6=$(echo $ipaddr | grep -oE "\b([0-9a-fA-F]{0,4}.){2,7}[0-9a-fA-F]{0,4}\b")
            fi
            # disallow_ipv4="0.0.0.0"
            # #remove the disallow ip
            # if [[ "$ipv4" == *"$disallow_ipv4"* ]];then
            #     ipv4=""
            # fi
            connection_status=0
            if [ -n "$ipv4" ];then
                connection_status=1
            fi
            if [ -n "$ipv6" ];then
                connection_status=2
            fi
            if [ -n "$ipv4" ] && [ -n "$ipv6" ];then
                connection_status=3
            fi
        else
            connection_status="-1"
            m_debug "at port response unexpected $ipaddr"
        fi
}

# 只有值变化时才更新 UCI。各标志由 set_if 的局部变量提供。
qm_set()
{
    local old
    old=$(uci -q get "$1") && [ "$old" = "$2" ] && return 0
    uci -q set "$1=$2" || return 1
    case "$1" in
        network.*) network_reload_flag=1 ;;
        dhcp.*) dhcp_reload_flag=1 ;;
    esac
}

qm_default()
{
    uci -q get "$1" >/dev/null || qm_set "$1" "$2"
}

qm_dns()
{
    local key="network.$interface_name" current previous dns
    current=$(uci -q get "$key.dns" || :)
    previous=$(uci -q get "$key.qmodem_dns" || :)
    if [ -n "$dns_list" ]; then
        if [ "$current" != "$dns_list" ]; then
            uci -q delete "$key.dns" || :
            for dns in $dns_list; do
                uci add_list "$key.dns=$dns" || return 1
            done
            network_reload_flag=1
        fi
        qm_set "$key.peerdns" 0
        qm_set "$key.qmodem_dns" "$dns_list"
    elif [ -n "$previous" ]; then
        # 只清除 QModem 自己写入、且用户未另行修改的 DNS。
        if [ "$current" = "$previous" ]; then
            uci -q delete "$key.dns" || :
            uci -q delete "$key.peerdns" || :
        fi
        uci -q delete "$key.qmodem_dns"
        network_reload_flag=1
    fi
    return 0
}

qm_wan()
{
    local zone wan="" members="" name
    # 同时支持具名和匿名区域。已有归属优先，禁止重复加入其它区域。
    for zone in $(uci -q show firewall | sed -n 's/^firewall\.\([^.]*\)=zone$/\1/p'); do
        members=$(uci -q get "firewall.$zone.network" || :)
        for name in $members; do
            [ "$name" != "$1" ] || return 0
        done
        if [ "$(uci -q get "firewall.$zone.name")" = wan ]; then
            wan=$zone
        fi
    done
    if [ -z "$wan" ]; then
        m_debug "no wan zone, keeping firewall configuration for $1"
        return 0
    fi
    uci add_list "firewall.$wan.network=$1" || return 1
    firewall_reload_flag=1
}

qm_interface_available()
{
    local key="network.$1" type
    case "$1" in
        ''|*[!a-zA-Z0-9_]*) return 1 ;;
    esac
    type=$(uci -q get "$key") || return 0
    [ "$type" = interface ] &&
        [ "$(uci -q get "$key.modem_config")" = "$modem_config" ] && return 0
    m_debug "interface $1 does not belong to modem $modem_config"
    return 1
}

qm_interface()
{
    local key="network.$1"
    qm_set "$key" interface || return 1
    qm_set "$key.modem_config" "$modem_config" || return 1
    qm_set "$key.proto" "$2" || return 1
    qm_set "$key.ifname" "$3" || return 1
    qm_set "$key.device" "$3" || return 1
    [ -z "$metric" ] || qm_set "$key.metric" "$metric" || return 1
    qm_wan "$1"
}

qm_drop_interface()
{
    if [ "$(uci -q get "network.$1.modem_config")" = "$modem_config" ]; then
        uci -q delete "network.$1" && network_reload_flag=1
    fi
    return 0
}

set_if()
{
    local network_reload_flag=0 dhcp_reload_flag=0 firewall_reload_flag=0
    local proto=dhcp protov6=dhcpv6 netdev="$modem_netcard" v6dev
    local v6="network.$interface6_name" relay="dhcp.$interface6_name"
    case "$manufacturer:$platform:$driver" in
        quectel:unisoc:mbim) proto=none; protov6=none ;;
        fibocom:mediatek:*) proto=static ;;
    esac
    case "$pdp_type" in
        ip|ipv6|ipv4v6) ;;
        *) m_debug "unknown PDP family, leaving interfaces unchanged"; return 0 ;;
    esac
    if [ -n "$ethernet_5g" ] && [ -d "/sys/class/net/$ethernet_5g" ] &&
       [ -n "$(handle_5gethernet)" ]; then
        netdev=$ethernet_5g
    fi
    [ -n "$netdev" ] || return 1
    # 先检查两个接口的归属，避免别名覆盖 LAN，或 IPv6 冲突时留下未提交的 IPv4 修改。
    qm_interface_available "$interface_name" || return 1
    qm_interface_available "$interface6_name" || return 1
    set_led net "$modem_config" "$netdev"
    if [ "$pdp_type" != ipv6 ]; then
        qm_interface "$interface_name" "$proto" "$netdev" || return 1
        qm_default "network.$interface_name.defaultroute" 1
        qm_dns || return 1
        v6dev="@$interface_name"
    else
        qm_drop_interface "$interface_name"
        v6dev=$netdev
    fi
    if [ "$pdp_type" != ip ]; then
        if ! uci -q get "$v6" >/dev/null; then
            qm_default network.lan.ipv6 1
            # OpenWrt 新安装的 LAN 默认 /60 无法使用移动网络唯一的 /64。
            if [ "$extend_prefix" = 1 ] && [ "$ra_master" != 1 ] &&
               [ "$(uci -q get network.lan.ip6assign)" = 60 ] &&
               [ "$network_bridge" != 1 ] && [ "$en_bridge" != 1 ]; then
                qm_set network.lan.ip6assign 64
            fi
            qm_default network.lan.ip6assign 64
        fi
        qm_interface "$interface6_name" "$protov6" "$v6dev" || return 1
        if [ "$ra_master" = 1 ]; then
            qm_set "$relay" dhcp
            qm_set "$relay.interface" "$interface6_name"
            qm_set "$relay.ra" relay
            qm_set "$relay.ndp" relay
            qm_set "$relay.master" 1
            qm_set "$relay.ignore" 1
            qm_set dhcp.lan.ra relay
            qm_set dhcp.lan.ndp relay
            qm_set dhcp.lan.dhcpv6 relay
        else
            if [ "$extend_prefix" = 1 ]; then
                qm_set "$v6.extendprefix" 1
                case "$_dial_modem_name:$driver:$pdp_type" in
                    fm150*:qmi:ipv4v6)
                        if [ "$network_bridge" != 1 ] && [ "$en_bridge" != 1 ]; then
                            qm_default "$v6.reqaddress" none
                            qm_default "$v6.reqprefix" no
                        fi
                        ;;
                esac
            elif [ "$(uci -q get "$v6.extendprefix")" = 1 ]; then
                uci -q delete "$v6.extendprefix" && network_reload_flag=1
            fi
            if [ "$(uci -q get "$relay.interface")" = "$interface6_name" ] &&
               [ "$(uci -q get "$relay.master")" = 1 ]; then
                uci -q delete "$relay" && dhcp_reload_flag=1
            fi
        fi
    else
        qm_drop_interface "$interface6_name"
    fi
    if [ "$network_reload_flag" = 1 ]; then
        uci commit network && ubus call network reload || return 1
    fi
    if [ "$firewall_reload_flag" = 1 ]; then
        uci commit firewall && /etc/init.d/firewall reload || return 1
    fi
    if [ "$dhcp_reload_flag" = 1 ]; then
        uci commit dhcp && /etc/init.d/odhcpd reload || return 1
    fi
    # 重新启用之前被 ifdown 的接口，避免 ifup 重读整个网络并强制断开连接。
    if [ "$pdp_type" != ipv6 ]; then
        ubus call "network.interface.$interface_name" up >/dev/null 2>&1
    fi
    if [ "$pdp_type" != ip ]; then
        ubus call "network.interface.$interface6_name" up >/dev/null 2>&1
    fi
    return 0
}

flush_if()
{
    # uci delete network.${interface_name}
    # uci delete network.${interface6_name}
    # uci delete dhcp.${interface6_name}
    # uci commit network
    # uci commit dhcp
    # set_led "net" $modem_config
    # set_led "sim" $modem_config 0
    # m_debug "delete interface $interface_name"
    config_load network
    remove_target="$modem_config"
    config_foreach flush_ip_cb "interface"
    set_led "net" $modem_config
    set_led "sim" $modem_config 0
    m_debug "delete interface $interface_name"
    uci commit network
    uci commit dhcp
}

flush_ip_cb()
{
    local network_cfg=$1
    local bind_modem_config
    config_get bind_modem_config "$network_cfg" modem_config
    if [ "$remove_target" = "$bind_modem_config" ];then
        uci delete network.$network_cfg
    fi
    
}

dial(){
    local dial_prepare=0
    update_config
    m_debug "modem_path=$modem_path,driver=$driver,interface=$interface_name,at_port=$at_port,using_sim_slot:$sim_slot,dns_list:$dns_list"
    # 首次配置已有 APN 时立即检查。其余沿用 5 秒等待，给 SIM 初始化和 IMSI 查询留时间。
    case "$_dial_modem_name:$driver:$modem_netcard" in
        fm150*:qmi:wwan*|fm150*:qmi:rmnet*)
            if [ "$network_bridge" != 1 ] && [ "$en_bridge" != 1 ] && [ -n "$apn" ]; then
                check_dial_prepare || dial_prepare=$?
            fi
            ;;
    esac
    while [ "$dial_prepare" != 1 ] ; do
        sleep 5
        update_config
        check_dial_prepare || dial_prepare=$?
    done
    set_if || { m_debug "interface setup failed, aborting dial"; return 1; }
    m_debug "dialing $modem_path driver $driver"
    exec_pre_dial $modem_config
    case $driver in
        "qmi")
            qmi_dial
            ;;
        "mbim")
            mbim_dial
            ;;
        "mhi")
            mhi_dial
            ;;
        "ncm")
            at_dial_monitor
            ;;
        "ecm")
            at_dial_monitor
            ;;
        "rndis")
            at_dial_monitor
            ;;
        "mtk_pcie")
            at_dial_monitor
            ;;
        *)
            mbim_dial
            ;;
    esac
}

wwan_hang()
{
    m_debug "wwan_hang"
}

ecm_hang()
{
    m_debug "ecm_hang"
    auto_dial_hang_fail=0
    auto_dial_hang
    auto_dial_hang_fail=$?
    if [ $auto_dial_hang_fail -eq 0 ]; then
        return
    fi
    case "$manufacturer" in
        "quectel")
            at_command="AT+QNETDEVCTL=$pdp_index,2,1"
            ;;
        "fibocom")
            case "$platform" in
                "mediatek")
                    at_command="AT+CGACT=0,$pdp_index"
                    ;;
                *)
                    at_command="AT+GTRNDIS=0,$pdp_index"
                    ;;
            esac
            ;;
        "meig")
            at_command='AT$QCRMCALL=0,0,3,2,'$pdp_index
            ;;
        "huawei")
            at_command="AT^NDISDUP=0,0"
            ;;
        "neoway")
            delay=3
            at_command='AT$MYUSBNETACT=0,0'
            ;;
        "gosuncn")
            at_command="AT+ZECMCALL=0"
            ;;
        *)
            at_command="ATI"
            ;;
    esac
    at "${at_port}" "${at_command}"
    [ -n "$delay" ] && sleep "$delay"
}

auto_dial_stop(){
    m_debug "stop auto dial"
    case "$manufacturer" in
        "huawei")
        case "$platform" in
            "unisoc")
            ;;
        esac
        ;;
    esac
}


hang()
{
    m_debug "hang up $modem_path driver $driver"
    case $driver in
        "ncm")
            ecm_hang
            ;;
        "ecm")
            ecm_hang
            ;;
        "rndis")
            ecm_hang
            ;;
        "qmi")
            wwan_hang
            ;;
        "mbim")
            wwan_hang
            ;;
        "mhi")
            wwan_hang
            ;;
    esac
    # FM150 QMI 重拨只停用本模块的接口，保留额外路由、DNS 等用户选项。
    # 若改了接口别名，仍让原清理流程移除旧接口。
    case "$_dial_modem_name:$driver" in
        fm150*:qmi)
            if [ "$network_bridge" != 1 ] && [ "$en_bridge" != 1 ] &&
               [ "$state" = enabled ] && [ "$enable_dial" = 1 ] &&
               [ "$(uci -q get "network.$interface_name.modem_config")" = "$modem_config" ]; then
                if [ "$(uci -q get "network.$interface6_name.modem_config")" = "$modem_config" ]; then
                    ifdown "$interface6_name"
                fi
                ifdown "$interface_name"
                set_led net "$modem_config"
                set_led sim "$modem_config" 0
                return 0
            fi
            ;;
    esac
    flush_if
}

mbim_dial(){
    if [ -z "$apn" ];then
        apn="auto"
    fi
    qmi_dial
}

mhi_dial()
{
    qmi_dial
}

fm150_stack_ready()
{
    ip -4 addr show dev "$modem_netcard" scope global | grep -q 'inet ' &&
    ip -4 route show default dev "$modem_netcard" | grep -q '^default ' &&
    ip -6 addr show dev "$modem_netcard" scope global | grep -vE 'tentative|dadfailed|deprecated' | grep -q 'inet6 [23]' &&
    ip -6 route show default dev "$modem_netcard" | grep -q '^default '
}

fm150_stop_cm()
{
    local n=0
    [ -n "$cm_pid" ] || return 0
    if kill -TERM "$cm_pid" 2>/dev/null; then
        while [ "$n" -lt 3 ] && kill -0 "$cm_pid" 2>/dev/null; do
            sleep 1
            n=$((n+1))
        done
        [ "$n" -lt 3 ] || kill -KILL "$cm_pid" 2>/dev/null || :
    fi
    wait "$cm_pid" 2>/dev/null || :
    cm_pid=
}

# FM150 的第二路 WDS 有时会等 120 秒。仅为本次 QMI 实例回退，保留 UCI 首选值。
fm150_qmi_dial()
{
    local cm="$1" cm_pid="" family="-4 -6" elapsed limit=30
    shift
    trap 'trap "" TERM INT HUP; fm150_stop_cm; exit 0' TERM INT HUP
    while :; do
        if [ "$family" = "-4 -6" ]; then
            # 上次拨号异常退出时，旧地址和路由可能仍在。只清理本模组的数据口。
            ip addr flush dev "$modem_netcard" scope global
            ubus call "network.interface.$interface6_name" up >/dev/null 2>&1
        fi
        m_debug "FM150 QMI $modem_netcard starting $family"
        "$cm" $family "$@" &
        cm_pid=$!
        if [ "$family" = "-4 -6" ]; then
            elapsed=0
            while [ "$elapsed" -lt "$limit" ] && kill -0 "$cm_pid" 2>/dev/null; do
                sleep 1
                elapsed=$((elapsed+1))
                fm150_stack_ready && break
            done
            if ! kill -0 "$cm_pid" 2>/dev/null || ! fm150_stack_ready; then
                m_debug "FM150 QMI dual stack unavailable after ${elapsed}s, falling back to IPv4"
                fm150_stop_cm
                ifdown "$interface6_name"
                # CM 被强制结束时无法自行撤销它配置的地址和默认路由。
                ip -6 route flush default dev "$modem_netcard"
                ip -6 addr flush dev "$modem_netcard" scope global
                family="-4"
                continue
            fi
            m_debug "FM150 QMI dual stack ready in ${elapsed}s"
        fi
        wait "$cm_pid"
        cm_pid=
        m_debug "FM150 QMI exited, retrying $family"
        sleep 3
    done
}

qmi_dial()
{
    local cm="quectel-CM" family
    [ -e "/usr/bin/quectel-CM-M" ] && cm="quectel-CM-M" && tom_modified=1
    case $pdp_type in
        "ip") family="-4" ;;
        "ipv6") family="-6" ;;
        *) family="-4 -6" ;;
    esac
    cmd_line=""

    if [ "$network_bridge" = "1" ]; then
        cmd_line="$cmd_line -b"
    fi
    if [ -n "$pdp_index" ] && [ "$userset_pdp_index" = "1" ]; then
        cmd_line="$cmd_line -n $pdp_index"
    fi
    if [ "$manufacturer" = "telit" ] && [ "$force_set_apn" != "1" ];then
        m_debug 'please use force apn set for telit modem'
    fi
    if [ -n "$apn" ]; then
        cmd_line="$cmd_line -s $apn"
    fi
    if [ -n "$username" ]; then
        cmd_line="$cmd_line $username"
    fi
    if [ -n "$password" ]; then
        cmd_line="$cmd_line $password"
    fi
    if [ "$auth" != "none" ]; then
        cmd_line="$cmd_line $auth"
    fi
    if [ -n "$modem_netcard" ]; then
    qmi_if=$modem_netcard
    #if is wwan* ,use the first part of the name
    if  [[ "$modem_netcard" = "wwan"* ]];then
        qmi_if=$(echo "$modem_netcard" | cut -d_ -f1)
    fi
    #if is rmnet* ,use the first part of the name
    if [[ "$modem_netcard" = "rmnet"* ]];then
        qmi_if=$(echo "$modem_netcard" | cut -d. -f1)
    fi
        cmd_line="${cmd_line} -i ${qmi_if}"
    fi
    if [ "$en_bridge" = "1" ];then
        cmd_line="${cmd_line} -b"
    fi
    if [ "$do_not_add_dns" = "1" ];then
        cmd_line="${cmd_line} -D"
    fi
    if [ -e "/usr/bin/quectel-CM-M" ];then
        [ -n "$metric" ] && cmd_line="$cmd_line -d -M $metric"
        [ "$force_set_apn" == "1" ] && cmd_line="$cmd_line -F"
    else
        [ -n "$metric" ] && cmd_line="$cmd_line"
    fi
    cmd_line="$cmd_line -f $log_file"
    case "$_dial_modem_name:$driver:$pdp_type:$modem_netcard" in
        fm150*:qmi:ipv4v6:wwan*|fm150*:qmi:ipv4v6:rmnet*)
            if [ "$network_bridge" != 1 ] && [ "$en_bridge" != 1 ]; then
                fm150_qmi_dial "$cm" $cmd_line
                return
            fi
            ;;
    esac
    cmd_line="$cm $family$cmd_line"
    while true; do
        m_debug "dialing $cm $family on $modem_netcard"
        $cmd_line
        m_debug "quectel-CM exited, retrying dial"
        sleep 3
    done
}

at_dial()
{
    if [ -z "$pdp_type" ];then
        pdp_type="IP"
    fi
    [ -n "$apn" ] && apn_append=",\"$apn\"" || apn_append=""
    local at_command='AT+COPS=0,0'
    tmp=$(at "${at_port}" "${at_command}")
    pdp_type=$(echo $pdp_type | tr 'a-z' 'A-Z')
    case $manufacturer in
        "quectel")
            [ "$donot_nat" = "1" ] && nat_cfg="AT+QCFG=\"nat\",0" || nat_cfg="AT+QCFG=\"nat\",1"
            case $platform in
                "hisilicon")
                    at_command="AT+QNETDEVCTL=1,1,1"
                    cgdcont_command=""
                    ;;

                "unisoc")
                    at_command="AT+QNETDEVCTL=1,$pdp_index,1" # +QNETDEVCTL: <cid>,<op>,<state> 
                    cgdcont_command="AT+CGDCONT=$pdp_index,\"$pdp_type\""$apn_append
                    ;;
                *)
                    at_command="AT+QNETDEVCTL=3,$pdp_index,1" #LTE Standard AT+QNETDEVCTL=<connect_type>[,<CID>[,<URC_switch>]] 
                    cgdcont_command="AT+CGDCONT=$pdp_index,\"$pdp_type\""$apn_append
                    ;;
            esac
            ;;
        "fibocom")
            case $platform in
                "qualcomm")
                    # ZX7981PM 适配: 3.0.2 缺少 fibocom/qualcomm 分支, FM150-AE 走
                    # ECM/RNDIS/NCM 拨号时 at_command 会退化为 AT+COPS=0,0, 从不拨号。
                    # 补上与 3.4.0 一致的 GTRNDIS 拨号命令 (FM150 实测 AT+GTRNDIS=1,1)。
                    at_command="AT+GTRNDIS=1,$pdp_index"
                    cgdcont_command="AT+CGDCONT=$pdp_index,\"$pdp_type\""$apn_append
                    if [ -n "$auth" ]; then
                        case $auth in
                            "pap")
                                auth_num=1 ;;
                            "chap")
                                auth_num=2 ;;
                            "auto"|"both"|"MsChapV2")
                                auth_num=3 ;;
                            *)
                                auth_num=0 ;;
                        esac
                        if [ -n "$username" ] || [ -n "$password" ] && [ "$auth_num" != "0" ] ; then
                            ppp_auth_command="AT+MGAUTH=$pdp_index,$auth_num,\"$username\",\"$password\""
                        fi
                    fi
                    ;;
                "mediatek")
                    # delay=3
                    # [ "$apn" = "auto" ] || [ -z "$apn" ] && apn="cbnet"
                    if [ "$pdp_index" = "3" ];then
                        delay=3
                        [ "$apn" = "auto" ] || [ -z "$apn" ] && apn="cbnet"
                        m_debug "Due to a historical issue (https://github.com/FUjr/QModem/issues/179#issuecomment-3968653343), the fm350 pdp_index was incorrectly set to 3, which caused dialing to work but remain unstable. In version 2026.2.27, we have fixed this issue."
                        m_debug "To avoid unexpectedly removing legacy configuration files, we applied additional handling to ensure consistent behavior with previous versions. However, if you see this message, please manually set the pdp_index to 0. We apologize for any inconvenience caused."
                    fi
                    at_command="AT+CGACT=1,$pdp_index"
                    cgdcont_command="AT+CGDCONT=$pdp_index,\"$pdp_type\",\"$apn\""
                    ;;
                "lte")
                    at_command="AT+GTRNDIS=1,$pdp_index"
                    cgdcont_command="AT+CGDCONT=$pdp_index,\"$pdp_type\""$apn_append
                    if [ -n "$auth" ]; then
                        case $auth in
                            "pap") 
                                auth_num=1 ;;
                            "chap") 
                                auth_num=2 ;;
                            "auto"|"both"|"MsChapV2") 
                                auth_num=3 ;;
                            *) 
                                auth_num=0 ;;
                        esac
                        if [ -n "$username" ] || [ -n "$password" ] && [ "$auth_num" != "0" ] ; then
                            ppp_auth_command="AT+MGAUTH=$pdp_index,$auth_num,\"$username\",\"$password\""
                        fi
                    fi
                    ;;
                "unisoc")
                    at_command="AT+GTRNDIS=1,$pdp_index"
                    cgdcont_command="AT+CGDCONT=$pdp_index,\"$pdp_type\""$apn_append
                    if [ -n "$auth" ]; then
                        case $auth in
                            "pap") 
                                auth_num=1 ;;
                            "chap") 
                                auth_num=2 ;;
                            "auto"|"both"|"MsChapV2") 
                                auth_num=3 ;;
                            *) 
                                auth_num=0 ;;
                        esac
                        if [ -n "$username" ] || [ -n "$password" ] && [ "$auth_num" != "0" ] ; then
                            ppp_auth_command="AT+MGAUTH=$pdp_index,$auth_num,\"$username\",\"$password\""
                        fi
                    fi
            esac
            ;;
        "huawei")
            case $platform in
                "hisilicon")
                    at_command="AT^NDISDUP=1,$pdp_index"
                    cgdcont_command="AT+CGDCONT=$pdp_index,\"$pdp_type\""$apn_append
                    if [ -n "$auth" ]; then
                        case $auth in
                            "pap") 
                                auth_num=1 ;;
                            "chap") 
                                auth_num=2 ;;
                            "auto"|"both"|"MsChapV2") 
                                auth_num=3 ;;
                            *) 
                                auth_num=0 ;;
                        esac
                        if [ -n "$username" ] || [ -n "$password" ] && [ "$auth_num" != "0" ] ; then
                            plmn=$(at ${at_port} "AT+COPS=3,2;+COPS?" | grep "+COPS:" | sed 's/+COPS: //g' | cut -d',' -f3 | sed 's/\"//g' | cut -c1-5 | grep -o  -o '[0-9]\{5\}')
                            [ -z "$plmn" ] && plmn="00000"
                            ppp_auth_command="AT^AUTHDATA=$pdp_index,$auth_num,$plmn,\"$username\",\"$password\""
                        fi
                    fi
                    ;;
            esac
            ;;
        "simcom")
            case $platform in
                "qualcomm")
                    local cnmp=$(at ${at_port} "AT+CNMP?" | grep "+CNMP:" | sed 's/+CNMP: //g' | sed 's/\r//g')
                    at_command="AT+CNMP=$cnmp;+CNWINFO=1"
                    cgdcont_command="AT+CGDCONT=1,\"$pdp_type\""$apn_append
                    ;;
            esac
            ;;
        "meig")
            case $platform in
                "qualcomm")
                    at_command='AT$QCRMCALL=1,0,3,2,'$pdp_index
                    cgdcont_command="AT+CGDCONT=1,\"$pdp_type\""$apn_append
                    ;;
            esac
            ;;
        "neoway")
            case $platform in
                "unisoc")
                    at_command='AT$MYUSBNETACT=0,1'
                    cgdcont_command="AT+CGDCONT=1,\"$pdp_type\""$apn_append
                    ;;
            esac
            ;;
        "telit")
            case $platform in
                "qualcomm")
                    at_command="AT#ICMAUTOCONN=1,$pdp_index"
                    cgdcont_command="AT+CGDCONT=$pdp_index,\"$pdp_type\""$apn_append
                    ;;
            esac
            ;;
        "gosuncn")
            case $platform in
                "lte")
                    at_command="AT+ZECMCALL=1"
                    cgdcont_command="AT+CGDCONT=$pdp_index,\"$pdp_type\""$apn_append
                    ;;
            esac
            ;;
    esac
	m_debug "dialing: vendor:$manufacturer; platform:$platform; driver:$driver; apn:$apn; command:$at_command pdp_index:$pdp_index"
    m_debug "dial_cmd: $at_command; cgdcont_cmd: $cgdcont_command; ppp_auth_cmd: $ppp_auth_command"
	case $driver in
        "mtk_pcie")
            mbim_port=$(echo "$at_port" | sed 's/at/mbim/g')
            [ -n "$apn" ] || apn="auto"
        	rf_status=$(umbim -d  $mbim_port radio|sed -n 's/.*swradiostate: *//p')
        	[ "$rf_status" = "off" ] && umbim -d  $mbim_port radio on
        	umbim -d $mbim_port disconnect
        	sleep 1
        	umbim -d $mbim_port connect 0 --apn $apn
		 	;;
		*)
  			at "${at_port}" "${cgdcont_command}"
            [ -n "$ppp_auth_command" ] && at "${at_port}" "$ppp_auth_command"
            [ -n "$nat_cfg" ] && at "${at_port}" "$nat_cfg"
        	at "${at_port}" "$at_command"
		 	;;
	esac
}

at_auto_dial()
{
    case $manufacturer in
        "huawei")
            case $platform in
                "unisoc")
                    huawei_auto_dial_unisoc
                    return 0
                    ;;
            esac
            ;;
    esac
    return 1
}

huawei_auto_dial_unisoc()
{
    m_debug "huawei_auto_dial: auto dial(no monitor)"
    m_debug "huawei_auto_dial: vendor:$manufacturer; platform:$platform; driver:$driver; apn:$apn; command:$at_command; pdp_index:$pdp_index; huawei_dial_mode:$huawei_dial_mode; at_port:$at_port"
    # dial prepare
    cgdcont_command="AT+CGDCONT=$pdp_index,\"$pdp_type\",\"$apn\""
    at "$at_port" "$cgdcont_command"
    # get current auto dial setting
    at_command='AT^SETAUTODIAL?'
    at_res=$(at "$at_port" "$at_command" | grep 'SETAUTO')
    # return ^SETAUTODAIL:1,x
    current_setting=${at_res##*:}
    dial_status=$(echo "$current_setting" | cut -d ',' -f 1)
    current_dial_mode=$(echo "$current_setting" | cut -d ',' -f 2)
    m_debug "current dial status: $dial_status, current dial mode: $current_dial_mode"
    # if dial stat is disabled, or when huawei_dial_mode is not empty and current dial mode is not equal to huawei_dial_mode, enable dial
    if [ "$dial_status" = "0" ] || [ ! -z "$huawei_dial_mode" ] && [ "$current_dial_mode" != "$huawei_dial_mode" ]; then
        [ -n "$huawei_dial_mode" ] && dial_mode=",$huawei_dial_mode" || dial_mode=",4"
        at_command="AT^SETAUTODIAL=1$dial_mode"
        at "$at_port" "$at_command"
    fi
}

auto_dial_hang_huawei_unisoc()
{
    m_debug "huawei_auto_hang"
    at_command='AT^SETAUTODIAL?'
    current_setting=$(at "$at_port" "$at_command" | grep 'SETAUTO')
    # return ^SETAUTODAIL:1,x
    current_setting=${current_setting##*:}
    dial_status=$(echo "$current_setting" | cut -d ',' -f 1)
    if [ "$dial_status" = "1" ]; then 
        at_command="AT^SETAUTODIAL=0"
        at "$at_port" "$at_command"
        m_debug "huawei_at_hang: auto hang done"
        m_debug "huawei_at_hang: turning radio off"
        off_cmd="AT+CFUN=0"
        on_cmd="AT+CFUN=1"
        at "$at_port" "$off_cmd"
        m_debug "huawei_at_hang: turning radio on"
        at "$at_port" "$on_cmd"
        return 0
    fi
    return 1
}

auto_dial_hang(){
    m_debug "auto_dial_hang"
    case "$manufacturer" in 
        "huawei")
            case "$platform" in
                "unisoc")
                    auto_dial_hang_huawei_unisoc
                    return $?
                    ;;
            esac
            ;;
    esac
    return 1
}

ip_change_fm350()
{
    m_debug "ip_change_fm350"
    local public_dns1_ipv4="223.5.5.5"
    local public_dns2_ipv4="119.29.29.29"
    local netmask="255.255.255.0"

    if [ "$driver" = "mtk_pcie" ]; then
        mbim_port=$(echo "$at_port" | sed 's/at/mbim/g')

        local config=$(umbim -d $mbim_port config)
        ipv4_config=$(echo "$config" | grep "ipv4address:" | awk '{print $2}' | cut -d'/' -f1)
        gateway=$(echo "$config" | grep "ipv4gateway:" | awk '{print $2}')

        ipv4_dns1=$(echo "$config" | grep "ipv4dnsserver:" | head -n 1 | awk '{print $2}')
        ipv4_dns2=$(echo "$config" | grep "ipv4dnsserver:" | tail -n 1 | awk '{print $2}')
        [ -z "$ipv4_dns1" ] && ipv4_dns1="$public_dns1_ipv4"
        [ -z "$ipv4_dns2" ] && ipv4_dns2="$public_dns2_ipv4"
        # m_debug "umbim config: ipv4=$ipv4_config, gateway=$gateway, netmask=$netmask, dns1=$ipv4_dns1, dns2=$ipv4_dns2"
    else
        at_command="AT+CGPADDR=$pdp_index"
        response=$(at ${at_port} ${at_command})
        ipv4_config=$(echo "$response" | grep "+CGPADDR:" | grep -o '"[0-9]\+\.[0-9]\+\.[0-9]\+\.[0-9]\+"' | head -1 | tr -d '"')
        gateway="${ipv4_config%.*}.1"

        response=$(at ${at_port} "AT+GTDNS=$pdp_index")
        ipv4_dns=$(echo "$response" | grep "+GTDNS:" | head -1)
        ipv4_dns1=$(echo "$ipv4_dns" | grep -o '"[0-9]\+\.[0-9]\+\.[0-9]\+\.[0-9]\+"' | head -1 | tr -d '"')
        ipv4_dns2=$(echo "$ipv4_dns" | grep -o '"[0-9]\+\.[0-9]\+\.[0-9]\+\.[0-9]\+"' | tail -1 | tr -d '"')
        [ -z "$ipv4_dns1" ] && ipv4_dns1="$public_dns1_ipv4"
        [ -z "$ipv4_dns2" ] && ipv4_dns2="$public_dns2_ipv4"
        uci_ipv4=$(uci -q get network.$interface_name.ipaddr)
    fi
    uci set network.${interface_name}.proto='static'
    uci set network.${interface_name}.ipaddr="${ipv4_config}"
    uci set network.${interface_name}.netmask="${netmask}"
    uci set network.${interface_name}.gateway="${gateway}"
    uci set network.${interface_name}.peerdns='0'
    uci -q del network.${interface_name}.dns
    uci add_list network.${interface_name}.dns="${ipv4_dns1}"
    uci add_list network.${interface_name}.dns="${ipv4_dns2}"
    uci commit network
    ifdown ${interface_name}
    ifup ${interface_name}
    m_debug "set interface $interface_name to $ipv4_config"

}

handle_5gethernet()
{
    case $manufacturer in
        "quectel")
            case $platform in
                "qualcomm")
                    quectel_qualcomm_ethernet
                    ;;
                "unisoc")
                    quectel_unisoc_ethernet
                    ;;
            esac
            ;;
    esac
}

quectel_unisoc_ethernet()
{
    case "$driver" in
        "ncm"|\
        "ecm"|\
        "rndis")
            check_ethernet_cmd="AT+QCFG=\"ethernet\""
            time=0
            while [ $time -lt 5 ]; do
                result=$(at $at_port $check_ethernet_cmd | grep "+QCFG:")
                if [ -n "$result" ]; then
                    if [ -n "$(echo $result | grep "ethernet\",1")" ]; then
                        echo "1"
                        m_debug "5G Ethernet mode is enabled"
                        break
                    fi
                fi
                sleep 5
                time=$((time+1))
            done
        ;;
    esac
}

quectel_qualcomm_ethernet()
{
     case "$driver" in
        "mbim")
            eth_driver_at="AT+QETH=\"eth_driver\""
            data_interface_at="AT+QCFG=\"data_interface\""
            ehter_driver_expect="\"r8125\",1"
            data_interface_expect="\"data_interface\",1"

            time=0
            while [ $time -lt 5 ]; do
                eth_driver_result=$(at $at_port $eth_driver_at | grep "+QETH:")
                time=$(($time+1))
                sleep 1
                if [ -n "$eth_driver_result" ];then
                    break
                fi
            done
            time=0
            while [ $time -lt 5 ]; do
                data_interface_result=$(at $at_port $data_interface_at | grep "+QCFG:")
                time=$(($time+1))
                sleep 1
                if [ -n "$data_interface_result" ];then
                    break
                fi
            done
            eth_driver_pass=$(echo $eth_driver_result | grep "$ehter_driver_expect")
            data_interface_pass=$(echo $data_interface_result | grep "$data_interface_expect")
            if  [ -n "$eth_driver_pass" ] && [ -n "$data_interface_pass" ];then
                echo "1"
                m_debug "5G Ethernet mode is enabled"
            fi
            ;;
    esac
}

handle_ip_change()
{
    export ipv4
    export ipv6
    export connection_status
    m_debug  "ip changed from $ipv6_cache,$ipv4_cache to $ipv6,$ipv4"
    case $manufacturer in
        "fibocom")
            case $platform in
                "mediatek")
                    ip_change_fm350
                    ;;
            esac
            ;;
    esac
}

check_logfile_line()
{
    local line=$(wc -l $log_file | awk '{print $1}')
    if [ $line -gt 300 ];then
        echo "" > $log_file
        m_debug  "log file line is over 300,clear it"
    fi
}

unexpected_response_count=0
at_dial_monitor()
{
    #check if support auto dial
    auto_dial_support=0
    at_auto_dial
    auto_dial_support=$?
    if [ $auto_dial_support -eq 0 ]; then
        m_debug "dialing service is managed by modem(auto dial), do not need monitor"
        while true; do
            sleep 30
        done
    fi
    at_dial
    ipv4_cache=$ipv4
    ipv6_cache=$ipv6
    sleep 5
    while true; do
        check_ip
        case $connection_status in
            0)
                at_dial
                sleep 3
                ;;
            -1)
                unexpected_response_count=$((unexpected_response_count+1))
                if [ $unexpected_response_count -gt 3 ]; then
                    at_dial
                    unexpected_response_count=0
                fi
                sleep 5
                ;;
            *)
                if [ "$ipv4" != "$ipv4_cache" ] || [ "$ipv6" != "$ipv6_cache" ]; then
                    handle_ip_change
                    ipv4_cache=$ipv4
                    ipv6_cache=$ipv6
                fi

                pdp_type=$(echo $pdp_type | tr 'A-Z' 'a-z')
                if [ "$pdp_type" = "ipv4v6" ]; then
                    local ifup_time=$(ubus call network.interface.$interface6_name status 2>/dev/null | jsonfilter -e '@.uptime' 2>/dev/null || echo 0)
                    local origin_device=$(uci -q get network.$interface_name.device 2>/dev/null || echo "")
                    [ "$ifup_time" -lt 5 ] && { sleep 2; continue; }
                    rdisc6 $origin_device &
                    ndisc6 fe80::1 $origin_device &
                fi
                sleep 15
                ;;
        esac
        check_logfile_line
    done
}

case "$2" in
    "hang")
        debug_subject="modem_hang"
        update_config
        hang;;
    "dial")
        case "$state" in
            "disabled")
                debug_subject="modem_hang"
                hang;;
            *)
                dial;;
        esac
esac
