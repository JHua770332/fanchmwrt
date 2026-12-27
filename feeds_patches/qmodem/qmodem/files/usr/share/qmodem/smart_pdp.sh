#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Sourced by modem_dial.sh. The configured PDP stays intact across redials.
pdp_record() {
    local file="${MODEM_RUNDIR}/${modem_config}_dir/pdp_status"
    printf '%s %s %s %s %s\n' "$$" "$requested_pdp" "$pdp_type" "$1" "$pdp_since" > "$file.$$" &&
        mv -f "$file.$$" "$file"
    m_debug "PDP: $requested_pdp -> $pdp_type ($1)"
}

pdp_select() {
    pdp_reason=manual
    case "$requested_pdp" in
        smart)
            pdp_type=ipv4v6
            pdp_reason=trial
            # Bridge mode does not give the router an address. Some platforms
            # manage their own PDP and cannot be retried with an AT IP profile.
            case "$driver:$manufacturer:$platform" in
                mtk_pcie:*|*:huawei:unisoc|*:quectel:hisilicon)
                    pdp_reason=managed ;;
                qmi:*|mbim:*|mhi:*|ecm:*|rndis:*|ncm:*) ;;
                *) pdp_reason=managed ;;
            esac
            if [ "$en_bridge" = 1 ] || [ "$network_bridge" = 1 ]; then
                pdp_reason=managed
            fi
            ;;
    esac
    case "$_dial_modem_name" in
        fm150*|FM150*)
            case "$pdp_type" in
                ""|ipv4v6) pdp_type=ip; pdp_reason=compat ;;
            esac ;;
    esac
}

pdp_now() { cut -d. -f1 /proc/uptime; }

pdp_start() {
    pdp_misses=0
    pdp_hits=0
    pdp_since=$(pdp_now)
    pdp_switch=$(cat /tmp/zx7981pm-sim.pid 2>/dev/null || :)
    pdp_record "$pdp_reason"
}

# Only consider the device assigned to this modem. Include source-policy
# tables. A missing tool, interface removal or unreadable state is inconclusive.
pdp_link() {
    local dev="$set_modem_netcard" addresses routes
    case "$dev" in ''|*[!a-zA-Z0-9_.-]*) return 2 ;; esac
    addresses=$(ip -o addr show dev "$dev" scope global 2>/dev/null) || return 2
    if printf '%s\n' "$addresses" | grep -E ' inet ' | grep -qvE ' inet (0\.|169\.254\.)'; then
        routes=$(ip -4 route show table all dev "$dev" 2>/dev/null) || return 2
        if printf '%s\n' "$routes" | grep -E '^default( |$)' | grep -qv 'linkdown'; then return 0; fi
    fi
    if printf '%s\n' "$addresses" | grep -E ' inet6 [23][0-9a-fA-F]{3}:' | grep -qvE 'tentative|dadfailed'; then
        routes=$(ip -6 route show table all dev "$dev" 2>/dev/null) || return 2
        if printf '%s\n' "$routes" | grep -E '^default( |$)' | grep -qv 'linkdown'; then return 0; fi
    fi
    return 1
}

# Return success only for the single transition to IPv4. A valid route on
# either stack ends the trial. Blocked ICMP or an unavailable IP echo service
# must never tear down an established data session.
pdp_fallback_due() {
    local result now
    [ "$pdp_reason" = trial ] || return 1
    pdp_link
    result=$?
    [ "$result" = 0 ] || pdp_hits=0
    case "$result" in
        0)
            # A lease from the preceding SIM may briefly survive a redial.
            pdp_misses=0
            pdp_hits=$((pdp_hits + 1))
            if [ "$pdp_hits" -ge 2 ]; then
                pdp_reason=established
                pdp_record "$pdp_reason"
            fi
            return 1 ;;
        1) pdp_misses=$((pdp_misses + 1)) ;;
        *) pdp_misses=0; return 1 ;;
    esac
    now=$(pdp_now)
    [ "$pdp_misses" -ge 3 ] && [ $((now - pdp_since)) -ge 60 ] || return 1
    # An old process must not reconnect the previous SIM during a switch.
    local switching
    switching=$(cat /tmp/zx7981pm-sim.pid 2>/dev/null || :)
    [ -z "$switching" ] || [ "$switching" = "$pdp_switch" ] || return 1
    [ "$(uci -q get "qmodem.$modem_config.pdp_type")" = smart ] &&
        [ "$(uci -q get "qmodem.$modem_config.enable_dial")" = 1 ] &&
        [ "$(uci -q get "qmodem.$modem_config.state")" != disabled ] &&
        [ "$(uci -q get qmodem.main.enable_dial)" != 0 ] &&
        [ "$(uci -q get "network.$interface_name.modem_config")" = "$modem_config" ] &&
        [ "$(uci -q get "network.$interface_name.device")" = "$set_modem_netcard" ]
}

pdp_fallback() {
    pdp_type=ip
    pdp_reason=fallback
    pdp_record fallback
    # Stop only our own DHCPv6 client for this session. Keep its options
    # and the user's LAN, RA, firewall and PDP configuration intact.
    if [ "$(uci -q get "network.$interface6_name.modem_config")" = "$modem_config" ]; then
        ifdown "$interface6_name"
    fi
    ifup "$interface_name"
}

# Supervise only our own CM child. Never start a second CM until the previous
# one has exited. On a service stop, forward TERM even while awaiting a lease.
pdp_stop_cm() {
    local left=6
    if [ -n "$cm_pid" ]; then
        kill -TERM "$cm_pid" 2>/dev/null || :
        while [ "$left" -gt 0 ] && kill -0 "$cm_pid" 2>/dev/null; do
            sleep 1
            left=$((left - 1))
        done
        if kill -0 "$cm_pid" 2>/dev/null; then
            kill -KILL "$cm_pid" 2>/dev/null || :
        fi
        wait "$cm_pid" 2>/dev/null || :
        cm_pid=
    fi
}

pdp_run_cm() {
    local cm_pid=""
    trap 'trap "" TERM INT; pdp_stop_cm; exit 0' TERM INT
    while :; do
        case "$pdp_type" in
            ip) "$cm_bin" -4 "$@" & ;;
            ipv6) "$cm_bin" -6 "$@" & ;;
            *) "$cm_bin" -4 -6 "$@" & ;;
        esac
        cm_pid=$!
        while [ "$pdp_reason" = trial ] && kill -0 "$cm_pid" 2>/dev/null; do
            sleep 5
            if pdp_fallback_due; then
                pdp_stop_cm
                pdp_fallback
                break
            fi
        done
        [ -n "$cm_pid" ] || continue
        wait "$cm_pid" || :
        cm_pid=
        m_debug "quectel-CM exited, retrying dial"
        sleep 5
        if pdp_fallback_due; then pdp_fallback; fi
    done
}
