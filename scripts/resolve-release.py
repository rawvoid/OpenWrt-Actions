#!/usr/bin/env python3
"""Resolve GitHub Release versions by channel policy or explicit pin.

Supported channel specs:
  - latest            : Highest SemVer stable release (non-draft, non-prerelease)
  - latest-beta       : Highest SemVer stable/beta/rc release (excludes alpha/test)
  - latest-prerelease : Highest SemVer non-draft SemVer release (includes alpha/test)
  - <explicit ref>    : Pinned tag/version/branch (validated offline; no API query)
"""

from __future__ import annotations

import argparse
import gzip
import http.client
import json
import os
import re
import ssl
import sys
import time
import urllib.error
import urllib.request
import zlib
from pathlib import Path
from typing import Any

DYNAMIC_CHANNELS = frozenset({"latest", "latest-beta", "latest-prerelease"})
BETA_RC_TOKEN_RE = re.compile(r"^(?:beta|rc)\d*\Z")
SAFE_REF_RE = re.compile(r"^[A-Za-z0-9._/+-]+\Z")
SAFE_RESOLVED_TAG_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._+-]*\Z")
GITHUB_REPO_RE = re.compile(
    r"^(?:https://github\.com/)?(?P<owner>[A-Za-z0-9_.-]+)/(?P<repo>[A-Za-z0-9_.-]+?)(?:\.git)?/?\Z"
)
SEMVER_RE = re.compile(
    r"^v?(?P<major>0|[1-9]\d*)\.(?P<minor>0|[1-9]\d*)\.(?P<patch>0|[1-9]\d*)"
    r"(?:-(?P<pre>[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?"
    r"(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?\Z"
)
REV_ONLY_RE = re.compile(r"^r(?P<rev>[0-9]+)\Z")
PRE_WITH_REV_RE = re.compile(
    r"^(?P<pre>[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)-r(?P<rev>[0-9]+)\Z"
)
V_PREFIX_SEMVER_RE = re.compile(r"^v[0-9]+\.[0-9]+\.[0-9]+(?:[-.+].*)?\Z")
NEXT_LINK_RE = re.compile(r'<([^>]+)>;\s*rel="next"')
PLACEHOLDER_RE = re.compile(r"\{([^{}]+)\}")
ALLOWED_ASSET_PLACEHOLDERS = frozenset({"version", "tag"})
RETRYABLE_HTTP_CODES = frozenset({429, 500, 502, 503, 504})


class ResolverError(Exception):
    """Raised when inputs are invalid or no eligible release can be resolved."""


def _reject_control_newlines(raw: str, label: str) -> None:
    if "\n" in raw or "\r" in raw:
        raise ResolverError(f"{label} must not contain newline characters")


def parse_github_repo(repo: str) -> str:
    _reject_control_newlines(repo, "Repository")
    value = repo.strip()
    match = GITHUB_REPO_RE.fullmatch(value)
    if not match:
        raise ResolverError(
            f"Unsupported GitHub repository '{repo}' (expected https://github.com/<owner>/<repo>[.git] or <owner>/<repo>)"
        )
    owner = match.group("owner")
    name = match.group("repo")
    if owner in (".", "..") or name in (".", ".."):
        raise ResolverError(f"Invalid GitHub repository path '{repo}'")
    return f"{owner}/{name}"


def validate_spec(spec: str) -> tuple[str, bool]:
    _reject_control_newlines(spec, "Version spec")
    value = spec.strip()
    if not value:
        raise ResolverError("Version spec must not be empty")
    if value in DYNAMIC_CHANNELS:
        return value, True
    if value.lower().startswith("latest"):
        allowed = ", ".join(sorted(DYNAMIC_CHANNELS))
        raise ResolverError(
            f"Unknown dynamic channel '{value}' (allowed channels: {allowed})"
        )
    if (
        not SAFE_REF_RE.fullmatch(value)
        or value == "."
        or ".." in value
        or "//" in value
        or value.startswith(("/", "-"))
        or value.endswith(("/", "."))
    ):
        raise ResolverError(f"Invalid version/ref '{value}'")
    return value, False


