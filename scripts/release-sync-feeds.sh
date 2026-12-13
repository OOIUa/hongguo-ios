#!/bin/bash
# Commit only generated JSON files on top of current origin/main; never reset/force-push main.
set -euo pipefail
release_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$release_root"
release_tag="${1:-}"
release_mode="${2:-}"
if [[ ! "$release_tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-beta\.[1-9][0-9]*)?$ || ( -n "$release_mode" && "$release_mode" != "--from-release" ) ]]; then
  echo "Usage: scripts/release-sync-feeds.sh vX.Y.Z[-beta.N] [--from-release]" >&2
  exit 2
fi
release_temp="$(mktemp -d "${TMPDIR:-/tmp}/hongguo-feed-sync.XXXXXX")"
trap 'rm -rf "$release_temp"' EXIT
git fetch origin main --tags
# Recover against the tag configuration even if main already develops another version.
git show "refs/tags/$release_tag:Configuration/Release.json" > "$release_temp/Release.json"
release_repo="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["repository"])' "$release_temp/Release.json")"
python3 scripts/generate-feeds.py --tag "$release_tag" --config "$release_temp/Release.json" --config-only >/dev/null
if [[ "$release_repo" != "${GITHUB_REPOSITORY:-OOIUa/hongguo-ios}" ]]; then
  echo "Release repository mismatch" >&2
  exit 1
fi
source_tag="$release_tag"
if [[ "$release_tag" == *-beta.* ]]; then
  # The in-app manifest always belongs to the current stable release.
  release_tag="$(gh api "repos/$release_repo/releases/latest" --jq '.tag_name')"
fi
guard_latest() {
  if python3 scripts/release-common.py guard-sync-latest "$release_repo" "$release_tag"; then
    return 0
  else
    release_status=$?
    if [[ "$release_status" == 42 ]]; then exit 0; else exit "$release_status"; fi
  fi
}
guard_latest
mkdir -p "$release_temp/distribution"
gh release download "$release_tag" --repo "$release_repo" --pattern 'update.json' --dir "$release_temp/distribution"
if [[ "$source_tag" == "$release_tag" && "$release_mode" != "--from-release" ]]; then
  python3 scripts/generate-feeds.py --tag "$release_tag" --check >/dev/null
  gh release download "$release_tag" --repo "$release_repo" --pattern 'source.json' --dir "$release_temp/distribution"
  for release_file in update.json source.json; do
    cmp "distribution/$release_file" "$release_temp/distribution/$release_file"
  done
fi
for release_attempt in 1 2 3; do
  git fetch origin main --tags
  base="$(git rev-parse origin/main)"
  git merge-base --is-ancestor "refs/tags/$source_tag" "$base"
  git merge-base --is-ancestor "refs/tags/$release_tag" "$base"
  guard_latest
  # Regenerate on each retry, so concurrent beta publications cannot drop one another.
  python3 scripts/generate-feeds.py --subscriptions --tag "$source_tag" --output "$release_temp/distribution"
  git show "$base:distribution/update.json" > "$release_temp/current.json"
  # A concurrent higher-version feed must not be replaced by an older retry.
  if python3 - "$release_temp/current.json" "$release_temp/distribution/update.json" <<'PY'
import json, re, sys
from pathlib import Path
def key(document):
    version = document['version']
    if not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', version):
        raise SystemExit('Malformed stable update version; refusing to overwrite it.')
    return tuple(map(int, version.split('.'))) + (int(document['build']),)
existing, proposed = map(Path, sys.argv[1:])
if existing.exists() and key(json.loads(existing.read_text())) > key(json.loads(proposed.read_text())):
    print('Stable feeds already describe a newer release; no downgrade performed.')
    sys.exit(42)
PY
  then
    :
  else
    release_status=$?
    if [[ "$release_status" == 42 ]]; then exit 0; else exit "$release_status"; fi
  fi
  # Build a commit from origin/main in an isolated index, leaving the local checkout untouched.
  export GIT_INDEX_FILE="$release_temp/index"
  git read-tree "$base"
  for release_file in update.json source.json; do
    if [[ "$source_tag" != "$release_tag" && "$release_file" == update.json ]]; then
      cmp "$release_temp/distribution/update.json" "$release_temp/current.json"
      continue
    fi
    blob="$(git hash-object -w "$release_temp/distribution/$release_file")"
    git update-index --add --cacheinfo 100644 "$blob" "distribution/$release_file"
  done
  tree="$(git write-tree)"
  if [[ "$tree" == "$(git rev-parse "$base^{tree}")" ]]; then
    echo "Feeds already match $source_tag."
    exit 0
  fi
  export GIT_AUTHOR_NAME='OOIUa' GIT_AUTHOR_EMAIL='79910828+OOIUa@users.noreply.github.com'
  export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
  if [[ "${GITHUB_ACTIONS:-}" != true ]]; then
    [[ "$(git config --local user.name)" == "$GIT_AUTHOR_NAME" && "$(git config --local user.email)" == "$GIT_AUTHOR_EMAIL" ]] ||
      { echo "Check local release author identity." >&2; exit 1; }
  fi
  commit="$(git commit-tree "$tree" -p "$base" -m "Update distribution feeds for $source_tag")"
  if git push origin "$commit:refs/heads/main"; then
    echo "Feeds synchronized for $source_tag."
    exit 0
  fi
  echo "main changed or push was rejected; retrying from current origin/main ($release_attempt/3)." >&2
done
echo "Unable to synchronize feeds after three attempts; no history was overwritten." >&2
exit 1
