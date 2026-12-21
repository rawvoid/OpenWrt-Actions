#!/usr/bin/env bash
# Data-driven manager for external OpenWrt Git feeds declared under common/feeds/*.env.
#
# Adding a new external OpenWrt plugin/theme feed requires only creating
# common/feeds/<name>.env and selecting its packages in the target seed.config.
#
# Usage:
#   ./scripts/manage-feeds.sh validate [feed_file] [spec_override]
#   ./scripts/manage-feeds.sh resolve <seed_config> <state_file> [github_env]
#   ./scripts/manage-feeds.sh inject <openwrt_dir> <state_file>
#   ./scripts/manage-feeds.sh record <openwrt_dir> <state_file> [github_env]
#   ./scripts/manage-feeds.sh install-apk <openwrt_dir> <state_file> [local_keys_dir]
#   ./scripts/manage-feeds.sh summary <state_file>
#
# Optional environment variables:
#   FEED_VERSIONS      : Comma-separated overrides (e.g. "vantage=v1.4.1,nimbus=main")
#   FEEDS_DIR          : Override feed definitions directory (default: common/feeds)
#   FEEDS_RELEASES_DIR : Directory of <name>.json GitHub Releases fixtures for offline tests
#   GITHUB_TOKEN       : Authenticated GitHub API token (recommended in CI)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
FEEDS_DIR="${FEEDS_DIR:-${REPO_ROOT}/common/feeds}"
RESOLVER_SCRIPT="${SCRIPT_DIR}/resolve-release.py"
KEY_FETCH_SCRIPT="${SCRIPT_DIR}/fetch-apk-key.sh"

TMP_STATE=""
TMP_LIST=""

cleanup_tmp() {
  if [ -n "${TMP_STATE:-}" ]; then
    rm -f "$TMP_STATE"
  fi
  if [ -n "${TMP_LIST:-}" ]; then
    rm -f "$TMP_LIST"
  fi
}
trap cleanup_tmp EXIT

usage() {
  cat >&2 <<EOF
Usage:
  $0 validate [feed_file] [spec_override]
  $0 resolve <seed_config> <state_file> [github_env]
  $0 inject <openwrt_dir> <state_file>
  $0 record <openwrt_dir> <state_file> [github_env]
  $0 install-apk <openwrt_dir> <state_file> [local_keys_dir]
  $0 summary <state_file>
EOF
  exit 1
}

trim() {
  local val="$1"
  val="${val#"${val%%[![:space:]]*}"}"
  val="${val%"${val##*[![:space:]]}"}"
  printf '%s' "$val"
}

check_safe_field() {
  local val="$1"
  local label="$2"
  if [[ "$val" == *$'\n'* || "$val" == *$'\r'* ]]; then
    echo "ERROR: ${label} must not contain newline characters" >&2
    exit 1
  fi
  if [[ "$val" == *"|"* ]]; then
    echo "ERROR: ${label} must not contain '|' delimiter character" >&2
    exit 1
  fi
}

check_pkg_env_var() {
  local var_name="$1"
  local label="$2"
  if ! [[ "$var_name" =~ ^[A-Z][A-Z0-9_]*$ ]]; then
    echo "ERROR: ${label} must be an uppercase shell identifier: '${var_name}'" >&2
    exit 1
  fi
  case "$var_name" in
    GITHUB_*|RUNNER_*|FEED_*|FEEDS_*|PATH|HOME|SHELL|IFS|PWD|USER|TERM|LD_*|TMPDIR)
      echo "ERROR: ${label} uses a reserved environment variable name: '${var_name}'" >&2
      exit 1
      ;;
  esac
}

