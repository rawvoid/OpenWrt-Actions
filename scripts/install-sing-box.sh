#!/usr/bin/env bash
# Unified sing-box resolver & installer supporting two per-device modes:
#   - release : Download official static musl tarball from GitHub Releases (full features + naive)
#   - source  : Cross-compile pure-Go static binary from source with custom build tags
#
# Usage:
#   ./scripts/install-sing-box.sh resolve <device.env>
#   ./scripts/install-sing-box.sh install <device.env> <rootfs_files_dir> [github_env_file] [release_url_override]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
DEFAULTS_FILE="${REPO_ROOT}/common/sing-box.env"

# Internal OpenWrt / Go 1.23+ build constants
RELEASE_LIBC="musl"
COMPAT_TAGS="badlinkname,tfogo_checklinkname0"
WORK_DIR=""

cleanup() {
  if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
    rm -rf "$WORK_DIR"
  fi
}
trap cleanup EXIT

usage() {
  echo "Usage:" >&2
  echo "  $0 resolve <device.env>" >&2
  echo "  $0 install <device.env> <rootfs_files_dir> [github_env_file] [release_url_override]" >&2
  exit 1
}

merge_tags() {
  local combined="${1},${2}"
  local out="" item
  local -a items=()
  IFS=',' read -r -a items <<< "$combined"
  for item in "${items[@]}"; do
    item="${item#"${item%%[![:space:]]*}"}"
    item="${item%"${item##*[![:space:]]}"}"
    [ -n "$item" ] || continue
    if [[ ! "$item" =~ ^[A-Za-z0-9_]+$ ]]; then
      echo "ERROR: Invalid Go build tag '${item}'" >&2
      exit 1
    fi
    case ",${out}," in
      *",${item},"*) ;;
      *) out="${out:+${out},}${item}" ;;
    esac
  done
  printf '%s' "$out"
}

verify_elf() {
  local bin_path="$1"
  local expected_arch="$2"
  if [ ! -s "$bin_path" ]; then
    echo "ERROR: Staged sing-box binary is missing or empty: ${bin_path}" >&2
    exit 1
  fi

  local header magic ei_class e_machine expected_machine
  header="$(od -An -tx1 -N20 "$bin_path" | tr -d ' \n')"
  magic="${header:0:8}"
  ei_class="${header:8:2}"
  e_machine="${header:36:4}"

  if [ "$magic" != "7f454c46" ]; then
    echo "ERROR: File is not a valid ELF binary (magic=${magic}): ${bin_path}" >&2
    exit 1
  fi
  if [ "$ei_class" != "02" ]; then
    echo "ERROR: Expected 64-bit ELF binary (EI_CLASS=${ei_class}): ${bin_path}" >&2
    exit 1
  fi

  case "$expected_arch" in
    amd64) expected_machine="3e00" ;;
    arm64) expected_machine="b700" ;;
    *)
      echo "ERROR: Unsupported SINGBOX_GOARCH '${expected_arch}' (expected 'amd64' or 'arm64')" >&2
      exit 1
      ;;
  esac

  if [ "$e_machine" != "$expected_machine" ]; then
    echo "ERROR: ELF architecture mismatch for ${expected_arch} (expected e_machine=${expected_machine}, got ${e_machine}): ${bin_path}" >&2
    exit 1
  fi
}

