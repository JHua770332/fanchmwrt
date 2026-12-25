#!/usr/bin/env bash
# Run once from a fresh OpenWrt tree after feeds install -a, before make defconfig.
set -euo pipefail
test -d package/feeds/packages
test -s feeds/luci/luci.mk
dest=package/zx-passwall2
mkdir "$dest"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fetch() {
    local target=$1 sha=$2 url=$3
    curl --proto '=https' --proto-redir '=https' --retry 4 --retry-all-errors \
        --connect-timeout 15 --max-time 180 -fsSL -o "$target" "$url"
    printf '%s  %s\n' "$sha" "$target" | sha256sum -c -
}
fetch "$tmp/app.tar.gz" 39e17bd34ae088b7574b36323eecdd48223938a026331ec2305c0517565658c6 \
    https://codeload.github.com/Openwrt-Passwall/openwrt-passwall2/tar.gz/0cfefe0a2a62ed9aba0215b2e087580810db3e20
fetch "$tmp/packages.tar.gz" 60ac8de093e3dbcce09bfcefe11dc6fa35b4d08f53ea24746fe53b11a3d08a08 \
    https://codeload.github.com/Openwrt-Passwall/openwrt-passwall-packages/tar.gz/2aa6a1db882bc0d3d00d2a74d39c343b4dbcebbe
tar -xzf "$tmp/app.tar.gz" -C "$tmp" --strip-components=1
tar -xzf "$tmp/packages.tar.gz" -C "$tmp" --strip-components=1
# Only the selected packages enter the build. Never overwrite feed sources.
for name in luci-app-passwall2 v2ray-geodata tcping geoview xray-core chinadns-ng; do
    for link in package/feeds/*/"$name"; do
        if [[ -L "$link" ]]; then unlink "$link"; fi
    done
done
cp -R "$tmp/luci-app-passwall2" "$tmp/v2ray-geodata" "$tmp/tcping" "$dest/"
default="$dest/luci-app-passwall2/root/usr/share/passwall2/0_default_config"
grep -Fq "option enabled '0'" "$default"
grep -Fq "option remote_dns_query_strategy 'UseIPv4'" "$default"
grep -Fq "option ipv6_tproxy '0'" "$default"
# Vendor only the pinned tcping source for this build. Its upstream Makefile
# otherwise discards the target's CFLAGS and uses -Werror unconditionally.
fetch "$tmp/tcping.tar.gz" 7f7307fb8aba6d7b9811f6cc48fec878a077d777d4e4fcb2e72bdc8d3c1ffb6e \
    https://codeload.github.com/Lienol/tcping/tar.gz/db9101834732dac9aaa59dbb7fb9c74612dbf723
mkdir "$dest/tcping/src"
tar -xzf "$tmp/tcping.tar.gz" -C "$dest/tcping/src" --strip-components=1
sed '/^PKG_SOURCE/d; /^PKG_MIRROR_HASH/d' "$tmp/tcping/Makefile" > "$dest/tcping/Makefile"
sed '/^CFLAGS=/d; /^LDFLAGS=/d' "$dest/tcping/src/Makefile" > "$tmp/tcping-make"
mv "$tmp/tcping-make" "$dest/tcping/src/Makefile"

# Pre-fetch the same data files that the upstream v2ray-geodata recipe verifies.
mkdir -p dl
fetch dl/geoip.dat.202612170015 ccffaf79d3d76e0474ebdf5c9abc33cd6912f68a22898abddf32c8c063f0eeef \
    https://github.com/Loyalsoldier/geoip/releases/download/202612170015/geoip.dat
fetch dl/geosite.dat.202612212203 a5cb3b92ad037a8dd2c7e92e6e73ee108113df53a31ef40dd1fbe4dacb84c376 \
    https://github.com/Loyalsoldier/v2ray-rules-dat/releases/download/202612212203/geosite.dat

# Use upstream static arm64 releases. Xray requires a newer Go than the pinned feed.
fetch "$tmp/xray.zip" 8285bb6947cd549abdee391ec022860bdf1230a410b4fc57bd2ecbedbe9c4bd6 \
    https://github.com/XTLS/Xray-core/releases/download/v26.12.22/Xray-linux-arm64-v8a.zip
unzip -p "$tmp/xray.zip" xray > "$tmp/xray"
fetch "$tmp/geoview-bin" 636d56a401e33d64ceb17c8f4f6116a9174b3fef0b5f2087c99d840a4f8a2090 \
    https://github.com/snowie2000/geoview/releases/download/0.2.9/geoview-linux-arm64
fetch "$tmp/chinadns-ng-bin" 42ddd494200ec6d88b35902927688d316bc23e06e6c08d9e01eb2412196ab845 \
    'https://github.com/zfl9/chinadns-ng/releases/download/2025.08.09/chinadns-ng+wolfssl_noasm@aarch64-linux-musl@generic+v8a@fast+lto'

binary_package() {
    local package=$1 version=$2 license=$3 bin=$4 src=$5
    file -b "$tmp/$src" | grep -Eq '^ELF 64-bit LSB .*ARM aarch64.*statically linked'
    mkdir -p "$dest/$package/files"
    cp "$tmp/$src" "$dest/$package/files/$bin"
    cat > "$dest/$package/Makefile" <<EOF
include \$(TOPDIR)/rules.mk
PKG_NAME:=$package
PKG_VERSION:=$version
PKG_RELEASE:=1
PKG_LICENSE:=$license
include \$(INCLUDE_DIR)/package.mk
RSTRIP:=:

define Package/$package
  SECTION:=net
  CATEGORY:=Network
  TITLE:=$package (upstream arm64)
  DEPENDS:=@aarch64 +ca-bundle
endef

define Build/Compile
endef

define Package/$package/install
	\$(INSTALL_DIR) \$(1)/usr/bin
	\$(INSTALL_BIN) ./files/$bin \$(1)/usr/bin/$bin
endef

\$(eval \$(call BuildPackage,$package))
EOF
}
binary_package xray-core 26.12.22 MPL-2.0 xray xray
binary_package geoview 0.2.9 Apache-2.0 geoview geoview-bin
binary_package chinadns-ng 2025.08.09 AGPL-3.0-only chinadns-ng chinadns-ng-bin