derive_pkg_version() {
  local ref="$1"
  DERIVED_PKG_VERSION=""
  DERIVED_PKG_RELEASE=""

  # Aligns SemVer tags (vX.Y.Z, vX.Y.Z-beta.N, optional -rM) with OpenWrt apk versioning.
  local tag_re='^v([0-9]+\.[0-9]+\.[0-9]+)(-(alpha|beta|pre|rc)(\.?([0-9]+))?)?(-r([0-9]+))?$'
  if [[ "$ref" =~ $tag_re ]]; then
    local base="${BASH_REMATCH[1]}"
    local pre_kind="${BASH_REMATCH[3]:-}"
    local pre_num="${BASH_REMATCH[5]:-}"
    local pkg_rel="${BASH_REMATCH[7]:-}"
    DERIVED_PKG_RELEASE="${pkg_rel:-1}"
    if [ -n "$pre_kind" ]; then
      DERIVED_PKG_VERSION="${base}_${pre_kind}${pre_num}"
    else
      DERIVED_PKG_VERSION="${base}"
    fi
  fi
}

list_feed_files() {
  FEED_FILES=()
  if [ ! -d "$FEEDS_DIR" ]; then
    echo "ERROR: Feeds directory not found: ${FEEDS_DIR}" >&2
    exit 1
  fi
  local f
  while IFS= read -r f; do
    [ -n "$f" ] && FEED_FILES+=("$f")
  done < <(find "$FEEDS_DIR" -maxdepth 1 -type f -name '*.env' | sort)
  if [ "${#FEED_FILES[@]}" -eq 0 ]; then
    echo "ERROR: No *.env feed definitions found in ${FEEDS_DIR}" >&2
    exit 1
  fi
}