def validate_asset_template(template: str | None) -> str | None:
    if template is None or template == "":
        return None
    _reject_control_newlines(template, "--require-asset template")
    stripped = template.strip()
    if not stripped or "/" in stripped or "\\" in stripped or ".." in stripped:
        raise ResolverError(f"Invalid --require-asset template '{template}'")
    cleaned = PLACEHOLDER_RE.sub("", stripped)
    if "{" in cleaned or "}" in cleaned:
        raise ResolverError(f"Unbalanced braces in --require-asset template '{template}'")
    for name in PLACEHOLDER_RE.findall(stripped):
        if name not in ALLOWED_ASSET_PLACEHOLDERS:
            raise ResolverError(
                f"Unsupported placeholder '{{{name}}}' in --require-asset template '{template}'"
            )
    return stripped


def strip_v_prefix(tag: str) -> str:
    if V_PREFIX_SEMVER_RE.fullmatch(tag):
        return tag[1:]
    return tag


def parse_semver(
    tag: str,
) -> tuple[tuple[int, int, int], int, tuple[tuple[int, Any], ...], int, str | None] | None:
    if "\n" in tag or "\r" in tag:
        return None
    match = SEMVER_RE.fullmatch(tag)
    if not match:
        return None
    core = (int(match.group("major")), int(match.group("minor")), int(match.group("patch")))
    pre = match.group("pre")
    pkg_rev = 1
    if pre is not None:
        rev_only = REV_ONLY_RE.fullmatch(pre)
        if rev_only:
            pre = None
            pkg_rev = int(rev_only.group("rev"))
        else:
            pre_with_rev = PRE_WITH_REV_RE.fullmatch(pre)
            if pre_with_rev:
                pre = pre_with_rev.group("pre")
                pkg_rev = int(pre_with_rev.group("rev"))
    if pre is None:
        return core, 1, (), pkg_rev, None

    parsed_ids: list[tuple[int, Any]] = []
    for part in pre.split("."):
        if part.isdigit():
            # SemVer 2.0.0: numeric identifiers have lower precedence than non-numeric.
            parsed_ids.append((0, int(part)))
        else:
            parsed_ids.append((1, part))
    return core, 0, tuple(parsed_ids), pkg_rev, pre


def matches_channel(channel: str, is_prerelease: bool, pre_str: str | None) -> bool:
    if channel == "latest":
        return not is_prerelease and pre_str is None
    if channel == "latest-beta":
        if not is_prerelease and pre_str is None:
            return True
        if pre_str is None:
            return False
        first_token = pre_str.split(".", 1)[0].lower()
        return bool(BETA_RC_TOKEN_RE.fullmatch(first_token))
    if channel == "latest-prerelease":
        return True
    raise ResolverError(f"Unsupported channel '{channel}'")


def find_required_asset(release: dict[str, Any], expected_name: str) -> tuple[str, str] | None:
    assets = release.get("assets")
    if not isinstance(assets, list):
        return None
    for asset in assets:
        if not isinstance(asset, dict):
            continue
        if asset.get("name") != expected_name:
            continue
        state = asset.get("state")
        if state is not None and state != "uploaded":
            continue
        download_url = asset.get("browser_download_url")
        if (
            isinstance(download_url, str)
            and download_url.startswith("https://github.com/")
            and not any(ch in download_url for ch in ("|", "\n", "\r", " ", "\t"))
        ):
            return expected_name, download_url
    return None


