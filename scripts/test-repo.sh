#!/usr/bin/env bash
# Repository integrity, linting, workflow sync, and verify.sh unit tests.
# Can be run locally and in GitHub Actions without cloning OpenWrt sources.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

failures=0

log_section() {
  printf '\n==> %s\n' "$1"
}

pass() {
  printf '  [PASS] %s\n' "$1"
}

fail() {
  printf '  [FAIL] %s\n' "$1" >&2
  failures=$((failures + 1))
}

require_tool() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "ERROR: Required tool not found in PATH: $1" >&2
    exit 1
  fi
}

require_tool sh
require_tool bash
require_tool shellcheck
require_tool python3
require_tool curl

# 1. Check LF line endings across all repository files (respecting .gitignore when inside a git repo)
log_section "Checking LF line endings"
crlf_files="$(python3 - <<'PY'
import pathlib, subprocess

files = []
if pathlib.Path(".git").exists():
    out = subprocess.check_output(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
        stderr=subprocess.DEVNULL,
    )
    files = [pathlib.Path(p.decode("utf-8")) for p in out.split(b"\0") if p]
else:
    files = [p for p in pathlib.Path(".").rglob("*") if ".git" not in p.parts]

bad = []
for p in sorted(set(files)):
    if not p.is_file():
        continue
    data = p.read_bytes()
    if b"\r" in data:
        bad.append(str(p))
print("\n".join(bad))
PY
)"
if [ -n "$crlf_files" ]; then
  fail "Files containing CR/CRLF line endings: $(printf '%s' "$crlf_files" | tr '\n' ' ')"
else
  pass "All files use LF line endings"
fi

# 2. Check executable permissions on scripts and target boot scripts
log_section "Checking executable permissions"
exec_targets=()
while IFS= read -r f; do
  exec_targets+=("$f")
done < <(
  find scripts devices common -type f \( \
    -path 'scripts/*.sh' -o \
    -path 'scripts/*.py' -o \
    -path 'devices/*/verify.sh' -o \
    -path 'devices/*/pre-defconfig.sh' -o \
    -path 'common/files/etc/uci-defaults/*' -o \
    -path 'common/files/etc/init.d/*' -o \
    -path 'common/files/usr/sbin/*' -o \
    -path 'devices/*/files/etc/uci-defaults/*' -o \
    -path 'devices/*/files/etc/init.d/*' -o \
    -path 'devices/*/files/usr/sbin/*' -o \
    -path 'devices/*/files/etc/rc.local' \
  \) | sort
)

for f in "${exec_targets[@]}"; do
  if [ -x "$f" ]; then
    pass "Executable (+x): $f"
  else
    fail "Missing +x permission: $f"
  fi
done

# 3. Ensure no legacy opkg references exist in common or apk-based device scripts
log_section "Checking apk-clean uci-defaults (no opkg)"
if [ -d common/files/etc/uci-defaults ]; then
  while IFS= read -r f; do
    if grep -Eiq '\bopkg\b' "$f"; then
      fail "Forbidden 'opkg' reference in $f"
    else
      pass "No 'opkg' in $f"
    fi
  done < <(find common/files/etc/uci-defaults -type f | sort)
fi

for dev_dir in devices/*; do
  [ -d "$dev_dir" ] || continue
  if [ -f "${dev_dir}/device.env" ]; then
    pkg_mgr="$(
      # shellcheck disable=SC1091
      source "${dev_dir}/device.env"
      printf '%s' "${PKG_MANAGER:-apk}"
    )"
    if [ "$pkg_mgr" = "apk" ] && [ -d "${dev_dir}/files/etc/uci-defaults" ]; then
      while IFS= read -r f; do
        if grep -Eiq '\bopkg\b' "$f"; then
          fail "Forbidden 'opkg' reference in apk-based device script: $f"
        else
          pass "No 'opkg' in $f"
        fi
      done < <(find "${dev_dir}/files/etc/uci-defaults" -type f | sort)
    fi
  fi
done

# 4. Basic secret leak guard scan
log_section "Running secret-leak guard scan"
secret_hits="$(python3 - <<'PY'
import pathlib, re

patterns = [
    re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----"),
    re.compile(r"(?i)(pppoe_pass|api_key|api_secret|access_key_secret|zerotier_network_id)\s*=\s*['\"]?[A-Za-z0-9_/+=-]{6,}"),
]
hits = []
for p in sorted(pathlib.Path(".").rglob("*")):
    if not p.is_file() or ".git" in p.parts:
        continue
    if p == pathlib.Path("scripts/test-repo.sh"):
        continue
    try:
        text = p.read_text(encoding="utf-8")
    except UnicodeDecodeError:
        continue
    for idx, line in enumerate(text.splitlines(), 1):
        for pat in patterns:
            if pat.search(line):
                hits.append(f"{p}:{idx}")
print("\n".join(hits))
PY
)"
if [ -n "$secret_hits" ]; then
  fail "Potential hardcoded secret detected at: $(printf '%s' "$secret_hits" | tr '\n' ' ')"
else
  pass "No private keys or hardcoded credentials found"
fi

# 5. Validate GitHub Actions YAML & sync between devices/ and build.yml options
log_section "Validating workflows and device options sync"
if python3 -c "import yaml" >/dev/null 2>&1; then
  for wf in .github/workflows/*.yml; do
    [ -f "$wf" ] || continue
    if python3 - "$wf" <<'PY'
import sys, yaml
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    yaml.safe_load(fh)
PY
    then
      pass "Valid YAML: $wf"
    else
      fail "Invalid YAML syntax: $wf"
    fi
  done

  if python3 - <<'PY'
import pathlib, sys, yaml

with open(".github/workflows/build.yml", "r", encoding="utf-8") as fh:
    wf = yaml.safe_load(fh)

on_cfg = wf.get("on", wf.get(True, {}))
dev_input = on_cfg["workflow_dispatch"]["inputs"]["device"]
wf_options = sorted(dev_input.get("options", []))
wf_default = dev_input.get("default")
disk_devices = sorted(p.name for p in pathlib.Path("devices").iterdir() if p.is_dir())

if wf_options != disk_devices:
    print(f"Mismatch: build.yml options={wf_options} vs devices/={disk_devices}", file=sys.stderr)
    sys.exit(1)
if wf_default not in wf_options:
    print(f"Default device '{wf_default}' is not in options={wf_options}", file=sys.stderr)
    sys.exit(1)
PY
  then
    pass "build.yml device choices match devices/ directory"
  else
    fail "build.yml device choices are out of sync with devices/"
  fi
else
  fail "PyYAML is required to validate .github/workflows/*.yml"
fi

# 6. Validate each device profile metadata
log_section "Validating device profiles"
for dev_dir in devices/*; do
  [ -d "$dev_dir" ] || continue
  dev_name="$(basename "$dev_dir")"

  if [ ! -f "${dev_dir}/device.env" ]; then
    fail "Missing ${dev_dir}/device.env"
    continue
  fi
  if [ ! -f "${dev_dir}/seed.config" ]; then
    fail "Missing ${dev_dir}/seed.config"
  fi

  if (
    set -euo pipefail
    # shellcheck disable=SC1091
    source "${dev_dir}/device.env"
    [ "${DEVICE_NAME:-}" = "$dev_name" ]
    [ -n "${UPSTREAM_FLAVOR:-}" ]
    [ -n "${UPSTREAM_REPO:-}" ]
    [ -n "${UPSTREAM_REF:-}" ]
    [ -n "${TARGET_DIR:-}" ]
    [ -n "${ARTIFACT_GLOB:-}" ]
    [ -n "${PKG_MANAGER:-}" ]
    if [ -n "${DEFAULT_LAN_IP:-}" ]; then
      ./scripts/configure-lan-ip.sh validate "${DEFAULT_LAN_IP}"
    fi
    ./scripts/install-sing-box.sh validate "${dev_dir}/device.env" >/dev/null
  ); then
    pass "Valid device.env metadata for ${dev_name}"
  else
    fail "Invalid or incomplete device.env in ${dev_dir}"
  fi
done

if ./scripts/manage-feeds.sh validate >/dev/null 2>&1; then
  pass "All external feed definitions in common/feeds/*.env are valid and conflict-free"
else
  fail "Invalid or conflicting external feed definition in common/feeds/*.env"
fi

# 7. Syntax check and ShellCheck for target (POSIX sh) and host (bash) scripts
log_section "Running shell syntax checks and ShellCheck"
while IFS= read -r f; do
  if sh -n "$f" && shellcheck -s sh "$f"; then
    pass "POSIX sh + shellcheck: $f"
  else
    fail "POSIX sh / shellcheck failed: $f"
  fi
done < <(
  find common devices -type f \( \
    -path 'common/files/etc/uci-defaults/*' -o \
    -path 'common/files/etc/init.d/*' -o \
    -path 'common/files/usr/sbin/*' -o \
    -path 'devices/*/files/etc/uci-defaults/*' -o \
    -path 'devices/*/files/etc/init.d/*' -o \
    -path 'devices/*/files/usr/sbin/*' -o \
    -path 'devices/*/files/etc/rc.local' \
  \) | sort
)

while IFS= read -r f; do
  if bash -n "$f" && shellcheck -s bash "$f"; then
    pass "bash + shellcheck: $f"
  else
    fail "bash / shellcheck failed: $f"
  fi
done < <(
  find scripts devices -type f \( \
    -path 'scripts/*.sh' -o \
    -path 'devices/*/verify.sh' -o \
    -path 'devices/*/pre-defconfig.sh' \
  \) | sort
)

while IFS= read -r f; do
  if python3 - "$f" <<'PY'
