#!/usr/bin/env bash
# Download and verify the official Vantage APK repository signing public key.
# Usage:
#   ./scripts/fetch-vantage-key.sh verify <key_file> [expected_sha256]
#   ./scripts/fetch-vantage-key.sh install <dest_path> [source_url] [expected_sha256]

set -euo pipefail

DEFAULT_KEY_URL="https://anothadev.github.io/luci-theme-vantage/vantage-signing.pem"
DEFAULT_KEY_SHA256="c8a6c83eeb49ca2407932fb5e95785776128cef87db75ebaea0fe4171eee2157"

usage() {
  cat >&2 <<EOF
Usage:
  $0 verify <key_file> [expected_sha256]
  $0 install <dest_path> [source_url] [expected_sha256]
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
  local expected_sha256="${2:-$DEFAULT_KEY_SHA256}"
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

install_key() {
  local dest_path="${1:-}"
  local source_url="${2:-$DEFAULT_KEY_URL}"
  local expected_sha256="${3:-$DEFAULT_KEY_SHA256}"
  local tmp_key

  if [ -z "$dest_path" ]; then
    echo "ERROR: Destination path is required" >&2
    return 1
  fi

  tmp_key="$(mktemp)"
  if ! curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 60 \
      -o "$tmp_key" "$source_url"; then
    rm -f "$tmp_key"
    echo "ERROR: Failed to download Vantage signing key from ${source_url}" >&2
    return 1
  fi

  if ! verify_key "$tmp_key" "$expected_sha256"; then
    rm -f "$tmp_key"
    return 1
  fi

  mkdir -p "$(dirname "$dest_path")"
  cp "$tmp_key" "$dest_path"
  chmod 0644 "$dest_path"
  rm -f "$tmp_key"

  echo "Installed verified Vantage APK signing key to ${dest_path} (sha256: $(printf '%s' "$expected_sha256" | tr '[:upper:]' '[:lower:]'))"
}

if [ "$#" -lt 1 ]; then
  usage
fi

cmd="$1"
shift

case "$cmd" in
  verify)
    if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
      usage
    fi
    verify_key "$@"
    ;;
  install)
    if [ "$#" -lt 1 ] || [ "$#" -gt 3 ]; then
      usage
    fi
    install_key "$@"
    ;;
  *)
    usage
    ;;
esac