def fetch_releases_page(url: str, token: str) -> tuple[list[dict[str, Any]], str | None]:
    headers = {
        "Accept": "application/vnd.github+json",
        "Accept-Encoding": "gzip",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "OpenWrt-Actions-Release-Resolver",
    }
    if token:
        headers["Authorization"] = f"Bearer {token}"

    max_attempts = 3
    for attempt in range(1, max_attempts + 1):
        req = urllib.request.Request(url, headers=headers, method="GET")
        try:
            with urllib.request.urlopen(req, timeout=20) as resp:
                raw_bytes = resp.read()
                if resp.headers.get("Content-Encoding", "").lower() == "gzip":
                    raw_bytes = gzip.decompress(raw_bytes)
                raw = raw_bytes.decode("utf-8")
                data = json.loads(raw)
                if not isinstance(data, list):
                    raise ResolverError(f"Unexpected GitHub API response shape from {url}")
                next_url: str | None = None
                link_header = resp.headers.get("Link", "")
                next_match = NEXT_LINK_RE.search(link_header)
                if next_match:
                    candidate = next_match.group(1)
                    if candidate.startswith("https://api.github.com/"):
                        next_url = candidate
                return data, next_url
        except urllib.error.HTTPError as exc:
            body_snippet = ""
            try:
                err_bytes = exc.read()
                if exc.headers and exc.headers.get("Content-Encoding", "").lower() == "gzip":
                    try:
                        err_bytes = gzip.decompress(err_bytes)
                    except (OSError, EOFError, zlib.error):
                        pass
                body_snippet = err_bytes.decode("utf-8", errors="replace").strip()[:300]
            except OSError:
                pass
            if exc.code in RETRYABLE_HTTP_CODES and attempt < max_attempts:
                delay = 2 * attempt
                print(
                    f"NOTE: GitHub API returned HTTP {exc.code}; retrying in {delay}s ({attempt}/{max_attempts})...",
                    file=sys.stderr,
                )
                time.sleep(delay)
                continue
            extra = ""
            if exc.code == 403 and exc.headers:
                remaining = exc.headers.get("X-RateLimit-Remaining", "")
                reset_ts = exc.headers.get("X-RateLimit-Reset", "")
                if remaining == "0":
                    extra = f" (rate limit exhausted; reset={reset_ts}; set GITHUB_TOKEN to raise limit)"
            raise ResolverError(
                f"GitHub API request failed for {url}: HTTP {exc.code}{extra}"
                + (f": {body_snippet}" if body_snippet else "")
            ) from exc
        except (
            urllib.error.URLError,
            TimeoutError,
            http.client.HTTPException,
            ConnectionError,
            ssl.SSLError,
            gzip.BadGzipFile,
            EOFError,
            zlib.error,
            json.JSONDecodeError,
        ) as exc:
            if attempt < max_attempts:
                delay = 2 * attempt
                print(
                    f"NOTE: GitHub API fetch error ({exc}); retrying in {delay}s ({attempt}/{max_attempts})...",
                    file=sys.stderr,
                )
                time.sleep(delay)
                continue
            raise ResolverError(f"GitHub API request failed for {url}: {exc}") from exc

    raise ResolverError(f"GitHub API request exhausted retries for {url}")


def select_from_releases(
    repo_slug: str,
    channel: str,
    releases: list[dict[str, Any]],
    asset_template: str | None,
) -> dict[str, Any] | None:
    candidates: list[tuple[Any, str, str, dict[str, Any]]] = []

    for rel in releases:
        if not isinstance(rel, dict):
            continue
        if rel.get("draft") is True:
            continue
        tag = rel.get("tag_name")
        if (
            not isinstance(tag, str)
            or not SAFE_RESOLVED_TAG_RE.fullmatch(tag)
            or ".." in tag
            or tag.endswith(".")
        ):
            continue
        parsed = parse_semver(tag)
        if parsed is None:
            continue
        core, is_stable_rank, pre_ids, pkg_rev, pre_str = parsed
        is_prerelease = bool(rel.get("prerelease", False))
        if not matches_channel(channel, is_prerelease, pre_str):
            continue
        published_at = str(rel.get("published_at") or rel.get("created_at") or "")
        sort_key = (core, is_stable_rank, pre_ids, pkg_rev, published_at, tag)
        candidates.append((sort_key, tag, strip_v_prefix(tag), rel))

    if not candidates:
        return None

    candidates.sort(key=lambda item: item[0], reverse=True)

    for _, tag, version, rel in candidates:
        asset_name = ""
        asset_url = ""
        if asset_template is not None:
            expected_asset = asset_template.format(version=version, tag=tag)
            matched = find_required_asset(rel, expected_asset)
            if matched is None:
                print(
                    f"NOTE: Skipping {repo_slug} {tag}: required asset '{expected_asset}' is not ready yet",
                    file=sys.stderr,
                )
                continue
            asset_name, asset_url = matched

        return {
            "repo": repo_slug,
            "spec": channel,
            "dynamic": True,
            "tag": tag,
            "version": version,
            "prerelease": bool(rel.get("prerelease", False)),
            "asset": asset_name,
            "asset_url": asset_url,
        }

    return None