import ast, pathlib, sys
ast.parse(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"), filename=sys.argv[1])
PY
  then
    pass "python3 syntax: $f"
  else
    fail "python3 syntax failed: $f"
  fi
done < <(find scripts -type f -name '*.py' | sort)

# 8. Unit-test devices/n3160-i210/verify.sh against synthetic fixtures
log_section "Unit-testing devices/n3160-i210/verify.sh"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

cp devices/n3160-i210/seed.config "${tmp_dir}/pass.config"

if devices/n3160-i210/verify.sh "${tmp_dir}/pass.config" >/dev/null 2>&1; then
  pass "verify.sh accepts valid n3160-i210 seed.config"
else
  fail "verify.sh unexpectedly rejected valid n3160-i210 seed.config"
fi

run_negative_fixture() {
  local name="$1"
  local cfg_path="$2"
  if devices/n3160-i210/verify.sh "$cfg_path" >/dev/null 2>&1; then
    fail "verify.sh failed to reject negative fixture: ${name}"
  else
    pass "verify.sh rejected negative fixture: ${name}"
  fi
}

cp "${tmp_dir}/pass.config" "${tmp_dir}/bad_target_opts.config"
printf 'CONFIG_TARGET_OPTIONS=y\n' >> "${tmp_dir}/bad_target_opts.config"
run_negative_fixture "CONFIG_TARGET_OPTIONS=y" "${tmp_dir}/bad_target_opts.config"

sed 's/CONFIG_GRUB_TIMEOUT="3"/CONFIG_GRUB_TIMEOUT="0"/' "${tmp_dir}/pass.config" > "${tmp_dir}/bad_grub_timeout.config"
run_negative_fixture "GRUB_TIMEOUT=0" "${tmp_dir}/bad_grub_timeout.config"

grep -vxF 'CONFIG_GRUB_IMAGES=y' "${tmp_dir}/pass.config" > "${tmp_dir}/missing_legacy_grub.config"
run_negative_fixture "missing CONFIG_GRUB_IMAGES" "${tmp_dir}/missing_legacy_grub.config"

grep -vxF 'CONFIG_LUCI_LANG_zh_Hans=y' "${tmp_dir}/pass.config" > "${tmp_dir}/missing_zh_hans.config"
run_negative_fixture "missing CONFIG_LUCI_LANG_zh_Hans" "${tmp_dir}/missing_zh_hans.config"

grep -vxF 'CONFIG_PACKAGE_luci-theme-vantage=y' "${tmp_dir}/pass.config" > "${tmp_dir}/missing_vantage_theme.config"
run_negative_fixture "missing luci-theme-vantage" "${tmp_dir}/missing_vantage_theme.config"

grep -vxF 'CONFIG_PACKAGE_luci-app-vantage=y' "${tmp_dir}/pass.config" > "${tmp_dir}/missing_vantage_app.config"
run_negative_fixture "missing luci-app-vantage" "${tmp_dir}/missing_vantage_app.config"

grep -vxF 'CONFIG_PACKAGE_luci-app-vantage-traffic=y' "${tmp_dir}/pass.config" > "${tmp_dir}/missing_vantage_traffic.config"
run_negative_fixture "missing luci-app-vantage-traffic" "${tmp_dir}/missing_vantage_traffic.config"

grep -vxF 'CONFIG_PACKAGE_luci-i18n-vantage-traffic-zh-cn=y' "${tmp_dir}/pass.config" > "${tmp_dir}/missing_vantage_traffic_zh_cn.config"
run_negative_fixture "missing luci-i18n-vantage-traffic-zh-cn" "${tmp_dir}/missing_vantage_traffic_zh_cn.config"

for req_sym in \
  "CONFIG_PACKAGE_nimbus=y" \
  "CONFIG_PACKAGE_luci-app-nimbus=y" \
  "CONFIG_PACKAGE_luci-i18n-nimbus-zh-cn=y" \
  "CONFIG_PACKAGE_nftables-json=y" \
  "CONFIG_PACKAGE_kmod-nft-fib=y"; do
  missing_file="${tmp_dir}/missing_${req_sym//=/_}.config"
  grep -vxF "$req_sym" "${tmp_dir}/pass.config" > "$missing_file"
  run_negative_fixture "missing ${req_sym}" "$missing_file"
done

for bad_sym in \
  "CONFIG_FEED_video=y" \
  "CONFIG_FEED_vantage=y" \
  "CONFIG_FEED_nimbus=y" \
  "CONFIG_PACKAGE_default-settings-chn=y" \
  "CONFIG_PACKAGE_default-settings=y" \
  "CONFIG_PACKAGE_kmod-mac80211=y" \
  "CONFIG_PACKAGE_wpad-basic-openssl=y" \
  "CONFIG_PACKAGE_luci-compat=y" \
  "CONFIG_PACKAGE_luci-lua-runtime=y" \
  "CONFIG_PACKAGE_ethtool=y" \
  "CONFIG_PACKAGE_vim=y" \
  "CONFIG_PACKAGE_ip-tiny=y" \
  "CONFIG_PACKAGE_miniupnpd-iptables=y" \
  "CONFIG_PACKAGE_iptables-zz-legacy=y" \
  "CONFIG_PACKAGE_nftables-nojson=y" \
  "CONFIG_TARGET_ROOTFS_EXT4FS=y" \
  "CONFIG_TARGET_ROOTFS_TARGZ=y" \
  "CONFIG_PACKAGE_automount=y" \
  "CONFIG_PACKAGE_kmod-drm-i915=y" \
  "CONFIG_PACKAGE_i915-firmware-dmc=y" \
  "CONFIG_PACKAGE_sing-box=y" \
  "CONFIG_PACKAGE_sing-box-tiny=y"; do
  fixture_file="${tmp_dir}/bad_${bad_sym//=/_}.config"
  cp "${tmp_dir}/pass.config" "$fixture_file"
  printf '%s\n' "$bad_sym" >> "$fixture_file"
  run_negative_fixture "$bad_sym" "$fixture_file"
done

# 8b. Unit-test devices/redmi-ax6-stock/verify.sh against synthetic fixtures
log_section "Unit-testing devices/redmi-ax6-stock/verify.sh"
cp devices/redmi-ax6-stock/seed.config "${tmp_dir}/ax6_pass.config"

if devices/redmi-ax6-stock/verify.sh "${tmp_dir}/ax6_pass.config" >/dev/null 2>&1; then
  pass "verify.sh accepts valid redmi-ax6-stock seed.config"
else
  fail "verify.sh unexpectedly rejected valid redmi-ax6-stock seed.config"
fi

run_ax6_negative_fixture() {
  local script_path="$1"
  local name="$2"
  local cfg_path="$3"
  if "$script_path" "$cfg_path" >/dev/null 2>&1; then
    fail "${script_path} failed to reject negative fixture: ${name}"
  else
    pass "${script_path} rejected negative fixture: ${name}"
  fi
}

sed 's/-Os/-O2/' "${tmp_dir}/ax6_pass.config" > "${tmp_dir}/ax6_bad_opt.config"
run_ax6_negative_fixture devices/redmi-ax6-stock/verify.sh "missing -Os flag" "${tmp_dir}/ax6_bad_opt.config"

sed 's/-mcpu=cortex-a53+crc+crypto/-march=silvermont/' "${tmp_dir}/ax6_pass.config" > "${tmp_dir}/ax6_bad_cpu.config"
run_ax6_negative_fixture devices/redmi-ax6-stock/verify.sh "wrong x86 arch" "${tmp_dir}/ax6_bad_cpu.config"

grep -vxF 'CONFIG_LUCI_LANG_zh_Hans=y' "${tmp_dir}/ax6_pass.config" > "${tmp_dir}/ax6_missing_zh_hans.config"
run_ax6_negative_fixture devices/redmi-ax6-stock/verify.sh "missing CONFIG_LUCI_LANG_zh_Hans" "${tmp_dir}/ax6_missing_zh_hans.config"

grep -vxF 'CONFIG_PACKAGE_luci-theme-vantage=y' "${tmp_dir}/ax6_pass.config" > "${tmp_dir}/ax6_missing_vantage_theme.config"
run_ax6_negative_fixture devices/redmi-ax6-stock/verify.sh "missing luci-theme-vantage" "${tmp_dir}/ax6_missing_vantage_theme.config"

grep -vxF 'CONFIG_PACKAGE_luci-app-vantage=y' "${tmp_dir}/ax6_pass.config" > "${tmp_dir}/ax6_missing_vantage_app.config"
run_ax6_negative_fixture devices/redmi-ax6-stock/verify.sh "missing luci-app-vantage" "${tmp_dir}/ax6_missing_vantage_app.config"

grep -vxF 'CONFIG_PACKAGE_luci-app-vantage-traffic=y' "${tmp_dir}/ax6_pass.config" > "${tmp_dir}/ax6_missing_vantage_traffic.config"
run_ax6_negative_fixture devices/redmi-ax6-stock/verify.sh "missing luci-app-vantage-traffic" "${tmp_dir}/ax6_missing_vantage_traffic.config"

grep -vxF 'CONFIG_PACKAGE_luci-i18n-vantage-traffic-zh-cn=y' "${tmp_dir}/ax6_pass.config" > "${tmp_dir}/ax6_missing_vantage_traffic_zh_cn.config"
run_ax6_negative_fixture devices/redmi-ax6-stock/verify.sh "missing luci-i18n-vantage-traffic-zh-cn" "${tmp_dir}/ax6_missing_vantage_traffic_zh_cn.config"

for req_sym in \
  "CONFIG_PACKAGE_nimbus=y" \
  "CONFIG_PACKAGE_luci-app-nimbus=y" \
  "CONFIG_PACKAGE_luci-i18n-nimbus-zh-cn=y" \
  "CONFIG_PACKAGE_nftables-json=y" \
  "CONFIG_PACKAGE_kmod-nft-fib=y"; do
  missing_file="${tmp_dir}/ax6_missing_${req_sym//=/_}.config"
  grep -vxF "$req_sym" "${tmp_dir}/ax6_pass.config" > "$missing_file"
  run_ax6_negative_fixture devices/redmi-ax6-stock/verify.sh "missing ${req_sym}" "$missing_file"
done

for bad_sym in \
  "CONFIG_FEED_video=y" \
  "CONFIG_FEED_vantage=y" \
  "CONFIG_FEED_nimbus=y" \
  "CONFIG_PACKAGE_default-settings-chn=y" \
  "CONFIG_PACKAGE_default-settings=y" \
  "CONFIG_TARGET_qualcommax_ipq807x_DEVICE_redmi_ax6=y" \
  "CONFIG_TARGET_ROOTFS_INITRAMFS=y" \
  "CONFIG_PACKAGE_luci-compat=y" \
  "CONFIG_PACKAGE_luci-lua-runtime=y" \
  "CONFIG_PACKAGE_miniupnpd-iptables=y" \
  "CONFIG_PACKAGE_iptables-zz-legacy=y" \
  "CONFIG_PACKAGE_nftables-nojson=y" \
  "CONFIG_PACKAGE_ip-tiny=y" \
  "CONFIG_PACKAGE_automount=y" \
  "CONFIG_PACKAGE_block-mount=y" \
  "CONFIG_PACKAGE_losetup=y" \
  "CONFIG_PACKAGE_kmod-usb3=y" \
  "CONFIG_PACKAGE_kmod-phy-aquantia=y" \
  "CONFIG_PACKAGE_sing-box=y" \
  "CONFIG_PACKAGE_sing-box-tiny=y"; do
  fixture_file="${tmp_dir}/ax6_bad_${bad_sym//=/_}.config"
  cp "${tmp_dir}/ax6_pass.config" "$fixture_file"
  printf '%s\n' "$bad_sym" >> "$fixture_file"
  run_ax6_negative_fixture devices/redmi-ax6-stock/verify.sh "$bad_sym" "$fixture_file"
done

# 8c. Unit-test devices/redmi-ax6-stock-nss/verify.sh against synthetic fixtures
log_section "Unit-testing devices/redmi-ax6-stock-nss/verify.sh"
cp devices/redmi-ax6-stock-nss/seed.config "${tmp_dir}/ax6_nss_pass.config"

if devices/redmi-ax6-stock-nss/verify.sh "${tmp_dir}/ax6_nss_pass.config" >/dev/null 2>&1; then
  pass "verify.sh accepts valid redmi-ax6-stock-nss seed.config"
else
  fail "verify.sh unexpectedly rejected valid redmi-ax6-stock-nss seed.config"
fi

grep -vxF 'CONFIG_NSS_MEM_PROFILE_MEDIUM=y' "${tmp_dir}/ax6_nss_pass.config" > "${tmp_dir}/ax6_nss_no_512m.config"
run_ax6_negative_fixture devices/redmi-ax6-stock-nss/verify.sh "missing 512M NSS profile" "${tmp_dir}/ax6_nss_no_512m.config"

grep -vxF 'CONFIG_PACKAGE_kmod-nft-tproxy=y' "${tmp_dir}/ax6_nss_pass.config" > "${tmp_dir}/ax6_nss_no_tproxy.config"
run_ax6_negative_fixture devices/redmi-ax6-stock-nss/verify.sh "missing kmod-nft-tproxy" "${tmp_dir}/ax6_nss_no_tproxy.config"

grep -vxF 'CONFIG_LUCI_LANG_zh_Hans=y' "${tmp_dir}/ax6_nss_pass.config" > "${tmp_dir}/ax6_nss_missing_zh_hans.config"
run_ax6_negative_fixture devices/redmi-ax6-stock-nss/verify.sh "missing CONFIG_LUCI_LANG_zh_Hans" "${tmp_dir}/ax6_nss_missing_zh_hans.config"

grep -vxF 'CONFIG_PACKAGE_luci-theme-vantage=y' "${tmp_dir}/ax6_nss_pass.config" > "${tmp_dir}/ax6_nss_missing_vantage_theme.config"
run_ax6_negative_fixture devices/redmi-ax6-stock-nss/verify.sh "missing luci-theme-vantage" "${tmp_dir}/ax6_nss_missing_vantage_theme.config"

grep -vxF 'CONFIG_PACKAGE_luci-app-vantage=y' "${tmp_dir}/ax6_nss_pass.config" > "${tmp_dir}/ax6_nss_missing_vantage_app.config"
run_ax6_negative_fixture devices/redmi-ax6-stock-nss/verify.sh "missing luci-app-vantage" "${tmp_dir}/ax6_nss_missing_vantage_app.config"

grep -vxF 'CONFIG_PACKAGE_luci-app-vantage-traffic=y' "${tmp_dir}/ax6_nss_pass.config" > "${tmp_dir}/ax6_nss_missing_vantage_traffic.config"
run_ax6_negative_fixture devices/redmi-ax6-stock-nss/verify.sh "missing luci-app-vantage-traffic" "${tmp_dir}/ax6_nss_missing_vantage_traffic.config"

grep -vxF 'CONFIG_PACKAGE_luci-i18n-vantage-traffic-zh-cn=y' "${tmp_dir}/ax6_nss_pass.config" > "${tmp_dir}/ax6_nss_missing_vantage_traffic_zh_cn.config"
run_ax6_negative_fixture devices/redmi-ax6-stock-nss/verify.sh "missing luci-i18n-vantage-traffic-zh-cn" "${tmp_dir}/ax6_nss_missing_vantage_traffic_zh_cn.config"

for req_sym in \
  "CONFIG_PACKAGE_nimbus=y" \
  "CONFIG_PACKAGE_luci-app-nimbus=y" \
  "CONFIG_PACKAGE_luci-i18n-nimbus-zh-cn=y" \
  "CONFIG_PACKAGE_nftables-json=y" \
  "CONFIG_PACKAGE_kmod-nft-fib=y"; do
  missing_file="${tmp_dir}/ax6_nss_missing_${req_sym//=/_}.config"
  grep -vxF "$req_sym" "${tmp_dir}/ax6_nss_pass.config" > "$missing_file"
  run_ax6_negative_fixture devices/redmi-ax6-stock-nss/verify.sh "missing ${req_sym}" "$missing_file"
done

for bad_sym in \
  "CONFIG_TARGET_qualcommax_ipq807x_DEVICE_redmi_ax6=y" \
  "CONFIG_TARGET_ROOTFS_INITRAMFS=y" \
  "CONFIG_NSS_MEM_PROFILE_HIGH=y" \
  "CONFIG_ATH11K_MEM_PROFILE_1G=y" \
  "CONFIG_FEED_nss_packages=y" \
  "CONFIG_FEED_sqm_scripts_nss=y" \
  "CONFIG_FEED_video=y" \
  "CONFIG_FEED_vantage=y" \
  "CONFIG_FEED_nimbus=y" \
  "CONFIG_PACKAGE_default-settings-chn=y" \
  "CONFIG_PACKAGE_default-settings=y" \
  "CONFIG_PACKAGE_automount=y" \
  "CONFIG_PACKAGE_block-mount=y" \
  "CONFIG_PACKAGE_losetup=y" \
  "CONFIG_PACKAGE_e2fsprogs=y" \
  "CONFIG_PACKAGE_f2fs-tools=y" \
  "CONFIG_PACKAGE_kmod-ath11k-pci=y" \
  "CONFIG_PACKAGE_kmod-phy-aquantia=y" \
  "CONFIG_PACKAGE_miniupnpd-iptables=y" \
  "CONFIG_PACKAGE_iptables-zz-legacy=y" \
  "CONFIG_PACKAGE_nftables-nojson=y" \
  "CONFIG_PACKAGE_ip-tiny=y" \
  "CONFIG_PACKAGE_luci-compat=y" \
  "CONFIG_PACKAGE_luci-lua-runtime=y" \
  "CONFIG_PACKAGE_sing-box=y" \
  "CONFIG_PACKAGE_sing-box-tiny=y"; do
  fixture_file="${tmp_dir}/ax6_nss_bad_${bad_sym//=/_}.config"
  cp "${tmp_dir}/ax6_nss_pass.config" "$fixture_file"
  printf '%s\n' "$bad_sym" >> "$fixture_file"
  run_ax6_negative_fixture devices/redmi-ax6-stock-nss/verify.sh "$bad_sym" "$fixture_file"
done

# 9. Unit-test scripts/collect-artifacts.sh against synthetic output
log_section "Unit-testing scripts/collect-artifacts.sh"
mock_owrt="${tmp_dir}/mock_openwrt"
mock_bin="${mock_owrt}/bin/targets/x86/64"
mock_out="${tmp_dir}/mock_out"
mkdir -p "$mock_bin" "${mock_owrt}/scripts"
printf 'dummy-legacy-image\n' > "${mock_bin}/immortalwrt-25.12.2-x86-64-generic-squashfs-combined.img.gz"
printf 'dummy-efi-image\n' > "${mock_bin}/immortalwrt-25.12.2-x86-64-generic-squashfs-combined-efi.img.gz"
printf 'dummy-rootfs-only\n' > "${mock_bin}/immortalwrt-25.12.2-x86-64-generic-squashfs-rootfs.img.gz"
printf 'CONFIG_TARGET_OPTIMIZATION="-Os -pipe"\n' > "${mock_owrt}/.config"
printf 'All checks passed\n' > "${tmp_dir}/verify.log"

mock_feeds_state="${tmp_dir}/mock_feeds.state"
cat > "$mock_feeds_state" <<'EOF'
vantage|Vantage|https://github.com/anothaDev/luci-theme-vantage.git|latest|v0.0.1|10ce03d|||||||||luci-theme-vantage luci-app-vantage
nimbus|Nimbus|https://github.com/rawvoid/luci-app-nimbus.git|latest-beta|v0.1.0-beta.10|d3b0925|NIMBUS_PKG_VERSION|NIMBUS_PKG_RELEASE|0.1.0_beta10|1|||||nimbus luci-app-nimbus
EOF

# shellcheck disable=SC2016
if EFFECTIVE_REF="v25.12.2" UPSTREAM_COMMIT="abc1234" \
  EFFECTIVE_LAN_IP="10.11.1.1" \
  FEEDS_STATE_FILE="$mock_feeds_state" \
  SINGBOX_ENABLED="true" SINGBOX_MODE="release" \
  SINGBOX_VERSION="1.15.0-beta.1" SINGBOX_INSTALL_PATH="/usr/sbin/sing-box" \
  SINGBOX_BINARY_SIZE="31.20 MiB" \
  SINGBOX_RELEASE_ASSET="sing-box-1.15.0-beta.1-linux-amd64-musl.tar.gz" \
  ./scripts/collect-artifacts.sh devices/n3160-i210/device.env "$mock_owrt" "$mock_out" "${tmp_dir}/verify.log" >/dev/null && \
  [ -f "${mock_out}/sha256sums" ] && \
  [ -f "${mock_out}/release-body.md" ] && \
  [ -f "${mock_out}/immortalwrt-25.12.2-x86-64-generic-squashfs-combined.img.gz" ] && \
  [ -f "${mock_out}/immortalwrt-25.12.2-x86-64-generic-squashfs-combined-efi.img.gz" ] && \
  [ ! -e "${mock_out}/immortalwrt-25.12.2-x86-64-generic-squashfs-rootfs.img.gz" ] && \
  grep -q 'generic-squashfs-combined.img.gz' "${mock_out}/release-body.md" && \
  grep -q 'generic-squashfs-combined-efi.img.gz' "${mock_out}/release-body.md" && \
  grep -qF '**Target Optimization**: `-Os -pipe`' "${mock_out}/release-body.md" && \
  grep -qF '**Default LAN IP**: `10.11.1.1`' "${mock_out}/release-body.md" && \
  grep -qF '**Vantage Feed**: `v0.0.1` (`10ce03d`)' "${mock_out}/release-body.md" && \
  grep -qF '**Nimbus Feed**: `v0.1.0-beta.10` (`d3b0925`), pkg: `0.1.0_beta10-r1`' "${mock_out}/release-body.md" && \
  grep -qF '**sing-box**: `1.15.0-beta.1`, mode: `release`, path: `/usr/sbin/sing-box`, ELF: `31.20 MiB`, asset: `sing-box-1.15.0-beta.1-linux-amd64-musl.tar.gz`' "${mock_out}/release-body.md"; then
  pass "collect-artifacts.sh collects dual Legacy+UEFI firmware, checksums, external feed summary, and sing-box release metadata"
else
  fail "collect-artifacts.sh synthetic run failed"
fi

mock_ax6_owrt="${tmp_dir}/mock_openwrt_ax6"
mock_ax6_bin="${mock_ax6_owrt}/bin/targets/qualcommax/ipq807x"
mock_ax6_out="${tmp_dir}/mock_out_ax6"
mock_ax6_feeds_state="${tmp_dir}/mock_ax6_feeds.state"
mkdir -p "$mock_ax6_bin" "${mock_ax6_owrt}/scripts"
printf 'dummy-factory-ubi\n' > "${mock_ax6_bin}/libwrt-25.12.2-qualcommax-ipq807x-redmi_ax6-stock-squashfs-factory.ubi"
printf 'dummy-sysupgrade-bin\n' > "${mock_ax6_bin}/libwrt-25.12.2-qualcommax-ipq807x-redmi_ax6-stock-squashfs-sysupgrade.bin"
printf 'dummy-initramfs\n' > "${mock_ax6_bin}/libwrt-25.12.2-qualcommax-ipq807x-redmi_ax6-stock-initramfs-uImage.itb"
printf 'CONFIG_TARGET_OPTIMIZATION="-Os -pipe -mcpu=cortex-a53+crc+crypto"\n' > "${mock_ax6_owrt}/.config"
cat > "$mock_ax6_feeds_state" <<'EOF'
nimbus|Nimbus|https://github.com/rawvoid/luci-app-nimbus.git|main|main|4498394|NIMBUS_PKG_VERSION|NIMBUS_PKG_RELEASE|||||||nimbus luci-app-nimbus
EOF

# shellcheck disable=SC2016
if EFFECTIVE_REF="v25.12.2" UPSTREAM_COMMIT="def5678" \
  EFFECTIVE_LAN_IP="192.168.10.1" \
  FEEDS_STATE_FILE="$mock_ax6_feeds_state" \
  SINGBOX_ENABLED="true" SINGBOX_MODE="source" \
  SINGBOX_VERSION="1.15.0-beta.1" SINGBOX_COMMIT="deadbee" \
  SINGBOX_INSTALL_PATH="/usr/sbin/sing-box" SINGBOX_BINARY_SIZE="19.50 MiB" \
  SINGBOX_EFFECTIVE_TAGS="with_utls,with_quic,badlinkname,tfogo_checklinkname0" \
  ./scripts/collect-artifacts.sh devices/redmi-ax6-stock-nss/device.env "$mock_ax6_owrt" "$mock_ax6_out" "${tmp_dir}/verify.log" >/dev/null && \
  [ -f "${mock_ax6_out}/libwrt-25.12.2-qualcommax-ipq807x-redmi_ax6-stock-squashfs-factory.ubi" ] && \
  [ -f "${mock_ax6_out}/libwrt-25.12.2-qualcommax-ipq807x-redmi_ax6-stock-squashfs-sysupgrade.bin" ] && \
  [ ! -e "${mock_ax6_out}/libwrt-25.12.2-qualcommax-ipq807x-redmi_ax6-stock-initramfs-uImage.itb" ] && \
  grep -q 'redmi_ax6-stock-squashfs-factory.ubi' "${mock_ax6_out}/release-body.md" && \
  grep -q 'redmi_ax6-stock-squashfs-sysupgrade.bin' "${mock_ax6_out}/release-body.md" && \
  grep -q 'mcpu=cortex-a53+crc+crypto' "${mock_ax6_out}/release-body.md" && \
  grep -qF '**Default LAN IP**: `192.168.10.1`' "${mock_ax6_out}/release-body.md" && \
  grep -qF '**Nimbus Feed**: `main` (`4498394`)' "${mock_ax6_out}/release-body.md" && \
  grep -qF '**sing-box**: `1.15.0-beta.1` (`deadbee`), mode: `source`, path: `/usr/sbin/sing-box`, ELF: `19.50 MiB`, tags: `with_utls,with_quic,badlinkname,tfogo_checklinkname0`' "${mock_ax6_out}/release-body.md"; then
  pass "collect-artifacts.sh collects Redmi AX6 factory.ubi + sysupgrade.bin, Nimbus branch, and sing-box source metadata"
else
  fail "collect-artifacts.sh synthetic Redmi AX6 run failed"
fi

rm -f "${mock_bin}"/*.img.gz
if ./scripts/collect-artifacts.sh devices/n3160-i210/device.env "$mock_owrt" "${tmp_dir}/mock_empty_out" >/dev/null 2>&1; then
  fail "collect-artifacts.sh should fail when no files match ARTIFACT_GLOB"
else
  pass "collect-artifacts.sh fails clearly when no firmware matches ARTIFACT_GLOB"
fi

# 10. Unit-test scripts/configure-lan-ip.sh (validation & config_generate patching)
log_section "Unit-testing scripts/configure-lan-ip.sh"
for good_ip in "10.11.1.1" "192.168.1.1" "192.168.50.254" "172.16.0.1" "172.31.255.1"; do
  if ./scripts/configure-lan-ip.sh validate "$good_ip" >/dev/null 2>&1; then
    pass "configure-lan-ip.sh accepts valid RFC1918 IP: ${good_ip}"
  else
    fail "configure-lan-ip.sh rejected valid RFC1918 IP: ${good_ip}"
  fi
done

for bad_ip in \
  "" \
  "10.11.1.0" \
  "10.11.1.255" \
  "10.11.1.1/24" \
  "10.11.1.256" \
  "010.11.1.1" \
  "10.11.1" \
  "8.8.8.8" \
  "127.0.0.1" \
  "0.0.0.0" \
  "169.254.1.1" \
  "172.32.0.1" \
  " 10.11.1.1"; do
  if ./scripts/configure-lan-ip.sh validate "$bad_ip" >/dev/null 2>&1; then
    fail "configure-lan-ip.sh failed to reject invalid IP: '${bad_ip}'"
  else
    pass "configure-lan-ip.sh rejected invalid IP: '${bad_ip}'"
  fi
done

mock_cg_file="${tmp_dir}/config_generate"
cat > "$mock_cg_file" <<'EOF'
#!/bin/sh
generate_network() {
	case "$protocol" in
		static)
			local ipad netm prefix
			case "$1" in
				lan) ipad=${ipaddr:-"192.168.1.1"} ;;
				*) ipad=${ipaddr:-"192.168.$((addr_offset++)).1"} ;;
			esac
			netm=${netmask:-"255.255.255.0"}
			;;
	esac
}
EOF
chmod +x "$mock_cg_file"

# shellcheck disable=SC2016
if ./scripts/configure-lan-ip.sh apply "$mock_cg_file" "10.11.1.1" >/dev/null && \
  [ -x "$mock_cg_file" ] && \
  grep -qF 'lan) ipad=${ipaddr:-"10.11.1.1"} ;;' "$mock_cg_file" && \
  grep -qF '*) ipad=${ipaddr:-"192.168.$((addr_offset++)).1"} ;;' "$mock_cg_file"; then
  pass "configure-lan-ip.sh updates config_generate LAN IP without touching non-LAN branch"
else
  fail "configure-lan-ip.sh failed to patch standard config_generate"
fi

# shellcheck disable=SC2016
if ./scripts/configure-lan-ip.sh apply "$mock_cg_file" "192.168.1.1" >/dev/null && \
  grep -qF 'lan) ipad=${ipaddr:-"192.168.1.1"} ;;' "$mock_cg_file"; then
  pass "configure-lan-ip.sh supports overriding back to 192.168.1.1"
else
  fail "configure-lan-ip.sh failed when overriding back to 192.168.1.1"
fi

mock_bad_cg_file="${tmp_dir}/bad_config_generate"
printf '#!/bin/sh\necho no ip here\n' > "$mock_bad_cg_file"
if ./scripts/configure-lan-ip.sh apply "$mock_bad_cg_file" "10.11.1.1" >/dev/null 2>&1; then
  fail "configure-lan-ip.sh should fail when config_generate lacks LAN IP pattern"
else
  pass "configure-lan-ip.sh fails clearly when config_generate lacks LAN IP pattern"
fi

# 11. Unit-test scripts/fetch-apk-key.sh (PEM validation, SHA-256 pinning & atomic offline install)
log_section "Unit-testing scripts/fetch-apk-key.sh"
mock_pub_key="${tmp_dir}/mock-signing-key.pem"
cat > "$mock_pub_key" <<'EOF'
-----BEGIN PUBLIC KEY-----
MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA==
-----END PUBLIC KEY-----
EOF
mock_pub_sha="$(python3 -c 'import hashlib, pathlib, sys; print(hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest())' "$mock_pub_key")"
bad_sha="0000000000000000000000000000000000000000000000000000000000000000"

if ./scripts/fetch-apk-key.sh verify "$mock_pub_key" "$mock_pub_sha" >/dev/null 2>&1; then
  pass "fetch-apk-key.sh verifies valid PEM public key with matching SHA-256"
else
  fail "fetch-apk-key.sh rejected valid PEM public key"
fi

if ./scripts/fetch-apk-key.sh verify "$mock_pub_key" "$bad_sha" >/dev/null 2>&1; then
  fail "fetch-apk-key.sh failed to reject mismatched SHA-256"
else
  pass "fetch-apk-key.sh rejects mismatched SHA-256"
fi

if ./scripts/fetch-apk-key.sh verify "$mock_pub_key" >/dev/null 2>&1 || \
   ./scripts/fetch-apk-key.sh install "${tmp_dir}/missing-args.pem" >/dev/null 2>&1 || \
   ./scripts/fetch-apk-key.sh install "${tmp_dir}/http-url.pem" "http://example.com/key.pem" "$mock_pub_sha" >/dev/null 2>&1 || \
   ./scripts/fetch-apk-key.sh install "${tmp_dir}/" "file://${mock_pub_key}" "$mock_pub_sha" >/dev/null 2>&1 || \
   ./scripts/fetch-apk-key.sh install "${tmp_dir}" "file://${mock_pub_key}" "$mock_pub_sha" >/dev/null 2>&1; then
  fail "fetch-apk-key.sh should require explicit URL/SHA-256 and reject insecure http:// or directory destinations"
else
  pass "fetch-apk-key.sh enforces explicit URL/SHA-256 arguments and rejects http:// and directory destinations"
fi

mock_non_pem="${tmp_dir}/not-a-key.txt"
printf 'plain text not a pem key\n' > "$mock_non_pem"
mock_non_pem_sha="$(python3 -c 'import hashlib, pathlib, sys; print(hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest())' "$mock_non_pem")"
if ./scripts/fetch-apk-key.sh verify "$mock_non_pem" "$mock_non_pem_sha" >/dev/null 2>&1; then
  fail "fetch-apk-key.sh failed to reject non-PEM content"
else
  pass "fetch-apk-key.sh rejects non-PEM content"
fi

mock_priv_key="${tmp_dir}/fake-private.pem"
printf -- '-----BEGIN %s-----\nfake\n-----END %s-----\n' "PRIVATE KEY" "PRIVATE KEY" > "$mock_priv_key"
mock_priv_sha="$(python3 -c 'import hashlib, pathlib, sys; print(hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest())' "$mock_priv_key")"
if ./scripts/fetch-apk-key.sh verify "$mock_priv_key" "$mock_priv_sha" >/dev/null 2>&1; then
  fail "fetch-apk-key.sh failed to reject private key material"
else
  pass "fetch-apk-key.sh rejects private key material"
fi

mock_installed_key="${tmp_dir}/rootfs/etc/apk/keys/nimbus-apk.pem"
if ./scripts/fetch-apk-key.sh install "$mock_installed_key" "file://${mock_pub_key}" "$mock_pub_sha" >/dev/null && \
  [ -f "$mock_installed_key" ] && \
  cmp -s "$mock_pub_key" "$mock_installed_key" && \
  python3 -c 'import os, sys; sys.exit(0 if (os.stat(sys.argv[1]).st_mode & 0o777) == 0o644 else 1)' "$mock_installed_key"; then
  pass "fetch-apk-key.sh installs verified key with 0644 permissions"
else
  fail "fetch-apk-key.sh failed offline install test"
fi

mock_rejected_dest="${tmp_dir}/rootfs/etc/apk/keys/should-not-exist.pem"
if ./scripts/fetch-apk-key.sh install "$mock_rejected_dest" "file://${mock_pub_key}" "$bad_sha" >/dev/null 2>&1 || \
  [ -e "$mock_rejected_dest" ]; then
  fail "fetch-apk-key.sh should fail and leave no file when SHA-256 mismatches"
else
  pass "fetch-apk-key.sh leaves no destination file on SHA-256 mismatch"
fi

# 12. Unit-test scripts/install-sing-box.sh (resolve, release offline install, source tags & validation)
log_section "Unit-testing scripts/install-sing-box.sh"

# Verify AX6 verify.sh rejects missing CONFIG_TARGET_SQUASHFS_BLOCK_SIZE=1024
grep -vxF 'CONFIG_TARGET_SQUASHFS_BLOCK_SIZE=1024' "${tmp_dir}/ax6_pass.config" > "${tmp_dir}/ax6_no_bs.config"
run_ax6_negative_fixture devices/redmi-ax6-stock/verify.sh "missing SQUASHFS_BLOCK_SIZE=1024" "${tmp_dir}/ax6_no_bs.config"

grep -vxF 'CONFIG_TARGET_SQUASHFS_BLOCK_SIZE=1024' "${tmp_dir}/ax6_nss_pass.config" > "${tmp_dir}/ax6_nss_no_bs.config"
run_ax6_negative_fixture devices/redmi-ax6-stock-nss/verify.sh "missing SQUASHFS_BLOCK_SIZE=1024" "${tmp_dir}/ax6_nss_no_bs.config"

mock_sb_releases="${tmp_dir}/mock-singbox-releases.json"
cat > "$mock_sb_releases" <<'EOF'
[
  {
    "tag_name": "v1.15.0-beta.11",
    "draft": true,
    "prerelease": true,
    "published_at": "2026-12-20T12:00:00Z",
    "assets": [
      {
        "name": "sing-box-1.15.0-beta.11-linux-amd64-musl.tar.gz",
        "state": "uploaded",
        "browser_download_url": "https://github.com/SagerNet/sing-box/releases/download/v1.15.0-beta.11/sing-box-1.15.0-beta.11-linux-amd64-musl.tar.gz"
      }
    ]
  },
  {
    "tag_name": "v1.16.0-alpha.1",
    "draft": false,
    "prerelease": true,
    "published_at": "2026-12-20T11:00:00Z",
    "assets": [
      {
        "name": "sing-box-1.16.0-alpha.1-linux-amd64-musl.tar.gz",
        "state": "uploaded",
        "browser_download_url": "https://github.com/SagerNet/sing-box/releases/download/v1.16.0-alpha.1/sing-box-1.16.0-alpha.1-linux-amd64-musl.tar.gz"
      }
    ]
  },
  {
    "tag_name": "v1.15.0-beta.10",
    "draft": false,
    "prerelease": true,
    "published_at": "2026-12-20T10:00:00Z",
    "assets": []
  },
  {
    "tag_name": "v1.14.11",
    "draft": false,
    "prerelease": false,
    "published_at": "2026-12-20T09:00:00Z",
    "assets": [
      {
        "name": "sing-box-1.14.11-linux-amd64-musl.tar.gz",
        "state": "uploaded",
        "browser_download_url": "https://github.com/SagerNet/sing-box/releases/download/v1.14.11/sing-box-1.14.11-linux-amd64-musl.tar.gz"
      }
    ]
  },
  {
    "tag_name": "v1.15.0-beta.4",
    "draft": false,
    "prerelease": true,
    "published_at": "2026-12-19T15:55:27Z",
    "assets": [
      {
        "name": "sing-box-1.15.0-beta.4-linux-amd64-musl.tar.gz",
        "state": "uploaded",
        "browser_download_url": "https://github.com/SagerNet/sing-box/releases/download/v1.15.0-beta.4/sing-box-1.15.0-beta.4-linux-amd64-musl.tar.gz"
      }
    ]
  },
  {
    "tag_name": "v1.15.0-beta.2",
    "draft": false,
    "prerelease": true,
    "published_at": "2026-12-18T08:42:44Z",
    "assets": [
      {
        "name": "sing-box-1.15.0-beta.2-linux-amd64-musl.tar.gz",
        "state": "uploaded",
        "browser_download_url": "https://github.com/SagerNet/sing-box/releases/download/v1.15.0-beta.2/sing-box-1.15.0-beta.2-linux-amd64-musl.tar.gz"
      }
    ]
  }
]
EOF

# n3160-i210 release mode: skips draft beta.11, alpha.1, and asset-less beta.10 -> picks beta.4 (not downgraded by newer 1.14.11)
sb_n3160="$(SINGBOX_VERSION_OVERRIDE="latest-beta" SINGBOX_RELEASES_FILE="$mock_sb_releases" ./scripts/install-sing-box.sh resolve devices/n3160-i210/device.env 2>/dev/null)"
if grep -qxF 'SINGBOX_ENABLED=true' <<< "$sb_n3160" && \
  grep -qxF 'SINGBOX_MODE=release' <<< "$sb_n3160" && \
  grep -qxF 'SINGBOX_VERSION_SPEC=latest-beta' <<< "$sb_n3160" && \
  grep -qxF 'SINGBOX_VERSION=1.15.0-beta.4' <<< "$sb_n3160" && \
  grep -qxF 'SINGBOX_GIT_REF=v1.15.0-beta.4' <<< "$sb_n3160" && \
  grep -qxF 'SINGBOX_GOARCH=amd64' <<< "$sb_n3160" && \
  grep -qxF 'SINGBOX_INSTALL_PATH=/usr/sbin/sing-box' <<< "$sb_n3160" && \
  grep -qxF 'SINGBOX_RELEASE_ASSET=sing-box-1.15.0-beta.4-linux-amd64-musl.tar.gz' <<< "$sb_n3160" && \
  grep -qxF 'SINGBOX_RELEASE_URL=https://github.com/SagerNet/sing-box/releases/download/v1.15.0-beta.4/sing-box-1.15.0-beta.4-linux-amd64-musl.tar.gz' <<< "$sb_n3160"; then
  pass "install-sing-box.sh resolves n3160-i210 latest-beta with asset-readiness, URL & SemVer guard"
else
  fail "install-sing-box.sh n3160-i210 resolve output unexpected: ${sb_n3160}"
fi

# AX6 source mode: does not require release musl asset -> selects beta.10 (numeric 10 > 4 > 2, still skips draft & alpha)
for ax6_dev in redmi-ax6-stock redmi-ax6-stock-nss; do
  sb_ax6="$(SINGBOX_VERSION_OVERRIDE="latest-beta" SINGBOX_RELEASES_FILE="$mock_sb_releases" ./scripts/install-sing-box.sh resolve "devices/${ax6_dev}/device.env")"
  if grep -qxF 'SINGBOX_ENABLED=true' <<< "$sb_ax6" && \
    grep -qxF 'SINGBOX_MODE=source' <<< "$sb_ax6" && \
    grep -qxF 'SINGBOX_VERSION=1.15.0-beta.10' <<< "$sb_ax6" && \
    grep -qxF 'SINGBOX_GIT_REF=v1.15.0-beta.10' <<< "$sb_ax6" && \
    grep -qxF 'SINGBOX_GOARCH=arm64' <<< "$sb_ax6" && \
    grep -qxF 'SINGBOX_INSTALL_PATH=/usr/sbin/sing-box' <<< "$sb_ax6" && \
    grep -qxF 'SINGBOX_EFFECTIVE_TAGS=with_utls,with_quic,badlinkname,tfogo_checklinkname0' <<< "$sb_ax6"; then
    pass "install-sing-box.sh resolves ${ax6_dev} latest-beta source mode (beta.10 > beta.4, with_utls,with_quic)"
  else
    fail "install-sing-box.sh ${ax6_dev} resolve output unexpected: ${sb_ax6}"
  fi
done

# Explicit version override skips API, preserves non-SemVer branches, and pins deterministically
sb_pinned="$(SINGBOX_VERSION_OVERRIDE="1.14.10" ./scripts/install-sing-box.sh resolve devices/n3160-i210/device.env)"
if grep -qxF 'SINGBOX_VERSION=1.14.10' <<< "$sb_pinned" && \
  grep -qxF 'SINGBOX_GIT_REF=v1.14.10' <<< "$sb_pinned" && \
  grep -qxF 'SINGBOX_RELEASE_ASSET=sing-box-1.14.10-linux-amd64-musl.tar.gz' <<< "$sb_pinned"; then
  pass "install-sing-box.sh supports offline pinned SINGBOX_VERSION_OVERRIDE"
else
  fail "install-sing-box.sh pinned override output unexpected: ${sb_pinned}"
fi

sb_branch="$(SINGBOX_VERSION_OVERRIDE="1.15-dev" ./scripts/install-sing-box.sh resolve devices/redmi-ax6-stock/device.env)"
if grep -qxF 'SINGBOX_VERSION=1.15-dev' <<< "$sb_branch" && \
  grep -qxF 'SINGBOX_GIT_REF=1.15-dev' <<< "$sb_branch"; then
  pass "install-sing-box.sh preserves non-SemVer branch ref '1.15-dev' without prepending 'v'"
else
  fail "install-sing-box.sh mangled non-SemVer branch ref: ${sb_branch}"
fi

# CI two-step handoff round-trip (including SemVer '+' build metadata and non-v numeric tags)
mock_sb_edge_releases="${tmp_dir}/mock-singbox-edge-releases.json"
cat > "$mock_sb_edge_releases" <<'EOF'
[
  {
    "tag_name": "v1.15.0+1",
    "draft": false,
    "prerelease": false,
    "published_at": "2026-12-20T12:00:00Z",
    "assets": [
      {
        "name": "sing-box-1.15.0+1-linux-amd64-musl.tar.gz",
        "state": "uploaded",
        "browser_download_url": "https://github.com/SagerNet/sing-box/releases/download/v1.15.0+1/sing-box-1.15.0+1-linux-amd64-musl.tar.gz"
      }
    ]
  }
]
EOF

sb_edge_resolved="$(SINGBOX_VERSION_OVERRIDE="latest" SINGBOX_RELEASES_FILE="$mock_sb_edge_releases" ./scripts/install-sing-box.sh resolve devices/n3160-i210/device.env)"
sb_edge_ver="$(awk -F= '$1 == "SINGBOX_VERSION" { print $2 }' <<< "$sb_edge_resolved")"
sb_edge_ref="$(awk -F= '$1 == "SINGBOX_GIT_REF" { print $2 }' <<< "$sb_edge_resolved")"
sb_edge_url="$(awk -F= '$1 == "SINGBOX_RELEASE_URL" { sub(/^[^=]*=/, ""); print }' <<< "$sb_edge_resolved")"
if [ "$sb_edge_ver" = "1.15.0+1" ] && [ "$sb_edge_ref" = "v1.15.0+1" ] && \
  [ "$sb_edge_url" = "https://github.com/SagerNet/sing-box/releases/download/v1.15.0+1/sing-box-1.15.0+1-linux-amd64-musl.tar.gz" ]; then
  pass "install-sing-box.sh resolves SemVer '+' build metadata tags cleanly"
else
  fail "install-sing-box.sh '+' tag resolve unexpected: ${sb_edge_resolved}"
fi

# Offline release tarball install test (synthetic 64-bit x86_64 ELF header, including CI handoff & relative rootfs path)
mock_sb_pkg_dir="${tmp_dir}/sing-box-1.15.0-beta.4-linux-amd64-musl"
mock_sb_tar="${tmp_dir}/mock-sing-box-musl.tar.gz"
mock_sb_rootfs="${tmp_dir}/mock_sb_rootfs"
mock_sb_env="${tmp_dir}/mock_sb_github_env"
mkdir -p "$mock_sb_pkg_dir" "$mock_sb_rootfs"
printf '\177ELF\002\001\001\000\000\000\000\000\000\000\000\000\002\000\076\000mock-amd64-elf\n' > "${mock_sb_pkg_dir}/sing-box"
chmod 0755 "${mock_sb_pkg_dir}/sing-box"
tar -czf "$mock_sb_tar" -C "$tmp_dir" "$(basename "$mock_sb_pkg_dir")"

if SINGBOX_VERSION_OVERRIDE="latest-beta" SINGBOX_RELEASES_FILE="$mock_sb_releases" ./scripts/install-sing-box.sh install devices/n3160-i210/device.env "$mock_sb_rootfs" "$mock_sb_env" "file://${mock_sb_tar}" >/dev/null 2>&1 && \
  [ -x "${mock_sb_rootfs}/usr/sbin/sing-box" ] && \
  cmp -s "${mock_sb_pkg_dir}/sing-box" "${mock_sb_rootfs}/usr/sbin/sing-box" && \
  grep -q '^SINGBOX_BINARY_SIZE=' "$mock_sb_env"; then
  pass "install-sing-box.sh extracts and verifies official amd64 release ELF into /usr/sbin/sing-box"
else
  fail "install-sing-box.sh offline release install test failed"
fi

mock_sb_handoff_rootfs="${tmp_dir}/mock_sb_handoff_rootfs"
if SINGBOX_RESOLVED_VERSION="$sb_edge_ver" SINGBOX_RESOLVED_GIT_REF="$sb_edge_ref" SINGBOX_RESOLVED_RELEASE_URL="$sb_edge_url" \
  ./scripts/install-sing-box.sh install devices/n3160-i210/device.env "$mock_sb_handoff_rootfs" "" "file://${mock_sb_tar}" >/dev/null && \
  [ -x "${mock_sb_handoff_rootfs}/usr/sbin/sing-box" ]; then
  pass "install-sing-box.sh preserves '+' tag and pre-resolved URL across CI two-step handoff"
else
  fail "install-sing-box.sh CI two-step handoff failed for '+' tag"
fi

# Non-v numeric pre-resolved tag stays verbatim in CI handoff (does not prepend 'v')
sb_nonv_out="$(SINGBOX_RESOLVED_VERSION="1.15.0" SINGBOX_RESOLVED_GIT_REF="1.15.0" ./scripts/install-sing-box.sh resolve devices/redmi-ax6-stock/device.env)"
if grep -qxF 'SINGBOX_GIT_REF=1.15.0' <<< "$sb_nonv_out" && \
  grep -qxF 'SINGBOX_VERSION=1.15.0' <<< "$sb_nonv_out"; then
  pass "install-sing-box.sh keeps non-v pre-resolved tag verbatim without prepending 'v'"
else
  fail "install-sing-box.sh altered non-v pre-resolved tag: ${sb_nonv_out}"
fi

# Reject dynamic channel passed into SINGBOX_RESOLVED_GIT_REF or SINGBOX_RESOLVED_VERSION
if SINGBOX_RESOLVED_GIT_REF="latest-beta" ./scripts/install-sing-box.sh resolve devices/n3160-i210/device.env >/dev/null 2>&1 || \
  SINGBOX_RESOLVED_GIT_REF="v1.15.0-beta.4" SINGBOX_RESOLVED_VERSION="latest-beta" ./scripts/install-sing-box.sh resolve devices/n3160-i210/device.env >/dev/null 2>&1; then
  fail "install-sing-box.sh should reject dynamic channel in SINGBOX_RESOLVED_*"
else
  pass "install-sing-box.sh rejects dynamic channel in SINGBOX_RESOLVED_*"
fi

if (cd "$tmp_dir" && SINGBOX_VERSION_OVERRIDE="v1.15.0-beta.4" "${REPO_ROOT}/scripts/install-sing-box.sh" install "${REPO_ROOT}/devices/n3160-i210/device.env" "rel_rootfs" "" "file://${mock_sb_tar}" >/dev/null) && \
  [ -x "${tmp_dir}/rel_rootfs/usr/sbin/sing-box" ]; then
  pass "install-sing-box.sh handles relative rootfs_dir paths cleanly"
else
  fail "install-sing-box.sh relative rootfs_dir test failed"
fi

# Negative & edge unit tests for install-sing-box.sh
mock_bad_elf_dir="${tmp_dir}/bad_elf_pkg"
mock_bad_elf_tar="${tmp_dir}/bad-elf.tar.gz"
mock_bad_elf_rootfs="${tmp_dir}/bad_elf_rootfs"
mkdir -p "$mock_bad_elf_dir"
printf 'not-an-elf-binary\n' > "${mock_bad_elf_dir}/sing-box"
tar -czf "$mock_bad_elf_tar" -C "$tmp_dir" "$(basename "$mock_bad_elf_dir")"
if SINGBOX_VERSION_OVERRIDE="v1.15.0-beta.4" ./scripts/install-sing-box.sh install devices/n3160-i210/device.env "$mock_bad_elf_rootfs" "" "file://${mock_bad_elf_tar}" >/dev/null 2>&1 || \
  [ -e "${mock_bad_elf_rootfs}/usr/sbin/sing-box" ]; then
  fail "install-sing-box.sh should reject non-ELF payload and leave no destination file"
else
  pass "install-sing-box.sh rejects non-ELF payload atomically"
fi

mock_wrong_arch_dir="${tmp_dir}/wrong_arch_pkg"
mock_wrong_arch_tar="${tmp_dir}/wrong-arch.tar.gz"
mock_wrong_arch_rootfs="${tmp_dir}/wrong_arch_rootfs"
mkdir -p "$mock_wrong_arch_dir"
# 64-bit arm64 (e_machine=0x00b7 LE) fed into amd64 device profile
printf '\177ELF\002\001\001\000\000\000\000\000\000\000\000\000\002\000\267\000mock-arm64-elf\n' > "${mock_wrong_arch_dir}/sing-box"
tar -czf "$mock_wrong_arch_tar" -C "$tmp_dir" "$(basename "$mock_wrong_arch_dir")"
if SINGBOX_VERSION_OVERRIDE="v1.15.0-beta.4" ./scripts/install-sing-box.sh install devices/n3160-i210/device.env "$mock_wrong_arch_rootfs" "" "file://${mock_wrong_arch_tar}" >/dev/null 2>&1 || \
  [ -e "${mock_wrong_arch_rootfs}/usr/sbin/sing-box" ]; then
  fail "install-sing-box.sh should reject ELF architecture mismatch and leave no destination file"
else
  pass "install-sing-box.sh rejects ELF architecture mismatch atomically"
fi

mock_missing_bin_dir="${tmp_dir}/missing_bin_pkg"
mock_missing_bin_tar="${tmp_dir}/missing-bin.tar.gz"
mkdir -p "$mock_missing_bin_dir"
printf 'readme only\n' > "${mock_missing_bin_dir}/README.txt"
tar -czf "$mock_missing_bin_tar" -C "$tmp_dir" "$(basename "$mock_missing_bin_dir")"
if SINGBOX_VERSION_OVERRIDE="v1.15.0-beta.4" ./scripts/install-sing-box.sh install devices/n3160-i210/device.env "${tmp_dir}/missing_bin_rootfs" "" "file://${mock_missing_bin_tar}" >/dev/null 2>&1; then
  fail "install-sing-box.sh should fail when tarball lacks sing-box binary"
else
  pass "install-sing-box.sh rejects tarball missing sing-box binary"
fi

mock_disabled_env="${tmp_dir}/disabled.env"
printf 'SINGBOX_ENABLED="false"\n' > "$mock_disabled_env"
if ./scripts/install-sing-box.sh install "$mock_disabled_env" "${tmp_dir}/disabled_rootfs" >/dev/null && \
  [ ! -e "${tmp_dir}/disabled_rootfs/usr/sbin/sing-box" ]; then
  pass "install-sing-box.sh skips cleanly when SINGBOX_ENABLED=false"
else
  fail "install-sing-box.sh failed SINGBOX_ENABLED=false skip test"
fi

mock_tags_env="${tmp_dir}/tags.env"
cat > "$mock_tags_env" <<'EOF'
SINGBOX_ENABLED="true"
SINGBOX_MODE="source"
SINGBOX_GOARCH="arm64"
SINGBOX_BUILD_TAGS=" with_utls , with_quic , with_utls , badlinkname "
EOF
sb_tags_out="$(SINGBOX_VERSION_OVERRIDE="1.15.0-beta.4" ./scripts/install-sing-box.sh resolve "$mock_tags_env")"
if grep -qxF 'SINGBOX_EFFECTIVE_TAGS=with_utls,with_quic,badlinkname,tfogo_checklinkname0' <<< "$sb_tags_out"; then
  pass "install-sing-box.sh trims whitespace and deduplicates SINGBOX_BUILD_TAGS"
else
  fail "install-sing-box.sh tag merge failed: ${sb_tags_out}"
fi

while IFS='|' read -r bad_label bad_case; do
  mock_bad_env="${tmp_dir}/bad_case.env"
  printf '%b\n' "$bad_case" > "$mock_bad_env"
  if ./scripts/install-sing-box.sh validate "$mock_bad_env" >/dev/null 2>&1; then
    fail "install-sing-box.sh failed to reject invalid config (${bad_label})"
  else
    pass "install-sing-box.sh rejects invalid config: ${bad_label}"
  fi
done <<'EOF'
invalid SINGBOX_ENABLED|SINGBOX_ENABLED="yes"
invalid SINGBOX_MODE|SINGBOX_ENABLED="true"\nSINGBOX_MODE="invalid"\nSINGBOX_GOARCH="amd64"
relative SINGBOX_INSTALL_PATH|SINGBOX_ENABLED="true"\nSINGBOX_MODE="release"\nSINGBOX_GOARCH="amd64"\nSINGBOX_INSTALL_PATH="usr/sbin/sing-box"
directory SINGBOX_INSTALL_PATH|SINGBOX_ENABLED="true"\nSINGBOX_MODE="release"\nSINGBOX_GOARCH="amd64"\nSINGBOX_INSTALL_PATH="/usr/sbin/"
unsafe SINGBOX_BUILD_TAGS|SINGBOX_ENABLED="true"\nSINGBOX_MODE="source"\nSINGBOX_GOARCH="arm64"\nSINGBOX_BUILD_TAGS="with_utls;rm"
unknown channel typo|SINGBOX_ENABLED="true"\nSINGBOX_MODE="release"\nSINGBOX_GOARCH="amd64"\nSINGBOX_VERSION="latest-bata"
slash in release version|SINGBOX_ENABLED="true"\nSINGBOX_MODE="release"\nSINGBOX_GOARCH="amd64"\nSINGBOX_VERSION="feat/test"
non-github repo|SINGBOX_ENABLED="true"\nSINGBOX_MODE="source"\nSINGBOX_GOARCH="arm64"\nSINGBOX_REPO="https://example.com/foo/bar.git"
EOF

# 13. Unit-test scripts/resolve-release.py and scripts/manage-feeds.sh (channels, -rN revisions, data-driven lifecycle & fail-fast)
log_section "Unit-testing scripts/resolve-release.py and scripts/manage-feeds.sh"

mock_grad_releases="${tmp_dir}/mock-grad-releases.json"
cat > "$mock_grad_releases" <<'EOF'
[
  {"tag_name": "v1.16.0-alpha.1", "draft": false, "prerelease": true, "published_at": "2026-12-22T00:00:00Z", "assets": []},
  {"tag_name": "v1.15.0", "draft": false, "prerelease": false, "published_at": "2026-12-21T00:00:00Z", "assets": []},
  {"tag_name": "v1.15.0-rc.1", "draft": false, "prerelease": true, "published_at": "2026-12-20T00:00:00Z", "assets": []},
  {"tag_name": "v1.15.0-beta.4", "draft": false, "prerelease": true, "published_at": "2026-12-19T00:00:00Z", "assets": []},
  {"tag_name": "v1.14.12", "draft": false, "prerelease": false, "published_at": "2026-12-23T00:00:00Z", "assets": []}
]
EOF

for spec_case in \
  "latest|v1.15.0" \
  "latest-beta|v1.15.0" \
  "latest-prerelease|v1.16.0-alpha.1"; do
  spec_name="${spec_case%%|*}"
  expected_tag="${spec_case##*|}"
  actual_tag="$(./scripts/resolve-release.py --repo SagerNet/sing-box --spec "$spec_name" --releases-file "$mock_grad_releases" --format tag)"
  if [ "$actual_tag" = "$expected_tag" ]; then
    pass "resolve-release.py channel '${spec_name}' selects ${expected_tag} (SemVer graduation & backport order)"
  else
    fail "resolve-release.py channel '${spec_name}' expected ${expected_tag}, got '${actual_tag}'"
  fi
done

# OpenWrt -rN revision tag precedence regression tests (stable revisions + prerelease revisions)
mock_rev_stable="${tmp_dir}/mock-rev-stable.json"
cat > "$mock_rev_stable" <<'EOF'
[
  {"tag_name": "v0.1.0-r3", "draft": false, "prerelease": true, "published_at": "2026-12-23T00:00:00Z", "assets": []},
  {"tag_name": "v0.1.0-r2", "draft": false, "prerelease": false, "published_at": "2026-12-22T00:00:00Z", "assets": []},
  {"tag_name": "v0.1.0", "draft": false, "prerelease": false, "published_at": "2026-12-21T00:00:00Z", "assets": []}
]
EOF

for spec_case in \
  "latest|v0.1.0-r2" \
  "latest-beta|v0.1.0-r2" \
  "latest-prerelease|v0.1.0-r3"; do
  spec_name="${spec_case%%|*}"
  expected_tag="${spec_case##*|}"
  actual_tag="$(./scripts/resolve-release.py --repo rawvoid/luci-app-nimbus --spec "$spec_name" --releases-file "$mock_rev_stable" --format tag)"
  if [ "$actual_tag" = "$expected_tag" ]; then
    pass "resolve-release.py handles stable -rN revision tags cleanly for '${spec_name}' -> ${expected_tag}"
  else
    fail "resolve-release.py stable -rN '${spec_name}' expected ${expected_tag}, got '${actual_tag}'"
  fi
done

mock_rev_beta="${tmp_dir}/mock-rev-beta.json"
cat > "$mock_rev_beta" <<'EOF'
[
  {"tag_name": "v0.2.0-alpha.1-r2", "draft": false, "prerelease": true, "published_at": "2026-12-23T00:00:00Z", "assets": []},
  {"tag_name": "v0.1.0-beta.10", "draft": false, "prerelease": true, "published_at": "2026-12-20T00:00:00Z", "assets": []},
  {"tag_name": "v0.1.0-beta.2-r2", "draft": false, "prerelease": true, "published_at": "2026-12-21T00:00:00Z", "assets": []}
]
EOF

actual_beta_rev="$(./scripts/resolve-release.py --repo rawvoid/luci-app-nimbus --spec latest-beta --releases-file "$mock_rev_beta" --format tag)"
if [ "$actual_beta_rev" = "v0.1.0-beta.10" ]; then
  pass "resolve-release.py prevents beta.2-r2 from downgrading newer beta.10 and excludes alpha.1-r2"
else
  fail "resolve-release.py beta -rN precedence failed: expected v0.1.0-beta.10, got '${actual_beta_rev}'"
fi

mock_rev_beta_same="${tmp_dir}/mock-rev-beta-same.json"
cat > "$mock_rev_beta_same" <<'EOF'
[
  {"tag_name": "v0.1.0-beta.10-r2", "draft": false, "prerelease": true, "published_at": "2026-12-22T00:00:00Z", "assets": []},
  {"tag_name": "v0.1.0-beta.10", "draft": false, "prerelease": true, "published_at": "2026-12-20T00:00:00Z", "assets": []},
  {"tag_name": "v0.1.0-beta.2-r9", "draft": false, "prerelease": true, "published_at": "2026-12-21T00:00:00Z", "assets": []}
]
EOF

actual_beta_same="$(./scripts/resolve-release.py --repo rawvoid/luci-app-nimbus --spec latest-beta --releases-file "$mock_rev_beta_same" --format tag)"
if [ "$actual_beta_same" = "v0.1.0-beta.10-r2" ]; then
  pass "resolve-release.py orders v0.1.0-beta.10-r2 > v0.1.0-beta.10 > v0.1.0-beta.2-r9"
else
  fail "resolve-release.py beta.10-r2 precedence failed: expected v0.1.0-beta.10-r2, got '${actual_beta_same}'"
fi

# End-to-end manage-feeds.sh resolve / inject / record / install-apk / summary tests
mock_rel_dir="${tmp_dir}/mock_releases"
mkdir -p "$mock_rel_dir"

cat > "${mock_rel_dir}/vantage.json" <<'EOF'
[
  {"tag_name": "v1.4.2-rc.1", "draft": false, "prerelease": true, "published_at": "2026-12-20T12:00:00Z", "assets": []},
  {"tag_name": "v1.4.1", "draft": false, "prerelease": false, "published_at": "2026-12-20T10:34:07Z", "assets": []},
  {"tag_name": "1.3.10-test.1", "draft": false, "prerelease": true, "published_at": "2026-12-18T08:26:48Z", "assets": []}
]
EOF

cat > "${mock_rel_dir}/nimbus.json" <<'EOF'
[
  {"tag_name": "v0.2.0-beta.1", "draft": true, "prerelease": true, "published_at": "2026-12-21T00:00:00Z", "assets": []},
  {"tag_name": "v0.2.0-alpha.1", "draft": false, "prerelease": true, "published_at": "2026-12-20T00:00:00Z", "assets": []},
  {"tag_name": "v0.1.0-beta.10", "draft": false, "prerelease": true, "published_at": "2026-12-18T13:20:40Z", "assets": []},
  {"tag_name": "v0.1.0-beta.9", "draft": false, "prerelease": true, "published_at": "2026-12-17T10:00:00Z", "assets": []}
]
EOF

feeds_state="${tmp_dir}/feeds.state"
feeds_gh_env="${tmp_dir}/feeds_github_env"
: > "$feeds_gh_env"
if FEEDS_RELEASES_DIR="$mock_rel_dir" ./scripts/manage-feeds.sh resolve devices/n3160-i210/seed.config "$feeds_state" "$feeds_gh_env" >/dev/null && \
  grep -q '^vantage|Vantage|https://github.com/anothaDev/luci-theme-vantage.git|latest|v1.4.1||' "$feeds_state" && \
  grep -q '^nimbus|Nimbus|https://github.com/rawvoid/luci-app-nimbus.git|latest-beta|v0.1.0-beta.10||NIMBUS_PKG_VERSION|NIMBUS_PKG_RELEASE|0.1.0_beta10|1|' "$feeds_state" && \
  grep -qxF 'NIMBUS_PKG_VERSION=0.1.0_beta10' "$feeds_gh_env" && \
  grep -qxF 'NIMBUS_PKG_RELEASE=1' "$feeds_gh_env"; then
  pass "manage-feeds.sh resolves Vantage (v1.4.1) & Nimbus (v0.1.0-beta.10 -> 0.1.0_beta10-r1) into state & GITHUB_ENV"
else
  fail "manage-feeds.sh default resolve failed: $(cat "$feeds_state" 2>/dev/null || true)"
fi

# Verify multi-feed comma-separated FEED_VERSIONS overrides (pinned non-v tag + -r2 revision tag)
feeds_override_state="${tmp_dir}/feeds_override.state"
feeds_override_env="${tmp_dir}/feeds_override_env"
: > "$feeds_override_env"
if FEED_VERSIONS="vantage=1.3.10-test.1, nimbus=v0.1.0-beta.10-r2" \
  ./scripts/manage-feeds.sh resolve devices/redmi-ax6-stock/seed.config "$feeds_override_state" "$feeds_override_env" >/dev/null && \
  grep -q '^vantage|Vantage|.*|1.3.10-test.1|1.3.10-test.1||' "$feeds_override_state" && \
  grep -q '^nimbus|Nimbus|.*|v0.1.0-beta.10-r2|v0.1.0-beta.10-r2||NIMBUS_PKG_VERSION|NIMBUS_PKG_RELEASE|0.1.0_beta10|2|' "$feeds_override_state" && \
  grep -qxF 'NIMBUS_PKG_VERSION=0.1.0_beta10' "$feeds_override_env" && \
  grep -qxF 'NIMBUS_PKG_RELEASE=2' "$feeds_override_env"; then
  pass "manage-feeds.sh parses comma-separated FEED_VERSIONS overrides offline"
else
  fail "manage-feeds.sh FEED_VERSIONS override failed"
fi

# Verify seed.config without external feed packages writes empty state with zero API calls
mock_no_feeds_seed="${tmp_dir}/no-feeds.seed.config"
feeds_empty_state="${tmp_dir}/feeds_empty.state"
printf 'CONFIG_TARGET_x86_64=y\n' > "$mock_no_feeds_seed"
if ./scripts/manage-feeds.sh resolve "$mock_no_feeds_seed" "$feeds_empty_state" >/dev/null && \
  [ -f "$feeds_empty_state" ] && [ ! -s "$feeds_empty_state" ]; then
  pass "manage-feeds.sh skips all feeds cleanly without API calls when seed.config omits them"
else
  fail "manage-feeds.sh empty seed.config test failed"
fi

# Verify inject appends src-git lines safely even when feeds.conf.default lacks trailing newline
mock_feed_owrt="${tmp_dir}/mock_feed_owrt"
mkdir -p "${mock_feed_owrt}/feeds" "${mock_feed_owrt}/scripts"
printf 'src-git packages https://example.com/packages.git' > "${mock_feed_owrt}/feeds.conf.default"
if ./scripts/manage-feeds.sh inject "$mock_feed_owrt" "$feeds_state" >/dev/null && \
  grep -qxF 'src-git packages https://example.com/packages.git' "${mock_feed_owrt}/feeds.conf.default" && \
  grep -qxF 'src-git vantage https://github.com/anothaDev/luci-theme-vantage.git;v1.4.1' "${mock_feed_owrt}/feeds.conf.default" && \
  grep -qxF 'src-git nimbus https://github.com/rawvoid/luci-app-nimbus.git;v0.1.0-beta.10' "${mock_feed_owrt}/feeds.conf.default"; then
  pass "manage-feeds.sh inject appends src-git entries cleanly with newline guard"
else
  fail "manage-feeds.sh inject test failed"
fi

# MF-2 / MF-R1 regression test: nimbus=main pointing at tagged commit recomputes NIMBUS_PKG_VERSION/RELEASE,
# clears feeds/nimbus.tmp scan cache, and runs targeted 'feeds update -i nimbus'
mock_rec_owrt="${tmp_dir}/mock_rec_owrt"
mock_rec_seed="${tmp_dir}/mock_rec_nimbus_only.seed"
mock_rec_state="${tmp_dir}/mock_rec.state"
mock_rec_env="${tmp_dir}/mock_rec_gh_env"
mock_reindex_log="${tmp_dir}/mock_reindex.log"
printf 'CONFIG_PACKAGE_luci-app-nimbus=y\n' > "$mock_rec_seed"
: > "$mock_rec_env"
mkdir -p "${mock_rec_owrt}/feeds/nimbus" "${mock_rec_owrt}/feeds/nimbus.tmp/info" "${mock_rec_owrt}/scripts"
printf 'stale-scan-cache\n' > "${mock_rec_owrt}/feeds/nimbus.tmp/info/.packageinfo-nimbus"

git -C "${mock_rec_owrt}/feeds/nimbus" init -q
git -C "${mock_rec_owrt}/feeds/nimbus" config user.email "test@example.com"
git -C "${mock_rec_owrt}/feeds/nimbus" config user.name "Test"
printf 'hello\n' > "${mock_rec_owrt}/feeds/nimbus/README"
git -C "${mock_rec_owrt}/feeds/nimbus" add README
git -C "${mock_rec_owrt}/feeds/nimbus" commit -q -m "release commit"
git -C "${mock_rec_owrt}/feeds/nimbus" tag -a "v0.1.0-beta.10" -m "v0.1.0-beta.10"
expected_rec_sha="$(git -C "${mock_rec_owrt}/feeds/nimbus" rev-parse --short HEAD)"

cat > "${mock_rec_owrt}/scripts/feeds" <<EOF
#!/usr/bin/env sh
printf '%s|%s|%s\n' "\$*" "\${NIMBUS_PKG_VERSION:-}" "\${NIMBUS_PKG_RELEASE:-}" >> "${mock_reindex_log}"
EOF
chmod +x "${mock_rec_owrt}/scripts/feeds"

if FEED_VERSIONS="nimbus=main" ./scripts/manage-feeds.sh resolve "$mock_rec_seed" "$mock_rec_state" "$mock_rec_env" >/dev/null && \
  [ ! -s "$mock_rec_env" ] && \
  ./scripts/manage-feeds.sh record "$mock_rec_owrt" "$mock_rec_state" "$mock_rec_env" >/dev/null && \
  [ ! -e "${mock_rec_owrt}/feeds/nimbus.tmp" ] && \
  grep -qxF 'NIMBUS_PKG_VERSION=0.1.0_beta10' "$mock_rec_env" && \
  grep -qxF 'NIMBUS_PKG_RELEASE=1' "$mock_rec_env" && \
  grep -qxF 'update -i nimbus|0.1.0_beta10|1' "$mock_reindex_log" && \
  summary_rec="$(./scripts/manage-feeds.sh summary "$mock_rec_state")" && \
  grep -qxF -- "- **Nimbus Feed**: \`v0.1.0-beta.10\` (\`${expected_rec_sha}\`), pkg: \`0.1.0_beta10-r1\`" <<< "$summary_rec"; then
  pass "manage-feeds.sh record recomputes NIMBUS_PKG_VERSION/RELEASE on tagged main, purges scan cache, and runs targeted update -i"
else
  fail "manage-feeds.sh record tagged-main recomputation failed"
fi

# SI-R1 regression test: multi-tag commit preserves explicitly pinned tag (v0.1.0-beta.10-r2) without downgrading to v0.1.0-beta.10
git -C "${mock_rec_owrt}/feeds/nimbus" tag -a "v0.1.0-beta.10-r2" -m "v0.1.0-beta.10-r2"
rm -f "$mock_reindex_log"
: > "$mock_rec_env"
if FEED_VERSIONS="nimbus=v0.1.0-beta.10-r2" ./scripts/manage-feeds.sh resolve "$mock_rec_seed" "$mock_rec_state" "$mock_rec_env" >/dev/null && \
  ./scripts/manage-feeds.sh record "$mock_rec_owrt" "$mock_rec_state" "$mock_rec_env" >/dev/null && \
  [ ! -e "$mock_reindex_log" ] && \
  summary_multi="$(./scripts/manage-feeds.sh summary "$mock_rec_state")" && \
  grep -qxF -- "- **Nimbus Feed**: \`v0.1.0-beta.10-r2\` (\`${expected_rec_sha}\`), pkg: \`0.1.0_beta10-r2\`" <<< "$summary_multi"; then
  pass "manage-feeds.sh record preserves pinned tag v0.1.0-beta.10-r2 verbatim on multi-tag HEAD"
else
  fail "manage-feeds.sh record multi-tag preservation test failed"
fi

# Verify untagged main commit succeeds without spurious reindex and keeps pkg version empty
printf 'next\n' >> "${mock_rec_owrt}/feeds/nimbus/README"
git -C "${mock_rec_owrt}/feeds/nimbus" add README
git -C "${mock_rec_owrt}/feeds/nimbus" commit -q -m "untagged dev commit"
untagged_sha="$(git -C "${mock_rec_owrt}/feeds/nimbus" rev-parse --short HEAD)"
rm -f "$mock_reindex_log"
: > "$mock_rec_env"
if FEED_VERSIONS="nimbus=main" ./scripts/manage-feeds.sh resolve "$mock_rec_seed" "$mock_rec_state" "$mock_rec_env" >/dev/null && \
  ./scripts/manage-feeds.sh record "$mock_rec_owrt" "$mock_rec_state" "$mock_rec_env" >/dev/null 2>&1 && \
  [ ! -s "$mock_rec_env" ] && \
  [ ! -e "$mock_reindex_log" ] && \
  summary_untagged="$(./scripts/manage-feeds.sh summary "$mock_rec_state")" && \
  grep -qxF -- "- **Nimbus Feed**: \`main\` (\`${untagged_sha}\`)" <<< "$summary_untagged"; then
  pass "manage-feeds.sh record handles untagged branch commit cleanly without spurious re-index"
else
  fail "manage-feeds.sh record untagged branch test failed"
fi

# Verify record fails fast if feeds/<name>/.git is missing
rm -rf "${mock_rec_owrt}/feeds/nimbus"
if ./scripts/manage-feeds.sh record "$mock_rec_owrt" "$mock_rec_state" >/dev/null 2>&1; then
  fail "manage-feeds.sh record should fail when feeds/<name>/.git is missing"
else
  pass "manage-feeds.sh record fails fast when feeds/<name>/.git is missing"
fi

# SI-1 / install-apk end-to-end test: ROM key + repositories.d/<name>.list, source-only feed, unselected skip, atomic bad-SHA failure
mock_custom_feeds="${tmp_dir}/custom_feeds_dir"
mock_local_keys="${tmp_dir}/local_keys_dir"
mock_apk_owrt="${tmp_dir}/mock_apk_owrt"
mock_apk_seed="${tmp_dir}/mock_apk.seed"
mock_apk_state="${tmp_dir}/mock_apk.state"
mkdir -p "$mock_custom_feeds" "$mock_local_keys" "$mock_apk_owrt"
cp "$mock_pub_key" "${mock_local_keys}/custom-signing.pem"

cat > "${mock_custom_feeds}/withapk.env" <<EOF
FEED_TITLE="WithAPK"
FEED_REPO="https://github.com/org/withapk.git"
FEED_VERSION="v1.0.0"
FEED_PACKAGES="luci-app-withapk"
FEED_APK_KEY_NAME="custom-signing.pem"
FEED_APK_KEY_URL="https://org.github.io/withapk/custom-signing.pem"
FEED_APK_KEY_SHA256="${mock_pub_sha}"
FEED_APK_REPO_URL="https://org.github.io/withapk/packages.adb"
EOF

cat > "${mock_custom_feeds}/srconly.env" <<'EOF'
FEED_TITLE="SrcOnly"
FEED_REPO="https://github.com/org/srconly.git"
FEED_VERSION="v2.0.0"
FEED_PACKAGES="luci-app-srconly"
EOF

cat > "$mock_apk_seed" <<'EOF'
CONFIG_PACKAGE_luci-app-withapk=y
CONFIG_PACKAGE_luci-app-srconly=y
EOF
cp "$mock_apk_seed" "${mock_apk_owrt}/.config"

if FEEDS_DIR="$mock_custom_feeds" ./scripts/manage-feeds.sh validate >/dev/null && \
  FEEDS_DIR="$mock_custom_feeds" ./scripts/manage-feeds.sh resolve "$mock_apk_seed" "$mock_apk_state" >/dev/null && \
  ./scripts/manage-feeds.sh install-apk "$mock_apk_owrt" "$mock_apk_state" "$mock_local_keys" >/dev/null && \
  [ -f "${mock_apk_owrt}/files/etc/apk/keys/custom-signing.pem" ] && \
  cmp -s "$mock_pub_key" "${mock_apk_owrt}/files/etc/apk/keys/custom-signing.pem" && \
  [ -f "${mock_apk_owrt}/files/etc/apk/repositories.d/withapk.list" ] && \
  grep -qxF 'https://org.github.io/withapk/packages.adb' "${mock_apk_owrt}/files/etc/apk/repositories.d/withapk.list" && \
  [ ! -e "${mock_apk_owrt}/files/etc/apk/repositories.d/srconly.list" ] && \
  python3 -c 'import os, sys; sys.exit(0 if all((os.stat(p).st_mode & 0o777) == 0o644 for p in sys.argv[1:]) else 1)' \
    "${mock_apk_owrt}/files/etc/apk/keys/custom-signing.pem" \
    "${mock_apk_owrt}/files/etc/apk/repositories.d/withapk.list"; then
  pass "manage-feeds.sh supports source-only feeds and installs ROM APK key + repositories.d/<feed>.list (0644)"
else
  fail "manage-feeds.sh install-apk / source-only feed test failed"
fi

# Atomic failure on SHA-256 mismatch leaves neither key nor .list
mock_apk_bad_owrt="${tmp_dir}/mock_apk_bad_owrt"
mkdir -p "$mock_apk_bad_owrt"
cp "$mock_apk_seed" "${mock_apk_bad_owrt}/.config"
sed "s/${mock_pub_sha}/${bad_sha}/" "$mock_apk_state" > "${tmp_dir}/mock_apk_bad.state"
if ./scripts/manage-feeds.sh install-apk "$mock_apk_bad_owrt" "${tmp_dir}/mock_apk_bad.state" "$mock_local_keys" >/dev/null 2>&1 || \
  [ -e "${mock_apk_bad_owrt}/files/etc/apk/keys/custom-signing.pem" ] || \
  [ -e "${mock_apk_bad_owrt}/files/etc/apk/repositories.d/withapk.list" ]; then
  fail "manage-feeds.sh install-apk should leave no key or .list file on SHA-256 mismatch"
else
  pass "manage-feeds.sh install-apk leaves neither key nor .list file on SHA-256 mismatch"
fi

# FEED_VERSIONS parser negative tests
for bad_fv in \
  "unknown=v1.0.0" \
  "vantage" \
  "=v1.4.1" \
  "vantage=" \
  "vantage=v1.4.1," \
  ",vantage=v1.4.1" \
  "vantage=v1.4.1,,nimbus=main" \
  "vantage=v1.4.0,vantage=v1.4.1" \
  "nimbus=latest-bata" \
  "vantage=-foo" \
  "vantage=." \
  "vantage=foo//bar" \
  "vantage=../bad" \
  "vantage=v1.4.1."; do
  rc=0
  FEED_VERSIONS="$bad_fv" ./scripts/manage-feeds.sh validate >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 1 ]; then
    pass "manage-feeds.sh rejects invalid FEED_VERSIONS (exit 1): '${bad_fv}'"
  else
    fail "manage-feeds.sh expected exit 1 for invalid FEED_VERSIONS '${bad_fv}', got rc=${rc}"
  fi
done

# Malformed feed .env and cross-feed duplicate negative tests
mock_bad_feeds="${tmp_dir}/bad_feeds"
mkdir -p "$mock_bad_feeds"
while IFS='|' read -r bad_label bad_body; do
  bad_env="${mock_bad_feeds}/badfeed.env"
  printf '%b\n' "$bad_body" > "$bad_env"
  if ./scripts/manage-feeds.sh validate "$bad_env" >/dev/null 2>&1; then
    fail "manage-feeds.sh failed to reject invalid feed .env (${bad_label})"
  else
    pass "manage-feeds.sh rejects invalid feed .env: ${bad_label}"
  fi
done <<EOF
missing FEED_TITLE|FEED_REPO="https://github.com/org/repo.git"\nFEED_VERSION="v1.0.0"\nFEED_PACKAGES="pkg"
empty FEED_PACKAGES|FEED_TITLE="Test"\nFEED_REPO="https://github.com/org/repo.git"\nFEED_VERSION="v1.0.0"\nFEED_PACKAGES=""
partial FEED_APK fields|FEED_TITLE="Test"\nFEED_REPO="https://github.com/org/repo.git"\nFEED_VERSION="v1.0.0"\nFEED_PACKAGES="pkg"\nFEED_APK_KEY_NAME="a.pem"\nFEED_APK_KEY_URL="https://example.com/a.pem"
partial FEED_PKG_VAR|FEED_TITLE="Test"\nFEED_REPO="https://github.com/org/repo.git"\nFEED_VERSION="v1.0.0"\nFEED_PACKAGES="pkg"\nFEED_PKG_VERSION_VAR="FOO_VER"
reserved FEED_PKG_VAR|FEED_TITLE="Test"\nFEED_REPO="https://github.com/org/repo.git"\nFEED_VERSION="v1.0.0"\nFEED_PACKAGES="pkg"\nFEED_PKG_VERSION_VAR="GITHUB_ENV"\nFEED_PKG_RELEASE_VAR="FOO_REL"
traversal FEED_APK_KEY_NAME|FEED_TITLE="Test"\nFEED_REPO="https://github.com/org/repo.git"\nFEED_VERSION="v1.0.0"\nFEED_PACKAGES="pkg"\nFEED_APK_KEY_NAME="../evil.pem"\nFEED_APK_KEY_URL="https://example.com/a.pem"\nFEED_APK_KEY_SHA256="${mock_pub_sha}"\nFEED_APK_REPO_URL="https://example.com/packages.adb"
http FEED_APK_KEY_URL|FEED_TITLE="Test"\nFEED_REPO="https://github.com/org/repo.git"\nFEED_VERSION="v1.0.0"\nFEED_PACKAGES="pkg"\nFEED_APK_KEY_NAME="a.pem"\nFEED_APK_KEY_URL="http://example.com/a.pem"\nFEED_APK_KEY_SHA256="${mock_pub_sha}"\nFEED_APK_REPO_URL="https://example.com/packages.adb"
bad FEED_APK_KEY_SHA256|FEED_TITLE="Test"\nFEED_REPO="https://github.com/org/repo.git"\nFEED_VERSION="v1.0.0"\nFEED_PACKAGES="pkg"\nFEED_APK_KEY_NAME="a.pem"\nFEED_APK_KEY_URL="https://example.com/a.pem"\nFEED_APK_KEY_SHA256="not-hex"\nFEED_APK_REPO_URL="https://example.com/packages.adb"
EOF

mock_dup_feeds="${tmp_dir}/dup_feeds"
mkdir -p "$mock_dup_feeds"
cp "${mock_custom_feeds}/withapk.env" "${mock_dup_feeds}/feed1.env"
cp "${mock_custom_feeds}/withapk.env" "${mock_dup_feeds}/feed2.env"
if FEEDS_DIR="$mock_dup_feeds" ./scripts/manage-feeds.sh validate >/dev/null 2>&1; then
  fail "manage-feeds.sh should reject duplicate FEED_APK_KEY_NAME across feeds"
else
  pass "manage-feeds.sh rejects duplicate FEED_APK_KEY_NAME across feeds"
fi

if ./scripts/resolve-release.py --repo SagerNet/sing-box --spec latest-bata --validate-only >/dev/null 2>&1; then
  fail "resolve-release.py should reject unknown dynamic channel typo"
else
  pass "resolve-release.py rejects unknown dynamic channel typo"
fi

if ./scripts/resolve-release.py --repo SagerNet/sing-box --spec latest-beta --require-asset 'nonexistent-{version}.tar.gz' --releases-file "$mock_sb_releases" >/dev/null 2>&1; then
  fail "resolve-release.py should fail when no release has required asset"
else
  pass "resolve-release.py fails clearly when required asset is absent from all releases"
fi

mock_empty_releases="${tmp_dir}/empty-releases.json"
printf '[]\n' > "$mock_empty_releases"
if ./scripts/resolve-release.py --repo SagerNet/sing-box --spec latest --releases-file "$mock_empty_releases" >/dev/null 2>&1; then
  fail "resolve-release.py should fail on empty releases feed"
else
  pass "resolve-release.py fails clearly on empty releases feed"
fi

if ./scripts/resolve-release.py --repo SagerNet/sing-box --spec latest --require-asset 'bad-{unknown}.tar.gz' --validate-only >/dev/null 2>&1; then
  fail "resolve-release.py should reject unsupported asset placeholder"
else
  pass "resolve-release.py rejects unsupported asset placeholder"
fi

# In-process unit tests for pagination, gzip, transient retries, asset state, prerelease flags, and newline boundary guards
if python3 -B - <<'PY'
import contextlib
import gzip
import http.client
import importlib.util
import io
import json
import sys
import urllib.error
from pathlib import Path

spec = importlib.util.spec_from_file_location("resolve_release", Path("scripts/resolve-release.py"))
mod = importlib.util.module_from_spec(spec)
assert spec.loader is not None
spec.loader.exec_module(mod)

# 1. Trailing newline in tag_name, prerelease flag mismatches, and non-uploaded asset state
edge_releases = [
    {"tag_name": "v9.9.9\n", "draft": False, "prerelease": False, "assets": []},
    {"tag_name": "v2.0.0", "draft": False, "prerelease": True, "assets": []},
    {
        "tag_name": "v1.15.0-beta.5",
        "draft": False,
        "prerelease": False,
        "assets": [
            {
                "name": "app-1.15.0-beta.5.tar.gz",
                "state": "starter",
                "browser_download_url": "https://github.com/org/repo/releases/download/v1.15.0-beta.5/app-1.15.0-beta.5.tar.gz",
            }
        ],
    },
    {
        "tag_name": "v1.15.0-beta.4",
        "draft": False,
        "prerelease": False,
        "assets": [
            {
                "name": "app-1.15.0-beta.4.tar.gz",
                "state": "uploaded",
                "browser_download_url": "https://github.com/org/repo/releases/download/v1.15.0-beta.4/app-1.15.0-beta.4.tar.gz",
            }
        ],
    },
    {
        "tag_name": "v1.14.9",
        "draft": False,
        "prerelease": False,
        "assets": [
            {
                "name": "app-1.14.9.tar.gz",
                "state": "uploaded",
                "browser_download_url": "https://github.com/org/repo/releases/download/v1.14.9/app-1.14.9.tar.gz",
            }
        ],
    },
]
assert mod.select_from_releases("org/repo", "latest", edge_releases, None)["tag"] == "v1.14.9"
buf = io.StringIO()
with contextlib.redirect_stderr(buf):
    picked = mod.select_from_releases("org/repo", "latest-beta", edge_releases, "app-{version}.tar.gz")
assert picked["tag"] == "v1.15.0-beta.4"
assert buf.getvalue().count("NOTE: Skipping org/repo v1.15.0-beta.5") == 1

# 2. Multi-page pagination (page 1 has backport + alphas + asset-less beta, page 2 has higher SemVer v1.15.0)
#    plus gzip Content-Encoding, transient IncompleteRead / HTTP 500 retry, and deduplicated skip logs
page1 = [
    {"tag_name": "v1.16.0-alpha.1", "draft": False, "prerelease": True, "assets": []},
    {"tag_name": "v1.15.1-beta.1", "draft": False, "prerelease": True, "assets": []},
    {
        "tag_name": "v1.14.12",
        "draft": False,
        "prerelease": False,
        "assets": [
            {
                "name": "app-1.14.12.tar.gz",
                "state": "uploaded",
                "browser_download_url": "https://github.com/org/repo/releases/download/v1.14.12/app-1.14.12.tar.gz",
            }
        ],
    },
]
page2 = [
    {
        "tag_name": "v1.15.0",
        "draft": False,
        "prerelease": False,
        "assets": [
            {
                "name": "app-1.15.0.tar.gz",
                "state": "uploaded",
                "browser_download_url": "https://github.com/org/repo/releases/download/v1.15.0/app-1.15.0.tar.gz",
            }
        ],
    }
]


class FakeResp:
    def __init__(self, payload: bytes, headers: dict[str, str]):
        self._payload = payload
        self.headers = headers

    def read(self) -> bytes:
        return self._payload

    def __enter__(self):
        return self

    def __exit__(self, *args):
        return False


calls = {"p1": 0, "p2": 0}


def fake_urlopen(req, timeout=20):
    assert req.headers.get("Accept-encoding") == "gzip"
    url = req.full_url
    if "page=2" in url:
        calls["p2"] += 1
        if calls["p2"] == 1:
            raise http.client.IncompleteRead(b"partial")
        return FakeResp(gzip.compress(json.dumps(page2).encode("utf-8")), {"Content-Encoding": "gzip"})
    calls["p1"] += 1
    if calls["p1"] == 1:
        raise urllib.error.HTTPError(url, 500, "Internal Server Error", {}, io.BytesIO(b"boom"))
    return FakeResp(
        gzip.compress(json.dumps(page1).encode("utf-8")),
        {
            "Content-Encoding": "gzip",
            "Link": '<https://api.github.com/repos/org/repo/releases?per_page=100&page=2>; rel="next"',
        },
    )


orig_urlopen = mod.urllib.request.urlopen
orig_sleep = mod.time.sleep
try:
    mod.urllib.request.urlopen = fake_urlopen
    mod.time.sleep = lambda _s: None
    err_buf = io.StringIO()
    with contextlib.redirect_stderr(err_buf):
        res = mod.resolve_release("org/repo", "latest-beta", "app-{version}.tar.gz", None, 2, False)
    assert res["tag"] == "v1.15.0", res
    assert calls["p1"] == 2 and calls["p2"] == 2, calls
    assert err_buf.getvalue().count("NOTE: Skipping org/repo v1.15.1-beta.1") == 1, err_buf.getvalue()

    # Verify HTTP 403 with headers=None fails cleanly as ResolverError (no AttributeError)
    def fake_403(req, timeout=20):
        raise urllib.error.HTTPError(req.full_url, 403, "Forbidden", None, io.BytesIO(b"denied"))

    mod.urllib.request.urlopen = fake_403
    try:
        mod.resolve_release("org/repo", "latest", None, None, 2, False)
        raise AssertionError("Expected ResolverError on HTTP 403")
    except mod.ResolverError as exc:
        assert "HTTP 403" in str(exc)
finally:
    mod.urllib.request.urlopen = orig_urlopen
    mod.time.sleep = orig_sleep
PY
then
  pass "resolve-release.py passes multi-page SemVer, gzip, retry, asset state, prerelease & newline boundary tests"
else
  fail "resolve-release.py extended Python unit tests failed"
fi

printf '\n=== Repository check finished with %d failure(s) ===\n' "$failures"
if [ "$failures" -gt 0 ]; then
  exit 1
fi
