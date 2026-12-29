#!/bin/bash
#============================================================================================
# diy-part2.sh —— feeds install 之后执行：系统侧定制 + 源码级补丁
#   用法: config/diy-part2.sh <分支> <默认IP> <是否用 ccache:true/false>
#============================================================================================
set -euo pipefail

BRANCH="${1:-immortalwrt_master}"
OPENWRT_IP="${2:-192.168.1.1}"
USE_CCACHE="${3:-true}"

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${SELF_DIR}/upstream.conf"

log() { echo -e "[diy-part2] $*"; }
plugin_enabled() { [[ " ${PLUGIN_BRANCHES} " == *" $1 "* ]]; }

[[ -f "Makefile" && -d "package" ]] || { echo "::error::当前目录不是 OpenWrt 源码根目录"; exit 1; }

#-------------------------------------------------- 默认 IP
default_ip="192.168.1.1"
ip_regex="^((25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)\.){3}(25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)$"
if [[ -n "${OPENWRT_IP}" && "${OPENWRT_IP}" != "${default_ip}" && "${OPENWRT_IP}" =~ ${ip_regex} ]]; then
    log "默认 IP 改为 ${OPENWRT_IP}"
    sed -i "/lan) ipad=\${ipaddr:-/s/\${ipaddr:-\"[^\"]*\"}/\${ipaddr:-\"${OPENWRT_IP}\"}/" package/base-files/*/bin/config_generate || true
fi

#-------------------------------------------------- root 默认密码 password
sed -i 's/root:::0:99999:7:::/root:$1$V4UetPzk$CYXluq4wUazHjmCDBCqXF.::0:99999:7:::/g' package/base-files/files/etc/shadow

#-------------------------------------------------- 发行信息（跟随上游分支，不再写死 immortalwrt）
SRC_REPO="${REPO_URL:-}"
SRC_NAME="${REPO_NAME:-}"
SRC_BRANCH="${REPO_BRANCH:-}"
[[ -z "${SRC_NAME}" ]] && SRC_NAME="${BRANCH%_*}"
[[ -z "${SRC_BRANCH}" ]] && SRC_BRANCH="${BRANCH##*_}"
case "${SRC_NAME}" in
    openwrt)   [[ -z "${SRC_REPO}" ]] && SRC_REPO="https://github.com/openwrt/openwrt" ;;
    immortalwrt) [[ -z "${SRC_REPO}" ]] && SRC_REPO="https://github.com/immortalwrt/immortalwrt" ;;
    lede)      [[ -z "${SRC_REPO}" ]] && SRC_REPO="https://github.com/coolsnowwolf/lede" ;;
esac
sed -i "s|DISTRIB_REVISION='.*'|DISTRIB_REVISION='R$(date +%Y.%m.%d)'|g" package/base-files/files/etc/openwrt_release
{
    echo "DISTRIB_SOURCEREPO='${SRC_REPO#https://}'"
    echo "DISTRIB_SOURCECODE='${SRC_NAME}'"
    echo "DISTRIB_SOURCEBRANCH='${SRC_BRANCH}'"
    echo "DISTRIB_CUSTOMLAYER='amlogic-thin-build'"
} >> package/base-files/files/etc/openwrt_release

#-------------------------------------------------- ccache
sed -i '/CONFIG_DEVEL/d' .config
sed -i '/CONFIG_CCACHE/d' .config
if [[ "${USE_CCACHE}" == "true" ]]; then
    {
        echo "CONFIG_DEVEL=y"
        echo "CONFIG_CCACHE=y"
        echo 'CONFIG_CCACHE_DIR="$(TOPDIR)/.ccache"'
    } >> .config
else
    {
        echo '# CONFIG_DEVEL is not set'
        echo '# CONFIG_CCACHE is not set'
        echo 'CONFIG_CCACHE_DIR=""'
    } >> .config
fi

#-------------------------------------------------- luci-app-amlogic（ophub 的 Amlogic 服务面板）
rm -rf package/luci-app-amlogic
if ! git clone -q -b main https://github.com/ophub/luci-app-amlogic.git package/luci-app-amlogic; then
    echo "::error::ophub/luci-app-amlogic 拉取失败（系统 > Amlogic 服务 依赖它）"
    exit 1
fi
log "luci-app-amlogic ✔"

#-------------------------------------------------- OpenVPN 界面补丁：去掉编不了的 +kmod-tun，必要时从 immortalwrt/luci 取源码
fix_luci_openvpn() {
    local mk=""
    for cand in \
        "package/feeds/luci/luci-app-openvpn-server/Makefile" \
        "feeds/luci/applications/luci-app-openvpn-server/Makefile" ; do
        [[ -f "${cand}" ]] && { mk="${cand}"; break; }
    done

    if [[ -z "${mk}" ]]; then
        log "feeds 里没有 luci-app-openvpn-server，改从 immortalwrt/luci 取源码放进 package/"
        local tmp; tmp="$(mktemp -d)"
        if ! git clone -q --depth 1 --filter=blob:none --sparse https://github.com/immortalwrt/luci.git "${tmp}/luci"; then
            rm -rf "${tmp}"; echo "::error::immortalwrt/luci 拉取失败，OpenVPN 界面无法编入"; exit 1
        fi
        git -C "${tmp}/luci" sparse-checkout set applications/luci-app-openvpn-server >/dev/null 2>&1 || true
        [[ -d "${tmp}/luci/applications/luci-app-openvpn-server" ]] || {
            rm -rf "${tmp}"; echo "::error::immortalwrt/luci 里找不到 luci-app-openvpn-server"; exit 1; }
        rm -rf package/luci-app-openvpn-server
        cp -rf "${tmp}/luci/applications/luci-app-openvpn-server" package/
        rm -rf "${tmp}"
        # 脱离 feeds 目录后 luci.mk 的相对路径要改成 feeds 里的
        sed -i 's|include ../../luci.mk|include $(TOPDIR)/feeds/luci/luci.mk|' package/luci-app-openvpn-server/Makefile
        mk="package/luci-app-openvpn-server/Makefile"
    fi

    # 本构建用上游预编译内核，kmod-tun 编不出来；去掉硬依赖，tun 由内核侧提供
    if grep -q '+kmod-tun' "${mk}"; then
        sed -i 's/+kmod-tun[[:space:]]*//g' "${mk}"
        log "已去掉 luci-app-openvpn-server 的 +kmod-tun 依赖（${mk}）"
    fi
    grep -q 'luci-compat' "${mk}" || sed -i 's|^LUCI_DEPENDS:=|LUCI_DEPENDS:=+luci-compat |' "${mk}"
    log "luci-app-openvpn-server ✔ ($(grep -m1 'LUCI_DEPENDS' "${mk}"))"
}
if plugin_enabled "${BRANCH}"; then
    fix_luci_openvpn
else
    log "分支 ${BRANCH} 不在 PLUGIN_BRANCHES，跳过 OpenVPN 界面补丁"
fi

#-------------------------------------------------- Docker（关 iptables、不建 docker0，规避 ophub 的 LAN 互访坑）
if plugin_enabled "${BRANCH}"; then
    {
        echo "CONFIG_PACKAGE_dockerd=y"
        echo "CONFIG_PACKAGE_luci-app-dockerman=y"
    } >> .config

    mkdir -p files/etc/docker
    cat > files/etc/docker/daemon.json <<'EOF'
{
  "iptables": false,
  "ip6tables": false,
  "bridge": "none"
}
EOF
    cat >> files/etc/sysctl.conf <<'EOF'
net.bridge.bridge-nf-call-iptables=0
net.bridge.bridge-nf-call-ip6tables=0
EOF
    log "docker/dockerman 配置 ✔"
fi

log "系统侧定制完成"