load_config() {
  local device_env="$1"

  if [ ! -f "$DEFAULTS_FILE" ] || [ ! -f "$device_env" ]; then
    echo "ERROR: Missing config file (${DEFAULTS_FILE} or ${device_env})" >&2
    exit 1
  fi

  SINGBOX_REPO=""
  SINGBOX_VERSION=""
  SINGBOX_GO_VERSION=""
  SINGBOX_INSTALL_PATH=""
  SINGBOX_ENABLED="false"
  SINGBOX_MODE=""
  SINGBOX_GOARCH=""
  SINGBOX_BUILD_TAGS=""

  # shellcheck disable=SC1090
  source "$DEFAULTS_FILE"
  # shellcheck disable=SC1090
  source "$device_env"

  local raw_version="${SINGBOX_VERSION:-}"
  if [ -z "$raw_version" ] || [[ ! "$raw_version" =~ ^[A-Za-z0-9._/-]+$ ]] || [[ "$raw_version" == *..* ]]; then
    echo "ERROR: Invalid or empty SINGBOX_VERSION '${raw_version}' in ${DEFAULTS_FILE}" >&2
    exit 1
  fi

  if [[ "$raw_version" =~ ^v([0-9]+\.[0-9]+.*)$ ]]; then
    RESOLVED_VERSION="${BASH_REMATCH[1]}"
    RESOLVED_GIT_REF="v${RESOLVED_VERSION}"
  elif [[ "$raw_version" =~ ^[0-9]+\.[0-9]+ ]]; then
    RESOLVED_VERSION="${raw_version}"
    RESOLVED_GIT_REF="v${RESOLVED_VERSION}"
  else
    RESOLVED_VERSION="${raw_version}"
    RESOLVED_GIT_REF="${raw_version}"
  fi

  RESOLVED_ENABLED="${SINGBOX_ENABLED:-false}"
  case "$RESOLVED_ENABLED" in
    true|false) ;;
    *)
      echo "ERROR: Invalid SINGBOX_ENABLED '${RESOLVED_ENABLED}' in ${device_env} (expected 'true' or 'false')" >&2
      exit 1
      ;;
  esac

  RESOLVED_MODE="${SINGBOX_MODE:-source}"
  RESOLVED_REPO="${SINGBOX_REPO:-}"
  RESOLVED_GO_VERSION="${SINGBOX_GO_VERSION:-1.27}"
  RESOLVED_GOARCH="${SINGBOX_GOARCH:-}"
  RESOLVED_INSTALL_PATH="${SINGBOX_INSTALL_PATH:-/usr/sbin/sing-box}"
  RESOLVED_RELEASE_ASSET=""
  RESOLVED_RELEASE_URL=""
  RESOLVED_TAGS=""

  [ "$RESOLVED_ENABLED" = "true" ] || return 0

  if [ -z "$RESOLVED_REPO" ] || [ -z "$RESOLVED_GOARCH" ]; then
    echo "ERROR: SINGBOX_REPO and SINGBOX_GOARCH are required when SINGBOX_ENABLED=true" >&2
    exit 1
  fi
  case "$RESOLVED_GOARCH" in
    amd64|arm64) ;;
    *)
      echo "ERROR: Unsupported SINGBOX_GOARCH '${RESOLVED_GOARCH}' in ${device_env} (expected 'amd64' or 'arm64')" >&2
      exit 1
      ;;
  esac
  if [[ "$RESOLVED_INSTALL_PATH" != /* ]] || [[ "$RESOLVED_INSTALL_PATH" == */ ]] || [[ "$RESOLVED_INSTALL_PATH" == *..* ]]; then
    echo "ERROR: SINGBOX_INSTALL_PATH must be a clean absolute file path: '${RESOLVED_INSTALL_PATH}'" >&2
    exit 1
  fi

  case "$RESOLVED_MODE" in
    release)
      if [[ "$RESOLVED_VERSION" == */* ]]; then
        echo "ERROR: SINGBOX_VERSION '${RESOLVED_VERSION}' cannot contain '/' in release mode" >&2
        exit 1
      fi
      local repo_base="${RESOLVED_REPO%.git}"
      RESOLVED_RELEASE_ASSET="sing-box-${RESOLVED_VERSION}-linux-${RESOLVED_GOARCH}-${RELEASE_LIBC}.tar.gz"
      RESOLVED_RELEASE_URL="${repo_base}/releases/download/${RESOLVED_GIT_REF}/${RESOLVED_RELEASE_ASSET}"
      ;;
    source)
      RESOLVED_TAGS="$(merge_tags "${SINGBOX_BUILD_TAGS:-}" "$COMPAT_TAGS")"
      ;;
    *)
      echo "ERROR: Unsupported SINGBOX_MODE '${RESOLVED_MODE}' in ${device_env} (expected 'release' or 'source')" >&2
      exit 1
      ;;
  esac
}

cmd_resolve() {
  [ "$#" -eq 1 ] || usage
  load_config "$1"
  cat <<EOF
SINGBOX_ENABLED=${RESOLVED_ENABLED}
SINGBOX_MODE=${RESOLVED_MODE}
SINGBOX_VERSION=${RESOLVED_VERSION}
SINGBOX_GO_VERSION=${RESOLVED_GO_VERSION}
SINGBOX_GOARCH=${RESOLVED_GOARCH}
SINGBOX_INSTALL_PATH=${RESOLVED_INSTALL_PATH}
SINGBOX_RELEASE_ASSET=${RESOLVED_RELEASE_ASSET}
SINGBOX_EFFECTIVE_TAGS=${RESOLVED_TAGS}
EOF
}

stage_from_release() {
  local staged_bin="$1"
  local url_override="$2"
  local download_url="${url_override:-$RESOLVED_RELEASE_URL}"
  local tarball="${WORK_DIR}/${RESOLVED_RELEASE_ASSET}"

  echo "=== Installing sing-box ${RESOLVED_VERSION} from official release ==="
  echo "  Asset       : ${RESOLVED_RELEASE_ASSET}"
  echo "  URL         : ${download_url}"
  echo "  Install path: ${RESOLVED_INSTALL_PATH}"

  curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 300 \
    "$download_url" -o "$tarball"
  mkdir -p "${WORK_DIR}/extract"
  tar -xzf "$tarball" -C "${WORK_DIR}/extract"

  local extracted_bin="" candidate
  while IFS= read -r candidate; do
    extracted_bin="$candidate"
    break
  done < <(find "${WORK_DIR}/extract" -type f -name 'sing-box')

  if [ -z "$extracted_bin" ] || [ ! -f "$extracted_bin" ]; then
    echo "ERROR: 'sing-box' binary not found inside ${RESOLVED_RELEASE_ASSET}" >&2
    exit 1
  fi

  cp -f "$extracted_bin" "$staged_bin"
}

stage_from_source() {
  local staged_bin="$1"

  if ! command -v go >/dev/null 2>&1; then
    echo "ERROR: 'go' toolchain not found in PATH" >&2
    exit 1
  fi

  echo "=== Building sing-box ${RESOLVED_VERSION} (${RESOLVED_GIT_REF}) from source ==="
  echo "  Repo        : ${RESOLVED_REPO}"
  echo "  Target      : linux/${RESOLVED_GOARCH} (CGO_ENABLED=0)"
  echo "  Build tags  : ${RESOLVED_TAGS}"
  echo "  Install path: ${RESOLVED_INSTALL_PATH}"

  git clone --depth 1 --branch "${RESOLVED_GIT_REF}" --single-branch "${RESOLVED_REPO}" "${WORK_DIR}/src"

  local commit_sha go_mod upstream_ldflags ldflags go_ver
  commit_sha="$(git -C "${WORK_DIR}/src" rev-parse --short HEAD)"
  go_mod="$(awk '$1 == "module" { print $2; exit }' "${WORK_DIR}/src/go.mod")"
  if [ -z "$go_mod" ]; then
    echo "ERROR: Failed to parse Go module path from ${WORK_DIR}/src/go.mod" >&2
    exit 1
  fi

  upstream_ldflags=""
  if [ -s "${WORK_DIR}/src/release/LDFLAGS" ]; then
    upstream_ldflags="$(tr '\r\n' ' ' < "${WORK_DIR}/src/release/LDFLAGS" | awk '{$1=$1; print}')"
  fi
  : "${upstream_ldflags:=-checklinkname=0}"

  go_ver="$(cd "${WORK_DIR}/src" && GOTOOLCHAIN=auto go version)"
  echo "  Commit      : ${commit_sha}"
  echo "  Go toolchain: ${go_ver}"
  echo "  Upstream ld : ${upstream_ldflags}"

  ldflags="-s -w -buildid= ${upstream_ldflags} -X ${go_mod}/constant.Version=${RESOLVED_VERSION}"
  (
    cd "${WORK_DIR}/src"
    GOTOOLCHAIN=auto CGO_ENABLED=0 GOOS=linux GOARCH="${RESOLVED_GOARCH}" \
      go build -v -trimpath \
      -tags "${RESOLVED_TAGS}" \
      -ldflags "${ldflags}" \
      -o "${staged_bin}" \
      ./cmd/sing-box
  )

  STAGED_COMMIT="${commit_sha}"
}

cmd_install() {
  if [ "$#" -lt 2 ] || [ "$#" -gt 4 ]; then
    usage
  fi
  local device_env="$1"
  local rootfs_dir="$2"
  local env_out="${3:-}"
  local url_override="${4:-}"

  load_config "$device_env"
  if [ "$RESOLVED_ENABLED" != "true" ]; then
    echo "sing-box is disabled for ${device_env}; skipping."
    return 0
  fi

  WORK_DIR="$(mktemp -d)"
  STAGED_COMMIT=""
  local staged_bin="${WORK_DIR}/sing-box.staged"

  case "$RESOLVED_MODE" in
    release) stage_from_release "$staged_bin" "$url_override" ;;
    source)  stage_from_source "$staged_bin" ;;
  esac

  chmod 0755 "$staged_bin"
  verify_elf "$staged_bin" "$RESOLVED_GOARCH"

  # Smoke-test the staged binary when running on a matching Linux host architecture (skip synthetic url_override tests)
  if [ -z "$url_override" ] && [ "$(uname -s)" = "Linux" ]; then
    local host_arch
    host_arch="$(uname -m)"
    if { [ "$host_arch" = "x86_64" ] && [ "$RESOLVED_GOARCH" = "amd64" ]; } || \
       { [ "$host_arch" = "aarch64" ] && [ "$RESOLVED_GOARCH" = "arm64" ]; }; then
      "$staged_bin" version
    fi
  fi

  # Normalize rootfs_dir and install atomically only after all validations succeed
  mkdir -p "$rootfs_dir"
  rootfs_dir="$(cd "$rootfs_dir" && pwd)"
  local dest_bin="${rootfs_dir}/${RESOLVED_INSTALL_PATH#/}"
  mkdir -p "$(dirname "$dest_bin")"
  cp -f "$staged_bin" "$dest_bin"
  chmod 0755 "$dest_bin"

  local size_bytes size_mib
  size_bytes="$(wc -c < "$dest_bin" | tr -d ' ')"
  size_mib="$(awk -v b="$size_bytes" 'BEGIN { printf "%.2f MiB", b / 1048576 }')"
  echo "=== Ready: ${dest_bin} (${size_mib}, ${size_bytes} bytes) ==="

  if [ -n "$env_out" ]; then
    if [ -n "$STAGED_COMMIT" ]; then
      echo "SINGBOX_COMMIT=${STAGED_COMMIT}" >> "$env_out"
    fi
    echo "SINGBOX_BINARY_SIZE=${size_mib}" >> "$env_out"
  fi
}

[ "$#" -ge 1 ] || usage
subcmd="$1"
shift
case "$subcmd" in
  resolve) cmd_resolve "$@" ;;
  install) cmd_install "$@" ;;
  *)       usage ;;
esac
