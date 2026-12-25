#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
cask_path="${repo_root}/packaging/homebrew/stat3.rb"
sums_path="${repo_root}/build/SHA256SUMS.txt"
requested_version=""
dry_run=0

usage() {
  cat <<'EOF'
Usage: update-homebrew-cask.sh [options] [SHA256SUMS.txt]

Update version and sha256 in packaging/homebrew/stat3.rb from a release SHA256SUMS.txt.

Options:
  --sums <path>       Path to SHA256SUMS.txt (default: build/SHA256SUMS.txt)
  --cask <path>       Path to Homebrew Cask file (default: packaging/homebrew/stat3.rb)
  --version <ver>     Expected release version without leading 'v' (optional; auto-detected from DMG filename)
  --dry-run           Print the updated cask content without modifying the file
  -h, --help          Show this help

Examples:
  bash scripts/update-homebrew-cask.sh build/SHA256SUMS.txt
  bash scripts/update-homebrew-cask.sh --sums SHA256SUMS.txt --version 0.1.0 --dry-run
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --sums)
      [[ $# -ge 2 ]] || { echo "error: --sums requires a path" >&2; exit 2; }
      sums_path="$2"
      shift 2
      ;;
    --cask)
      [[ $# -ge 2 ]] || { echo "error: --cask requires a path" >&2; exit 2; }
      cask_path="$2"
      shift 2
      ;;
    --version)
      [[ $# -ge 2 ]] || { echo "error: --version requires a version string" >&2; exit 2; }
      requested_version="${2#v}"
      shift 2
      ;;
    --dry-run)
      dry_run=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "error: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      sums_path="$1"
      shift
      ;;
  esac
done

if [[ ! -f "$cask_path" ]]; then
  echo "error: cask file not found: $cask_path" >&2
  exit 1
fi
if [[ ! -f "$sums_path" ]]; then
  echo "error: checksum file not found: $sums_path" >&2
  exit 1
fi

matched_sha=""
matched_version=""
matched_file=""

while IFS= read -r line || [[ -n "$line" ]]; do
  line="${line%$'\r'}"
  [[ -z "$line" ]] && continue
  if [[ "$line" =~ ^([0-9a-fA-F]{64})[[:space:]]+\*?(.*Stat3-([0-9]+\.[0-9]+(\.[0-9]+)?(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?)\.dmg)$ ]]; then
    sha_candidate="$(printf '%s' "${BASH_REMATCH[1]}" | tr '[:upper:]' '[:lower:]')"
    file_candidate="${BASH_REMATCH[2]}"
    ver_candidate="${BASH_REMATCH[3]}"
    if [[ -n "$requested_version" && "$ver_candidate" != "$requested_version" ]]; then
      continue
    fi
    if [[ -n "$matched_sha" ]]; then
      echo "error: multiple Stat3-*.dmg entries matched in $sums_path; pass --version to disambiguate" >&2
      exit 1
    fi
    matched_sha="$sha_candidate"
    matched_version="$ver_candidate"
    matched_file="$file_candidate"
  fi
done < "$sums_path"

if [[ -z "$matched_sha" || -z "$matched_version" ]]; then
  if [[ -n "$requested_version" ]]; then
    echo "error: no valid SHA-256 entry for Stat3-${requested_version}.dmg found in $sums_path" >&2
  else
    echo "error: no valid SHA-256 entry for Stat3-<version>.dmg found in $sums_path" >&2
  fi
  exit 1
fi

tmp_cask="$(mktemp "${cask_path}.tmp.XXXXXX")"
trap 'rm -f "$tmp_cask"' EXIT

version_updated=0
sha_updated=0

while IFS= read -r line || [[ -n "$line" ]]; do
  if [[ "$line" =~ ^([[:space:]]*)version[[:space:]]+\".*\" ]]; then
    printf '%sversion "%s"\n' "${BASH_REMATCH[1]}" "$matched_version" >> "$tmp_cask"
    version_updated=$((version_updated + 1))
  elif [[ "$line" =~ ^([[:space:]]*)sha256[[:space:]]+ ]]; then
    printf '%ssha256 "%s"\n' "${BASH_REMATCH[1]}" "$matched_sha" >> "$tmp_cask"
    sha_updated=$((sha_updated + 1))
  else
    printf '%s\n' "$line" >> "$tmp_cask"
  fi
done < "$cask_path"

if [[ "$version_updated" -ne 1 || "$sha_updated" -ne 1 ]]; then
  echo "error: expected exactly one version line and one sha256 line in $cask_path (found version=$version_updated, sha256=$sha_updated)" >&2
  exit 1
fi

if [[ "$dry_run" -eq 1 ]]; then
  echo "[dry-run] Matched ${matched_file}: version=${matched_version} sha256=${matched_sha}"
  cat "$tmp_cask"
  exit 0
fi

mv -f "$tmp_cask" "$cask_path"
trap - EXIT
echo "Updated ${cask_path}: version=${matched_version} sha256=${matched_sha}"
