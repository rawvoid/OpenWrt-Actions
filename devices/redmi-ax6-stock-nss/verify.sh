#!/usr/bin/env bash
# Fail-Fast .config verification script for devices/redmi-ax6-stock-nss.
# Usage: ./verify.sh [path/to/.config]

set -euo pipefail

CONFIG_FILE="${1:-.config}"

if [ ! -f "$CONFIG_FILE" ]; then
  echo "ERROR: Config file not found: $CONFIG_FILE" >&2
  exit 1
fi

failures=0

pass() {
  printf '  [PASS] %s\n' "$1"
}

fail() {
  printf '  [FAIL] %s\n' "$1" >&2
  failures=$((failures + 1))
}

require_cfg() {
  local sym="$1"
  if grep -qxF "${sym}=y" "$CONFIG_FILE"; then
    pass "${sym}=y"
  else
    fail "Missing required symbol: ${sym}=y"
  fi
}

forbid_cfg() {
  local sym="$1"
  if grep -qxF "${sym}=y" "$CONFIG_FILE"; then
    fail "Forbidden symbol enabled: ${sym}=y"
  else
    pass "Not enabled: ${sym}"
  fi
}

echo "=== Verifying redmi-ax6-stock-nss configuration: $CONFIG_FILE ==="

# 1. Target platform & stock layout safety guard
require_cfg "CONFIG_TARGET_qualcommax"
require_cfg "CONFIG_TARGET_qualcommax_ipq807x"
require_cfg "CONFIG_TARGET_qualcommax_ipq807x_DEVICE_redmi_ax6-stock"
require_cfg "CONFIG_TARGET_ROOTFS_SQUASHFS"
if grep -qxF "CONFIG_TARGET_SQUASHFS_BLOCK_SIZE=1024" "$CONFIG_FILE"; then
  pass "CONFIG_TARGET_SQUASHFS_BLOCK_SIZE=1024"
else
  fail "Missing required setting: CONFIG_TARGET_SQUASHFS_BLOCK_SIZE=1024"
fi
forbid_cfg "CONFIG_TARGET_qualcommax_ipq807x_DEVICE_redmi_ax6"

# 2. Compiler options & ARMv8 Cortex-A53 optimization flags
require_cfg "CONFIG_DEVEL"
require_cfg "CONFIG_TARGET_OPTIONS"
require_cfg "CONFIG_CCACHE"

opt_line="$(grep -E '^CONFIG_TARGET_OPTIMIZATION=' "$CONFIG_FILE" || true)"
if [ -z "$opt_line" ]; then
  fail "Missing CONFIG_TARGET_OPTIMIZATION"
else
  if grep -q -- '-mcpu=cortex-a53+crc+crypto' <<< "$opt_line"; then
    pass "CONFIG_TARGET_OPTIMIZATION includes -mcpu=cortex-a53+crc+crypto"
  else
    fail "CONFIG_TARGET_OPTIMIZATION missing -mcpu=cortex-a53+crc+crypto: $opt_line"
  fi
  if grep -q -- '-Os' <<< "$opt_line"; then
    pass "CONFIG_TARGET_OPTIMIZATION uses compact -Os for stock NAND"
  else
    fail "CONFIG_TARGET_OPTIMIZATION missing -Os: $opt_line"
  fi
  if grep -Eq '(-O3|-march=silvermont|-mavx)' <<< "$opt_line"; then
    fail "CONFIG_TARGET_OPTIMIZATION contains unsupported/disallowed flag: $opt_line"
  else
    pass "CONFIG_TARGET_OPTIMIZATION avoids -O3/x86 flags"
  fi
fi

# 3. NSS 512 MiB memory profile & Wi-Fi NSS offload guards (prevent 1GB OOM on AX6)
require_cfg "CONFIG_NSS_MEM_PROFILE_MEDIUM"
forbid_cfg "CONFIG_NSS_MEM_PROFILE_HIGH"
forbid_cfg "CONFIG_NSS_MEM_PROFILE_LOW"
require_cfg "CONFIG_ATH11K_NSS_SUPPORT"
require_cfg "CONFIG_ATH11K_MEM_PROFILE_512M"
forbid_cfg "CONFIG_ATH11K_MEM_PROFILE_1G"
forbid_cfg "CONFIG_FEED_nss_packages"
forbid_cfg "CONFIG_FEED_sqm_scripts_nss"
forbid_cfg "CONFIG_FEED_video"
forbid_cfg "CONFIG_FEED_vantage"
forbid_cfg "CONFIG_FEED_nimbus"

