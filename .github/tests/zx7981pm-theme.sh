#!/bin/sh
# Run the first-boot scripts against isolated theme directories and a stub UCI.
set -eu
src=package/fcm/luci-theme-fanchmwrt/root/etc/uci-defaults/29_luci-theme-fanchmwrt
test -x "$src"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/www/luci-static"
for id in bootstrap bootstrap-light bootstrap-dark material openwrt2020 fanchmwrt custom; do
	mkdir "$work/www/luci-static/$id"
done
sed 's|/www|$work/www|g' "$src" > "$work/install"
uci() {
	[ "$1" != "-q" ] || shift
	case "$1" in
		get) cat "$work/$2" 2>/dev/null || : ;;
		set) echo "${2#*=}" > "$work/${2%%=*}" ;;
		commit) : ;;
		*) exit 1 ;;
	esac
}
check() {
	uci set "luci.main.mediaurlbase=/luci-static/$1"
	( . "$work/install" )
	test "$(uci get luci.main.mediaurlbase)" = "/luci-static/$2"
}
check bootstrap fanchmwrt
test "$(uci get luci.themes.Material)" = /luci-static/material
test "$(uci get luci.themes.OpenWrt2020)" = /luci-static/openwrt2020
for id in bootstrap bootstrap-light bootstrap-dark material openwrt2020 fanchmwrt custom; do check "$id" "$id"; done
check removed fanchmwrt
rm "$work/luci.themes.FanchmWrt"
check custom custom
for mode in 0 1 invalid; do
	uci set "fwx.global.theme_mode=$mode"
	( . ./package/fcm/fwxd/files/uci-defaults/100_fwx )
	[ "$mode" != invalid ] || mode=1
	test "$(uci get fwx.global.theme_mode)" = "$mode"
done
echo 'Theme defaults, saved selections and missing themes OK'
