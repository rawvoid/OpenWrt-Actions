#!/usr/bin/env bash
# Download and verify an APK repository signing public key with SHA-256 pinning.
# Usage:
#   ./scripts/fetch-apk-key.sh verify <key_file> <expected_sha256>
#   ./scripts/fetch-apk-key.sh install <dest_path> <source_url> <expected_sha256>

set -euo pipefail

usage() {
  cat >&2 <<EOF
Usage:
  $0 verify <key_file> <expected_sha256>
  $0 install <dest_path> <source_url> <expected_sha256>
EOF
  exit 1
}

sha256_file() {
  local path="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$path" | awk '{print $1}'
  else
    shasum -a 256 "$path" | awk '{print $1}'
  fi
}

verify_key() {
  local key_file="${1:-}"
  local expected_sha256="${2:-}"
  local expected_lower actual_sha256

  if [ ! -s "$key_file" ]; then
    echo "ERROR: Signing key file not found or empty: ${key_file}" >&2
    return 1
  fi

  if ! [[ "$expected_sha256" =~ ^[0-9a-fA-F]{64}$ ]]; then
    echo "ERROR: Invalid expected SHA-256 digest: '${expected_sha256}'" >&2
    return 1
  fi

  if grep -Fq 'PRIVATE KEY' "$key_file"; then
    echo "ERROR: Refusing file containing private key material: ${key_file}" >&2
    return 1
  fi

  if ! grep -Fq -- '-----BEGIN PUBLIC KEY-----' "$key_file" || \
     ! grep -Fq -- '-----END PUBLIC KEY-----' "$key_file"; then
    echo "ERROR: Signing key does not appear to be a PEM public key: ${key_file}" >&2
    return 1
  fi

  expected_lower="$(printf '%s' "$expected_sha256" | tr '[:upper:]' '[:lower:]')"
  actual_sha256="$(sha256_file "$key_file" | tr '[:upper:]' '[:lower:]')"

  if [ "$actual_sha256" != "$expected_lower" ]; then
    echo "ERROR: Signing key SHA-256 mismatch for ${key_file}" >&2
    echo "  Expected: ${expected_lower}" >&2
    echo "  Actual:   ${actual_sha256}" >&2
    return 1
  fi
}

TMP_KEY=""
STAGED_KEY=""

cleanup_tmp() {
  if [ -n "${TMP_KEY:-}" ]; then
    rm -f "$TMP_KEY"
  fi
  if [ -n "${STAGED_KEY:-}" ]; then
    rm -f "$STAGED_KEY"
  fi
}

install_key() {
  local dest_path="${1:-}"
  local source_url="${2:-}"
  local expected_sha256="${3:-}"
  local dest_dir

  if [ -z "$dest_path" ] || [ -z "$source_url" ] || [ -z "$expected_sha256" ]; then
    usage
  fi

  if [ -d "$dest_path" ] || [[ "$dest_path" == */ ]]; then
    echo "ERROR: Destination path must be a file path, not a directory: ${dest_path}" >&2
    return 1
  fi

  if ! [[ "$source_url" == https://* || "$source_url" == file://* ]]; then
    echo "ERROR: Signing key source URL must use https:// or file://: ${source_url}" >&2
    return 1
  fi

  if ! [[ "$expected_sha256" =~ ^[0-9a-fA-F]{64}$ ]]; then
    echo "ERROR: Invalid expected SHA-256 digest: '${expected_sha256}'" >&2
    return 1
  fi

  trap cleanup_tmp EXIT
  TMP_KEY="$(mktemp)"

  if ! curl -fsSL --proto '=https,file' --proto-redir '=https' \
      --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 60 \
      -o "$TMP_KEY" "$source_url"; then
    echo "ERROR: Failed to download APK signing key from ${source_url}" >&2
    return 1
  fi

  if ! verify_key "$TMP_KEY" "$expected_sha256"; then
    return 1
  fi

  dest_dir="$(dirname "$dest_path")"
  mkdir -p "$dest_dir"
  STAGED_KEY="$(mktemp "${dest_dir}/.apk-key.tmp.XXXXXX")"

  cp "$TMP_KEY" "$STAGED_KEY"
  chmod 0644 "$STAGED_KEY"
  mv -f "$STAGED_KEY" "$dest_path"
  STAGED_KEY=""
  rm -f "$TMP_KEY"
  TMP_KEY=""
  trap - EXIT

  echo "Installed verified APK signing key to ${dest_path} (sha256: $(printf '%s' "$expected_sha256" | tr '[:upper:]' '[:lower:]'))"
}

if [ "$#" -lt 1 ]; then
  usage
fi

cmd="$1"
shift

case "$cmd" in
  verify)
    if [ "$#" -ne 2 ]; then
      usage
    fi
    verify_key "$@"
    ;;
  install)
    if [ "$#" -ne 3 ]; then
      usage
    fi
    install_key "$@"
    ;;
  *)
    usage
    ;;
esac