# 4. Required NSS drivers, Wi-Fi 6, primary router plugins & utilities
required_packages=(
  nss-firmware-ipq807x
  kmod-qca-nss-dp
  kmod-qca-nss-drv
  kmod-qca-nss-ecm
  kmod-qca-nss-drv-bridge-mgr
  kmod-qca-nss-drv-vlan-mgr
  kmod-qca-nss-drv-pppoe
  kmod-qca-nss-drv-qdisc
  kmod-qca-nss-drv-igs
  kmod-qca-nss-crypto
  kmod-ath11k-ahb
  ath11k-firmware-ipq8074
  ipq-wifi-redmi_ax6
  wpad-openssl
  uboot-envtools
  autocore
  luci-app-cpufreq
  luci-i18n-cpufreq-zh-cn
  kmod-tcp-bbr
  nftables-json
  kmod-nft-fib
  kmod-nft-tproxy
  kmod-nft-socket
  kmod-nft-queue
  kmod-inet-diag
  kmod-netlink-diag
  kmod-tun
  kmod-dummy
  ppp
  ppp-mod-pppoe
  luci-proto-ppp
  odhcp6c
  odhcpd-ipv6only
  luci-proto-ipv6
  luci-app-upnp
  luci-i18n-upnp-zh-cn
  miniupnpd-nftables
  luci-app-ddns
  luci-i18n-ddns-zh-cn
  ddns-scripts
  ddns-scripts-aliyun
  ddns-scripts-cloudflare
  openssl-util
  luci-app-wol
  luci-i18n-wol-zh-cn
  luci-app-vlmcsd
  luci-i18n-vlmcsd-zh-cn
  luci-proto-wireguard
  wireguard-tools
  kmod-wireguard
  luci-app-zerotier
  luci-i18n-zerotier-zh-cn
  nimbus
  luci-app-nimbus
  luci-i18n-nimbus-zh-cn
  luci
  luci-ssl-openssl
  luci-theme-bootstrap
  luci-theme-vantage
  luci-i18n-vantage-theme-zh-cn
  luci-app-vantage
  luci-i18n-vantage-zh-cn
  luci-app-vantage-traffic
  luci-i18n-vantage-traffic-zh-cn
  luci-i18n-base-zh-cn
  luci-i18n-firewall-zh-cn
  luci-i18n-package-manager-zh-cn
  openssh-sftp-server
  curl
  ca-bundle
  htop
  iperf3
  tcpdump-mini
  ip-full
  vim
)

require_cfg "CONFIG_LUCI_LANG_zh_Hans"

for pkg in "${required_packages[@]}"; do
  require_cfg "CONFIG_PACKAGE_${pkg}"
done

# 5. Forbidden stripped defaults, unused hardware drivers, legacy Lua LuCI & conflicting packages
forbidden_symbols=(
  CONFIG_PACKAGE_default-settings-chn
  CONFIG_PACKAGE_default-settings
  CONFIG_TARGET_ROOTFS_INITRAMFS
  CONFIG_PACKAGE_automount
  CONFIG_PACKAGE_block-mount
  CONFIG_PACKAGE_losetup
  CONFIG_PACKAGE_e2fsprogs
  CONFIG_PACKAGE_f2fs-tools
  CONFIG_PACKAGE_kmod-fs-ext4
  CONFIG_PACKAGE_kmod-fs-f2fs
  CONFIG_PACKAGE_kmod-usb3
  CONFIG_PACKAGE_kmod-usb-dwc3
  CONFIG_PACKAGE_kmod-usb-dwc3-qcom
  CONFIG_PACKAGE_kmod-ath11k-pci
  CONFIG_PACKAGE_kmod-phy-aquantia
  CONFIG_PACKAGE_miniupnpd-iptables
  CONFIG_PACKAGE_iptables-zz-legacy
  CONFIG_PACKAGE_nftables-nojson
  CONFIG_PACKAGE_luci-compat
  CONFIG_PACKAGE_luci-lua-runtime
  CONFIG_PACKAGE_ip-tiny
  CONFIG_PACKAGE_sing-box
  CONFIG_PACKAGE_sing-box-tiny
)

for sym in "${forbidden_symbols[@]}"; do
  forbid_cfg "$sym"
done

echo "=== Verification finished with ${failures} failure(s) ==="
if [ "$failures" -gt 0 ]; then
  exit 1
fi