load_feed_file() {
  local feed_file="$1"
  local spec_override="${2:-}"

  if [ ! -f "$feed_file" ]; then
    echo "ERROR: Feed config file not found: ${feed_file}" >&2
    exit 1
  fi
  if [[ "$feed_file" != *.env ]]; then
    echo "ERROR: Feed config file must have .env extension: ${feed_file}" >&2
    exit 1
  fi
  if [ ! -x "$RESOLVER_SCRIPT" ]; then
    echo "ERROR: Missing executable resolver script: ${RESOLVER_SCRIPT}" >&2
    exit 1
  fi

  local name
  name="$(basename "$feed_file" .env)"
  if ! [[ "$name" =~ ^[a-z][a-z0-9_-]*$ ]]; then
    echo "ERROR: Invalid feed filename '${name}.env' (must match ^[a-z][a-z0-9_-]*$)" >&2
    exit 1
  fi

  FEED_TITLE=""
  FEED_REPO=""
  FEED_VERSION=""
  FEED_PACKAGES=""
  FEED_PKG_VERSION_VAR=""
  FEED_PKG_RELEASE_VAR=""
  FEED_APK_KEY_NAME=""
  FEED_APK_KEY_URL=""
  FEED_APK_KEY_SHA256=""
  FEED_APK_REPO_URL=""

  # shellcheck disable=SC1090
  source "$feed_file"

  check_safe_field "${FEED_TITLE:-}" "${feed_file}: FEED_TITLE"
  check_safe_field "${FEED_REPO:-}" "${feed_file}: FEED_REPO"
  check_safe_field "${FEED_VERSION:-}" "${feed_file}: FEED_VERSION"
  check_safe_field "${spec_override}" "${name}: version override"
  check_safe_field "${FEED_PACKAGES:-}" "${feed_file}: FEED_PACKAGES"
  check_safe_field "${FEED_PKG_VERSION_VAR:-}" "${feed_file}: FEED_PKG_VERSION_VAR"
  check_safe_field "${FEED_PKG_RELEASE_VAR:-}" "${feed_file}: FEED_PKG_RELEASE_VAR"
  check_safe_field "${FEED_APK_KEY_NAME:-}" "${feed_file}: FEED_APK_KEY_NAME"
  check_safe_field "${FEED_APK_KEY_URL:-}" "${feed_file}: FEED_APK_KEY_URL"
  check_safe_field "${FEED_APK_KEY_SHA256:-}" "${feed_file}: FEED_APK_KEY_SHA256"
  check_safe_field "${FEED_APK_REPO_URL:-}" "${feed_file}: FEED_APK_REPO_URL"

  local clean_override
  clean_override="$(trim "$spec_override")"

  F_NAME="$name"
  F_TITLE="$(trim "${FEED_TITLE:-}")"
  F_REPO="$(trim "${FEED_REPO:-}")"
  F_SPEC="$(trim "${clean_override:-${FEED_VERSION:-}}")"
  F_PKG_VER_VAR="$(trim "${FEED_PKG_VERSION_VAR:-}")"
  F_PKG_REL_VAR="$(trim "${FEED_PKG_RELEASE_VAR:-}")"
  F_APK_KEY_NAME="$(trim "${FEED_APK_KEY_NAME:-}")"
  F_APK_KEY_URL="$(trim "${FEED_APK_KEY_URL:-}")"
  F_APK_KEY_SHA256="$(printf '%s' "$(trim "${FEED_APK_KEY_SHA256:-}")" | tr '[:upper:]' '[:lower:]')"
  F_APK_REPO_URL="$(trim "${FEED_APK_REPO_URL:-}")"

  if [ -z "$F_TITLE" ]; then
    echo "ERROR: FEED_TITLE is empty in ${feed_file}" >&2
    exit 1
  fi
  if [ -z "$F_REPO" ] || [[ "$F_REPO" != https://github.com/* ]] || [[ "$F_REPO" == *[[:space:]\;]* ]]; then
    echo "ERROR: FEED_REPO must be an https://github.com/... URL in ${feed_file}" >&2
    exit 1
  fi
  if [ -z "$F_SPEC" ]; then
    echo "ERROR: FEED_VERSION is empty in ${feed_file}" >&2
    exit 1
  fi

  local norm_pkgs="" pkg
  local -a pkg_tokens=()
  read -r -a pkg_tokens <<< "${FEED_PACKAGES:-}"
  if [ "${#pkg_tokens[@]}" -eq 0 ]; then
    echo "ERROR: FEED_PACKAGES must list at least one OpenWrt package in ${feed_file}" >&2
    exit 1
  fi
  for pkg in "${pkg_tokens[@]}"; do
    if ! [[ "$pkg" =~ ^[A-Za-z0-9._+-]+$ ]]; then
      echo "ERROR: Invalid package name '${pkg}' in ${feed_file}" >&2
      exit 1
    fi
    norm_pkgs="${norm_pkgs:+${norm_pkgs} }${pkg}"
  done
  F_PACKAGES="$norm_pkgs"

  if [ -n "$F_PKG_VER_VAR" ] || [ -n "$F_PKG_REL_VAR" ]; then
    if [ -z "$F_PKG_VER_VAR" ] || [ -z "$F_PKG_REL_VAR" ]; then
      echo "ERROR: FEED_PKG_VERSION_VAR and FEED_PKG_RELEASE_VAR must both be set or both unset in ${feed_file}" >&2
      exit 1
    fi
    check_pkg_env_var "$F_PKG_VER_VAR" "${feed_file}: FEED_PKG_VERSION_VAR"
    check_pkg_env_var "$F_PKG_REL_VAR" "${feed_file}: FEED_PKG_RELEASE_VAR"
    if [ "$F_PKG_VER_VAR" = "$F_PKG_REL_VAR" ]; then
      echo "ERROR: FEED_PKG_VERSION_VAR and FEED_PKG_RELEASE_VAR must differ in ${feed_file}" >&2
      exit 1
    fi
  fi

  local apk_count=0
  [ -n "$F_APK_KEY_NAME" ] && apk_count=$((apk_count + 1))
  [ -n "$F_APK_KEY_URL" ] && apk_count=$((apk_count + 1))
  [ -n "$F_APK_KEY_SHA256" ] && apk_count=$((apk_count + 1))
  [ -n "$F_APK_REPO_URL" ] && apk_count=$((apk_count + 1))

  if [ "$apk_count" -ne 0 ] && [ "$apk_count" -ne 4 ]; then
    echo "ERROR: FEED_APK_KEY_NAME, FEED_APK_KEY_URL, FEED_APK_KEY_SHA256, and FEED_APK_REPO_URL must all be set together or all unset in ${feed_file}" >&2
    exit 1
  fi

  if [ "$apk_count" -eq 4 ]; then
    if ! [[ "$F_APK_KEY_NAME" =~ ^[A-Za-z0-9._-]+\.pem$ ]] || [[ "$F_APK_KEY_NAME" == *..* ]]; then
      echo "ERROR: Invalid FEED_APK_KEY_NAME '${F_APK_KEY_NAME}' in ${feed_file}" >&2
      exit 1
    fi
    if [[ "$F_APK_KEY_URL" != https://* ]] || [[ "$F_APK_KEY_URL" == *[[:space:]\;]* ]]; then
      echo "ERROR: FEED_APK_KEY_URL must be an https:// URL in ${feed_file}" >&2
      exit 1
    fi
    if ! [[ "$F_APK_KEY_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
      echo "ERROR: FEED_APK_KEY_SHA256 must be a 64-character hex digest in ${feed_file}" >&2
      exit 1
    fi
    if [[ "$F_APK_REPO_URL" != https://* ]] || [[ "$F_APK_REPO_URL" == *[[:space:]\;]* ]]; then
      echo "ERROR: FEED_APK_REPO_URL must be an https:// URL in ${feed_file}" >&2
      exit 1
    fi
  fi

  "$RESOLVER_SCRIPT" \
    --repo="$F_REPO" \
    --spec="$F_SPEC" \
    --validate-only >/dev/null
}

config_selects_any_package() {
  local cfg_file="$1"
  local pkgs_str="$2"
  local pkg
  local -a pkg_arr=()
  read -r -a pkg_arr <<< "$pkgs_str"
  for pkg in "${pkg_arr[@]}"; do
    if grep -qxF "CONFIG_PACKAGE_${pkg}=y" "$cfg_file"; then
      return 0
    fi
  done
  return 1
}

OVERRIDE_ENTRIES=()

get_override_for_feed() {
  local target="$1"
  local entry key val
  if [ "${#OVERRIDE_ENTRIES[@]}" -gt 0 ]; then
    for entry in "${OVERRIDE_ENTRIES[@]}"; do
      key="${entry%%|*}"
      val="${entry#*|}"
      if [ "$key" = "$target" ]; then
        printf '%s' "$val"
        return 0
      fi
    done
  fi
}

parse_feed_versions() {
  local raw="${1:-}"
  OVERRIDE_ENTRIES=()

  check_safe_field "$raw" "FEED_VERSIONS"
  local cleaned
  cleaned="$(trim "$raw")"
  [ -n "$cleaned" ] || return 0

  if [[ "$cleaned" == ,* || "$cleaned" == *, ]]; then
    echo "ERROR: Invalid FEED_VERSIONS '${cleaned}' (leading or trailing comma)" >&2
    exit 1
  fi

  local -a parts=()
  IFS=',' read -r -a parts <<< "$cleaned"

  local part key val existing
  for part in "${parts[@]}"; do
    part="$(trim "$part")"
    if [ -z "$part" ]; then
      echo "ERROR: Invalid FEED_VERSIONS '${cleaned}' (empty entry)" >&2
      exit 1
    fi
    if [[ "$part" != *=* ]]; then
      echo "ERROR: Invalid FEED_VERSIONS entry '${part}' (expected feed=spec, e.g. vantage=v1.4.1)" >&2
      exit 1
    fi
    key="$(trim "${part%%=*}")"
    val="$(trim "${part#*=}")"
    if ! [[ "$key" =~ ^[a-z][a-z0-9_-]*$ ]]; then
      echo "ERROR: Invalid feed name '${key}' in FEED_VERSIONS" >&2
      exit 1
    fi
    if [ -z "$val" ]; then
      echo "ERROR: Empty version spec for feed '${key}' in FEED_VERSIONS" >&2
      exit 1
    fi
    if [ ! -f "${FEEDS_DIR}/${key}.env" ]; then
      echo "ERROR: Unknown feed '${key}' in FEED_VERSIONS (not found in ${FEEDS_DIR})" >&2
      exit 1
    fi
    existing="$(get_override_for_feed "$key")"
    if [ -n "$existing" ]; then
      echo "ERROR: Duplicate feed override for '${key}' in FEED_VERSIONS" >&2
      exit 1
    fi
    # Validate spec syntax immediately (even if feed is unselected in seed.config)
    load_feed_file "${FEEDS_DIR}/${key}.env" "$val"
    OVERRIDE_ENTRIES+=("${key}|${val}")
  done
}

write_state_line() {
  printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
    "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9" "${10}" "${11}" "${12}" "${13}" "${14}" "${15}"
}

cmd_validate() {
  if [ "$#" -gt 2 ]; then
    usage
  fi
  if [ "$#" -ge 1 ]; then
    load_feed_file "$1" "${2:-}"
    return 0
  fi

  list_feed_files
  local f seen_keys="|" seen_vars="|"
  for f in "${FEED_FILES[@]}"; do
    load_feed_file "$f" ""
    if [ -n "$F_APK_KEY_NAME" ]; then
      case "$seen_keys" in
        *"|${F_APK_KEY_NAME}|"*)
          echo "ERROR: Duplicate FEED_APK_KEY_NAME '${F_APK_KEY_NAME}' across feed configs in ${FEEDS_DIR}" >&2
          exit 1
          ;;
      esac
      seen_keys="${seen_keys}${F_APK_KEY_NAME}|"
    fi
    if [ -n "$F_PKG_VER_VAR" ]; then
      case "$seen_vars" in
        *"|${F_PKG_VER_VAR}|"*|*"|${F_PKG_REL_VAR}|"*)
          echo "ERROR: Duplicate FEED_PKG_*_VAR ('${F_PKG_VER_VAR}' / '${F_PKG_REL_VAR}') across feed configs in ${FEEDS_DIR}" >&2
          exit 1
          ;;
      esac
      seen_vars="${seen_vars}${F_PKG_VER_VAR}|${F_PKG_REL_VAR}|"
    fi
  done
  if [ -n "${FEED_VERSIONS:-}" ]; then
    parse_feed_versions "${FEED_VERSIONS}"
  fi
}

cmd_resolve() {
  if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
    usage
  fi
  local seed_config="$1"
  local state_file="$2"
  local github_env="${3:-}"

  if [ ! -f "$seed_config" ]; then
    echo "ERROR: seed.config not found: ${seed_config}" >&2
    exit 1
  fi

  list_feed_files
  parse_feed_versions "${FEED_VERSIONS:-}"

  local state_dir
  state_dir="$(dirname "$state_file")"
  mkdir -p "$state_dir"
  TMP_STATE="$(mktemp "${state_dir}/.feeds-state.tmp.XXXXXX")"

  local f override_val resolved_tag pkg_ver pkg_rel enabled_count=0
  local -a resolver_args=()
  local -a pkg_env_exports=()

  echo "=== Resolving external feeds ==="
  for f in "${FEED_FILES[@]}"; do
    local base_name
    base_name="$(basename "$f" .env)"
    override_val="$(get_override_for_feed "$base_name")"
    load_feed_file "$f" "$override_val"

    if ! config_selects_any_package "$seed_config" "$F_PACKAGES"; then
      echo "  - ${F_TITLE} (${F_NAME}): disabled (not selected in ${seed_config})"
      continue
    fi

    resolver_args=(
      "--repo=${F_REPO}"
      "--spec=${F_SPEC}"
      "--format=tag"
    )
    if [ -n "${FEEDS_RELEASES_DIR:-}" ] && [ -f "${FEEDS_RELEASES_DIR}/${F_NAME}.json" ]; then
      resolver_args+=("--releases-file=${FEEDS_RELEASES_DIR}/${F_NAME}.json")
    fi

    resolved_tag="$("$RESOLVER_SCRIPT" "${resolver_args[@]}")"
    if [ -z "$resolved_tag" ]; then
      echo "ERROR: Failed to resolve ${F_NAME} release tag for spec '${F_SPEC}'" >&2
      exit 1
    fi

    pkg_ver=""
    pkg_rel=""
    if [ -n "$F_PKG_VER_VAR" ]; then
      derive_pkg_version "$resolved_tag"
      pkg_ver="$DERIVED_PKG_VERSION"
      pkg_rel="$DERIVED_PKG_RELEASE"
      if [ -n "$pkg_ver" ]; then
        pkg_env_exports+=("${F_PKG_VER_VAR}=${pkg_ver}")
        pkg_env_exports+=("${F_PKG_REL_VAR}=${pkg_rel}")
      fi
    fi

    write_state_line \
      "$F_NAME" "$F_TITLE" "$F_REPO" "$F_SPEC" "$resolved_tag" "" \
      "$F_PKG_VER_VAR" "$F_PKG_REL_VAR" "$pkg_ver" "$pkg_rel" \
      "$F_APK_KEY_NAME" "$F_APK_KEY_URL" "$F_APK_KEY_SHA256" "$F_APK_REPO_URL" \
      "$F_PACKAGES" >> "$TMP_STATE"

    enabled_count=$((enabled_count + 1))
    if [ -n "$pkg_ver" ]; then
      echo "  - ${F_TITLE} (${F_NAME}): ${F_SPEC} -> ${resolved_tag} (pkg: ${pkg_ver}-r${pkg_rel})"
    else
      echo "  - ${F_TITLE} (${F_NAME}): ${F_SPEC} -> ${resolved_tag}"
    fi
  done

  chmod 0644 "$TMP_STATE"
  mv -f "$TMP_STATE" "$state_file"
  TMP_STATE=""

  if [ -n "$github_env" ] && [ "${#pkg_env_exports[@]}" -gt 0 ]; then
    local kv
    for kv in "${pkg_env_exports[@]}"; do
      printf '%s\n' "$kv" >> "$github_env"
    done
  fi

  if [ "$enabled_count" -eq 0 ]; then
    echo "  (no external feeds enabled)"
  fi
}

cmd_inject() {
  if [ "$#" -ne 2 ]; then
    usage
  fi
  local openwrt_dir="$1"
  local state_file="$2"
  local feeds_conf="${openwrt_dir}/feeds.conf.default"

  if [ ! -f "$state_file" ]; then
    echo "ERROR: Feeds state file not found: ${state_file}" >&2
    exit 1
  fi
  if [ ! -f "$feeds_conf" ]; then
    echo "ERROR: OpenWrt feeds.conf.default not found: ${feeds_conf}" >&2
    exit 1
  fi

  local name title repo spec ref commit pv_var pr_var pv pr kname kurl ksha rurl pkgs
  while IFS='|' read -r name title repo spec ref commit pv_var pr_var pv pr kname kurl ksha rurl pkgs; do
    [ -n "$name" ] || continue
    : "$spec" "$commit" "$pv_var" "$pr_var" "$pv" "$pr" "$kname" "$kurl" "$ksha" "$rurl" "$pkgs"
    if [ -s "$feeds_conf" ] && [ -n "$(tail -c 1 "$feeds_conf")" ]; then
      printf '\n' >> "$feeds_conf"
    fi
    printf 'src-git %s %s;%s\n' "$name" "$repo" "$ref" >> "$feeds_conf"
    echo "Injected ${title} feed: src-git ${name} ${repo};${ref}"
  done < "$state_file"
}

cmd_record() {
  if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
    usage
  fi
  local openwrt_dir="$1"
  local state_file="$2"
  local github_env="${3:-}"

  if [ ! -f "$state_file" ]; then
    echo "ERROR: Feeds state file not found: ${state_file}" >&2
    exit 1
  fi

  local state_dir
  state_dir="$(dirname "$state_file")"
  TMP_STATE="$(mktemp "${state_dir}/.feeds-state.tmp.XXXXXX")"

  local needs_reindex="false"
  local -a reindex_env=()
  local -a reindex_feeds=()
  local -a new_env_exports=()

  local name title repo spec ref commit pv_var pr_var pv pr kname kurl ksha rurl pkgs
  while IFS='|' read -r name title repo spec ref commit pv_var pr_var pv pr kname kurl ksha rurl pkgs; do
    [ -n "$name" ] || continue

    local feed_git_dir="${openwrt_dir}/feeds/${name}"
    if [ ! -d "${feed_git_dir}/.git" ]; then
      echo "ERROR: Expected ${feed_git_dir}/.git after feeds update, but directory is missing" >&2
      exit 1
    fi

    local head_full ref_tag_commit exact_tag new_commit
    head_full="$(git -C "$feed_git_dir" rev-parse HEAD)"
    ref_tag_commit="$(git -C "$feed_git_dir" rev-parse --verify -q "refs/tags/${ref}^{commit}" 2>/dev/null || true)"
    if [ -n "$ref_tag_commit" ] && [ "$ref_tag_commit" = "$head_full" ]; then
      # Preserve an already-resolved/pinned tag verbatim even when multiple tags point to HEAD.
      exact_tag="$ref"
    else
      exact_tag="$(git -C "$feed_git_dir" describe --tags --exact-match 2>/dev/null || true)"
    fi
    new_commit="$(git -C "$feed_git_dir" rev-parse --short HEAD)"
    if [ -n "$exact_tag" ]; then
      check_safe_field "$exact_tag" "${name}: git exact tag"
      ref="$exact_tag"
    fi
    commit="$new_commit"

    if [ -n "$pv_var" ]; then
      if [ -n "$exact_tag" ]; then
        derive_pkg_version "$ref"
        if [ -n "$DERIVED_PKG_VERSION" ] && { [ "$DERIVED_PKG_VERSION" != "$pv" ] || [ "$DERIVED_PKG_RELEASE" != "$pr" ]; }; then
          pv="$DERIVED_PKG_VERSION"
          pr="$DERIVED_PKG_RELEASE"
          needs_reindex="true"
          reindex_feeds+=("$name")
          new_env_exports+=("${pv_var}=${pv}")
          new_env_exports+=("${pr_var}=${pr}")
        fi
      elif [ -z "$pv" ]; then
        echo "NOTE: ${title} (${name}) checked out untagged ref '${ref}' (${commit}); package version will use upstream Makefile default" >&2
      fi
      if [ -n "$pv" ]; then
        reindex_env+=("${pv_var}=${pv}")
        reindex_env+=("${pr_var}=${pr}")
      fi
    fi

    write_state_line \
      "$name" "$title" "$repo" "$spec" "$ref" "$commit" \
      "$pv_var" "$pr_var" "$pv" "$pr" \
      "$kname" "$kurl" "$ksha" "$rurl" "$pkgs" >> "$TMP_STATE"

    if [ -n "$pv" ]; then
      echo "Checked out ${title} feed @ ${ref} (${commit}, pkg: ${pv}-r${pr:-1})"
    else
      echo "Checked out ${title} feed @ ${ref} (${commit})"
    fi
  done < "$state_file"

  chmod 0644 "$TMP_STATE"
  mv -f "$TMP_STATE" "$state_file"
  TMP_STATE=""

  if [ -n "$github_env" ] && [ "${#new_env_exports[@]}" -gt 0 ]; then
    local kv
    for kv in "${new_env_exports[@]}"; do
      printf '%s\n' "$kv" >> "$github_env"
    done
  fi

  if [ "$needs_reindex" = "true" ] && [ "${#reindex_feeds[@]}" -gt 0 ] && [ -x "${openwrt_dir}/scripts/feeds" ]; then
    echo "Re-indexing OpenWrt feeds (${reindex_feeds[*]}) with updated tag-derived package versions..."
    local rf
    for rf in "${reindex_feeds[@]}"; do
      rm -rf "${openwrt_dir}/feeds/${rf}.tmp"
    done
    (
      cd "$openwrt_dir"
      env "${reindex_env[@]}" ./scripts/feeds update -i "${reindex_feeds[@]}"
    )
  fi
}

cmd_install_apk() {
  if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
    usage
  fi
  local openwrt_dir="$1"
  local state_file="$2"
  local local_keys_dir="${3:-}"
  local cfg_file="${openwrt_dir}/.config"

  if [ ! -f "$state_file" ]; then
    echo "ERROR: Feeds state file not found: ${state_file}" >&2
    exit 1
  fi
  if [ ! -f "$cfg_file" ]; then
    echo "ERROR: OpenWrt .config not found: ${cfg_file}" >&2
    exit 1
  fi
  if [ ! -x "$KEY_FETCH_SCRIPT" ]; then
    echo "ERROR: Missing executable APK key script: ${KEY_FETCH_SCRIPT}" >&2
    exit 1
  fi

  local name title repo spec ref commit pv_var pr_var pv pr kname kurl ksha rurl pkgs
  while IFS='|' read -r name title repo spec ref commit pv_var pr_var pv pr kname kurl ksha rurl pkgs; do
    [ -n "$name" ] || continue
    : "$repo" "$spec" "$ref" "$commit" "$pv_var" "$pr_var" "$pv" "$pr"

    if [ -z "$kname" ]; then
      echo "${title} (${name}) has no external APK repository configured; skipping."
      continue
    fi

    if ! config_selects_any_package "$cfg_file" "$pkgs"; then
      echo "${title} (${name}) packages not selected in ${cfg_file}; skipping APK key & repo installation."
      continue
    fi

    local key_src="$kurl"
    if [ -n "$local_keys_dir" ]; then
      local abs_keys_dir
      abs_keys_dir="$(cd "$local_keys_dir" && pwd)"
      key_src="file://${abs_keys_dir}/${kname}"
    fi

    local dest_key="${openwrt_dir}/files/etc/apk/keys/${kname}"
    "$KEY_FETCH_SCRIPT" install "$dest_key" "$key_src" "$ksha"

    local repo_dir="${openwrt_dir}/files/etc/apk/repositories.d"
    local dest_list="${repo_dir}/${name}.list"
    mkdir -p "$repo_dir"
    TMP_LIST="$(mktemp "${repo_dir}/.${name}.list.tmp.XXXXXX")"
    printf '%s\n' "$rurl" > "$TMP_LIST"
    chmod 0644 "$TMP_LIST"
    mv -f "$TMP_LIST" "$dest_list"
    TMP_LIST=""
    echo "Installed ${title} APK repository list to ${dest_list}"
  done < "$state_file"
}

cmd_summary() {
  if [ "$#" -ne 1 ]; then
    usage
  fi
  local state_file="$1"

  if [ ! -f "$state_file" ]; then
    echo "ERROR: Feeds state file not found: ${state_file}" >&2
    exit 1
  fi

  local name title repo spec ref commit pv_var pr_var pv pr kname kurl ksha rurl pkgs meta
  while IFS='|' read -r name title repo spec ref commit pv_var pr_var pv pr kname kurl ksha rurl pkgs; do
    [ -n "$name" ] || continue
    : "$repo" "$spec" "$pv_var" "$pr_var" "$kname" "$kurl" "$ksha" "$rurl" "$pkgs"

    if [ -n "$ref" ] && [ -n "$commit" ]; then
      meta="\`${ref}\` (\`${commit}\`)"
    else
      meta="\`${ref:-$commit}\`"
    fi
    if [ -n "$pv" ]; then
      meta="${meta}, pkg: \`${pv}-r${pr:-1}\`"
    fi
    printf -- "- **%s Feed**: %s\n" "$title" "$meta"
  done < "$state_file"
}

[ "$#" -ge 1 ] || usage
subcmd="$1"
shift
case "$subcmd" in
  validate)    cmd_validate "$@" ;;
  resolve)     cmd_resolve "$@" ;;
  inject)      cmd_inject "$@" ;;
  record)      cmd_record "$@" ;;
  install-apk) cmd_install_apk "$@" ;;
  summary)     cmd_summary "$@" ;;
  *)           usage ;;
esac