def resolve_release(
    repo: str,
    spec: str,
    asset_template: str | None,
    releases_file: str | None,
    max_pages: int,
    validate_only: bool,
    require_pinned: bool = False,
) -> dict[str, Any]:
    repo_slug = parse_github_repo(repo)
    clean_spec, is_dynamic = validate_spec(spec)
    clean_asset = validate_asset_template(asset_template)

    if max_pages < 1 or max_pages > 10:
        raise ResolverError("--max-pages must be between 1 and 10")

    if require_pinned and is_dynamic:
        raise ResolverError(f"Expected concrete version/ref, got dynamic channel '{clean_spec}'")

    if validate_only:
        return {
            "repo": repo_slug,
            "spec": clean_spec,
            "dynamic": is_dynamic,
            "valid": True,
        }

    if not is_dynamic:
        version = strip_v_prefix(clean_spec)
        asset_name = clean_asset.format(version=version, tag=clean_spec) if clean_asset else ""
        return {
            "repo": repo_slug,
            "spec": clean_spec,
            "dynamic": False,
            "tag": clean_spec,
            "version": version,
            "prerelease": "-" in version,
            "asset": asset_name,
            "asset_url": "",
        }

    if releases_file:
        try:
            loaded = json.loads(Path(releases_file).read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            raise ResolverError(f"Failed to read releases file '{releases_file}': {exc}") from exc
        if not isinstance(loaded, list):
            raise ResolverError(f"Releases file '{releases_file}' must contain a JSON array")
        selected = select_from_releases(repo_slug, clean_spec, loaded, clean_asset)
        if selected is None:
            raise ResolverError(
                f"No eligible release found for {repo_slug} matching channel '{clean_spec}'"
                + (f" with asset '{clean_asset}'" if clean_asset else "")
            )
        return selected

    token = (os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN") or "").strip()
    next_url: str | None = f"https://api.github.com/repos/{repo_slug}/releases?per_page=100"
    accumulated: list[dict[str, Any]] = []

    for _ in range(max_pages):
        if not next_url:
            break
        page_items, next_url = fetch_releases_page(next_url, token)
        accumulated.extend(page_items)

    selected = select_from_releases(repo_slug, clean_spec, accumulated, clean_asset)
    if selected is not None:
        return selected

    raise ResolverError(
        f"No eligible release found for {repo_slug} matching channel '{clean_spec}'"
        + (f" with asset '{clean_asset}'" if clean_asset else "")
        + f" across {len(accumulated)} release(s)"
    )


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Resolve GitHub Release version by channel policy or explicit pin."
    )
    parser.add_argument("--repo", required=True, help="GitHub repo URL or owner/repo slug")
    parser.add_argument(
        "--spec",
        required=True,
        help="Channel (latest, latest-beta, latest-prerelease) or explicit tag/version",
    )
    parser.add_argument(
        "--require-asset",
        default=None,
        help="Optional asset filename template required on the release (supports {version}, {tag})",
    )
    parser.add_argument(
        "--releases-file",
        default=None,
        help="Optional local JSON file of GitHub Releases for offline testing",
    )
    parser.add_argument(
        "--max-pages",
        type=int,
        default=2,
        help="Maximum GitHub API pages (100 releases/page) to inspect (default: 2)",
    )
    parser.add_argument(
        "--validate-only",
        action="store_true",
        help="Validate arguments offline without making network requests",
    )
    parser.add_argument(
        "--require-pinned",
        action="store_true",
        help="Reject dynamic channels (latest*) and resolve pinned refs strictly offline",
    )
    parser.add_argument(
        "--format",
        choices=("json", "tag", "version", "pipe"),
        default="json",
        help="Output format (default: json)",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        result = resolve_release(
            repo=args.repo,
            spec=args.spec,
            asset_template=args.require_asset,
            releases_file=args.releases_file,
            max_pages=args.max_pages,
            validate_only=args.validate_only,
            require_pinned=args.require_pinned,
        )
    except ResolverError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1

    if args.validate_only:
        if args.format == "json":
            print(json.dumps(result, ensure_ascii=False))
        return 0

    if args.format == "json":
        print(json.dumps(result, ensure_ascii=False))
    elif args.format == "tag":
        print(result["tag"])
    elif args.format == "version":
        print(result["version"])
    elif args.format == "pipe":
        # Non-whitespace delimiter avoids bash IFS collapsing empty trailing/middle fields.
        fields = [
            str(result["tag"]),
            str(result["version"]),
            "true" if result["dynamic"] else "false",
            str(result["asset_url"]),
        ]
        if any("|" in f or "\n" in f or "\r" in f for f in fields):
            print("ERROR: Resolved release fields contain unsupported delimiter characters", file=sys.stderr)
            return 1
        print("|".join(fields))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
