#!/usr/bin/env bash
# Validate and resolve the centralized Vantage feed configuration.
#
# Usage:
#   ./scripts/resolve-vantage.sh validate [version_override]
#   ./scripts/resolve-vantage.sh resolve [seed_config]
#
# Optional environment variables:
#   VANTAGE_VERSION_OVERRIDE : Override VANTAGE_VERSION (channel policy or explicit tag)
#   VANTAGE_RELEASES_FILE    : Local GitHub Releases JSON fixture for offline testing
#   GITHUB_TOKEN             : Authenticated GitHub API token (recommended in CI)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
DEFAULTS_FILE="${REPO_ROOT}/common/vantage.env"
RESOLVER_SCRIPT="${SCRIPT_DIR}/resolve-release.py"

usage() {
  cat >&2 <<EOF
Usage:
  $0 validate [version_override]
  $0 resolve [seed_config]
EOF
  exit 1
}

trim() {
  local val="$1"
  val="${val#"${val%%[![:space:]]*}"}"
  val="${val%"${val##*[![:space:]]}"}"
  printf '%s' "$val"
}

load_and_validate() {
  local arg_override="${1:-}"

  if [ ! -f "$DEFAULTS_FILE" ]; then
    echo "ERROR: Missing Vantage config file: ${DEFAULTS_FILE}" >&2
    exit 1
  fi
  if [ ! -x "$RESOLVER_SCRIPT" ]; then
    echo "ERROR: Missing executable resolver script: ${RESOLVER_SCRIPT}" >&2
    exit 1
  fi

  VANTAGE_REPO=""
  VANTAGE_VERSION=""

  # shellcheck disable=SC1090
  source "$DEFAULTS_FILE"

  local override_raw
  override_raw="$(trim "$arg_override")"
  if [ -z "$override_raw" ]; then
    override_raw="$(trim "${VANTAGE_VERSION_OVERRIDE:-}")"
  fi

  RESOLVED_REPO="$(trim "${VANTAGE_REPO:-}")"
  RESOLVED_SPEC="$(trim "${override_raw:-${VANTAGE_VERSION:-}}")"

  if [ -z "$RESOLVED_REPO" ] || [[ "$RESOLVED_REPO" != https://github.com/* ]]; then
    echo "ERROR: VANTAGE_REPO must be an https://github.com/... URL in ${DEFAULTS_FILE}" >&2
    exit 1
  fi
  if [ -z "$RESOLVED_SPEC" ]; then
    echo "ERROR: VANTAGE_VERSION is empty in ${DEFAULTS_FILE}" >&2
    exit 1
  fi
  if [[ "$RESOLVED_REPO" == *[[:space:]\;]* ]]; then
    echo "ERROR: Invalid VANTAGE_REPO '${RESOLVED_REPO}'" >&2
    exit 1
  fi

  "$RESOLVER_SCRIPT" \
    --repo="$RESOLVED_REPO" \
    --spec="$RESOLVED_SPEC" \
    --validate-only >/dev/null
}

cmd_validate() {
  if [ "$#" -gt 1 ]; then
    usage
  fi
  load_and_validate "${1:-}"
}

cmd_resolve() {
  if [ "$#" -gt 1 ]; then
    usage
  fi
  local seed_config="${1:-}"

  load_and_validate ""

  if [ -n "$seed_config" ]; then
    if [ ! -f "$seed_config" ]; then
      echo "ERROR: seed.config not found: ${seed_config}" >&2
      exit 1
    fi
    if ! grep -Eq '^CONFIG_PACKAGE_luci-(theme|app)-vantage=y$' "$seed_config"; then
      cat <<EOF
VANTAGE_ENABLED=false
VANTAGE_REPO=${RESOLVED_REPO}
VANTAGE_VERSION_SPEC=${RESOLVED_SPEC}
VANTAGE_REF=
EOF
      return 0
    fi
  fi

  local -a resolver_args=(
    "--repo=${RESOLVED_REPO}"
    "--spec=${RESOLVED_SPEC}"
    "--format=tag"
  )
  if [ -n "${VANTAGE_RELEASES_FILE:-}" ]; then
    resolver_args+=("--releases-file=${VANTAGE_RELEASES_FILE}")
  fi

  local resolved_tag
  resolved_tag="$("$RESOLVER_SCRIPT" "${resolver_args[@]}")"

  if [ -z "$resolved_tag" ]; then
    echo "ERROR: Failed to resolve Vantage release tag for spec '${RESOLVED_SPEC}'" >&2
    exit 1
  fi

  cat <<EOF
VANTAGE_ENABLED=true
VANTAGE_REPO=${RESOLVED_REPO}
VANTAGE_VERSION_SPEC=${RESOLVED_SPEC}
VANTAGE_REF=${resolved_tag}
EOF
}

[ "$#" -ge 1 ] || usage
subcmd="$1"
shift
case "$subcmd" in
  validate) cmd_validate "$@" ;;
  resolve)  cmd_resolve "$@" ;;
  *)        usage ;;
esac
