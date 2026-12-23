#!/usr/bin/env bash
# Fail-Fast .config verification script for devices/n3160-i210.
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

require_cfg_exact() {
  local line="$1"
  if grep -qxF "$line" "$CONFIG_FILE"; then
    pass "$line"
  else
    fail "Missing required setting: $line"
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

forbid_cfg_regex() {
  local label="$1"
  local pattern="$2"
  local matches
  matches="$(grep -E "$pattern" "$CONFIG_FILE" || true)"
  if [ -n "$matches" ]; then
    fail "Forbidden pattern matched (${label}): $(printf '%s' "$matches" | tr '\n' ' ')"
  else
    pass "No forbidden ${label} symbols enabled"
  fi
}

echo "=== Verifying n3160-i210 configuration: $CONFIG_FILE ==="

# 1. Target & image format
require_cfg "CONFIG_TARGET_x86_64"
require_cfg "CONFIG_TARGET_x86_64_DEVICE_generic"
require_cfg "CONFIG_TARGET_ROOTFS_SQUASHFS"
require_cfg "CONFIG_GRUB_IMAGES"
require_cfg "CONFIG_GRUB_EFI_IMAGES"
require_cfg_exact 'CONFIG_GRUB_TIMEOUT="3"'
require_cfg_exact "CONFIG_TARGET_ROOTFS_PARTSIZE=1024"

# 2. Compiler options (keep upstream x86/64 defaults + ccache)
require_cfg "CONFIG_DEVEL"
require_cfg "CONFIG_CCACHE"
forbid_cfg "CONFIG_TARGET_OPTIONS"
forbid_cfg "CONFIG_FEED_video"
forbid_cfg "CONFIG_FEED_vantage"
forbid_cfg "CONFIG_FEED_nimbus"
require_cfg "CONFIG_LUCI_LANG_zh_Hans"

# 3. Required hardware drivers, kernel modules & packages
required_packages=(
  kmod-igb
  kmod-itco-wdt
  intel-microcode
  kmod-hwmon-coretemp
  lm-sensors
  pciutils
  ethtool-full
  kmod-crypto-gcm
  kmod-crypto-sha256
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
  miniupnpd-nftables
  luci
  luci-ssl-openssl
  luci-app-wol
  luci-app-vlmcsd
  luci-app-upnp
  luci-app-ddns
  ddns-scripts
  ddns-scripts-aliyun
  ddns-scripts-cloudflare
  bind-host
  openssl-util
  luci-proto-wireguard
  wireguard-tools
  kmod-wireguard
  luci-app-zerotier
  nimbus
  luci-app-nimbus
  luci-i18n-nimbus-zh-cn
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
  luci-i18n-wol-zh-cn
  luci-i18n-vlmcsd-zh-cn
  luci-i18n-upnp-zh-cn
  luci-i18n-ddns-zh-cn
  luci-i18n-zerotier-zh-cn
  htop
  btop
  vim-full
  openssh-sftp-server
  curl
  ca-bundle
  ip-full
  tcpdump-mini
  iperf3
  mtr-nojson
  bind-dig
  smartmontools
  lsblk
  blkid
  parted
  e2fsprogs
  block-mount
  jq
  python3
)

for pkg in "${required_packages[@]}"; do
  require_cfg "CONFIG_PACKAGE_${pkg}"
done

# 4. Forbidden wireless stack, legacy Lua LuCI, conflicting packages & stripped x86 defaults
forbid_cfg_regex "wireless/Wi-Fi" \
  '^CONFIG_PACKAGE_(kmod-mac80211|kmod-cfg80211|wireless-regdb|iw|iw-full|iwinfo|wpad.*|hostapd.*|wpa-supplicant.*)=y$'

forbidden_symbols=(
  CONFIG_PACKAGE_default-settings-chn
  CONFIG_PACKAGE_default-settings
  CONFIG_PACKAGE_luci-compat
  CONFIG_PACKAGE_luci-lua-runtime
  CONFIG_PACKAGE_ethtool
  CONFIG_PACKAGE_vim
  CONFIG_PACKAGE_ip-tiny
  CONFIG_PACKAGE_miniupnpd-iptables
  CONFIG_PACKAGE_iptables-zz-legacy
  CONFIG_PACKAGE_nftables-nojson
  CONFIG_PACKAGE_automount
  CONFIG_PACKAGE_kmod-drm-i915
  CONFIG_PACKAGE_i915-firmware-dmc
  CONFIG_TARGET_ROOTFS_EXT4FS
  CONFIG_TARGET_ROOTFS_TARGZ
  CONFIG_PACKAGE_kmod-e1000
  CONFIG_PACKAGE_kmod-e1000e
  CONFIG_PACKAGE_kmod-igc
  CONFIG_PACKAGE_kmod-ixgbe
  CONFIG_PACKAGE_kmod-i40e
  CONFIG_PACKAGE_kmod-r8125
  CONFIG_PACKAGE_kmod-r8126
  CONFIG_PACKAGE_kmod-r8168
  CONFIG_PACKAGE_kmod-vmxnet3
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
