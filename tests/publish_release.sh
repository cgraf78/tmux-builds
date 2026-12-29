#!/usr/bin/env bash
# Stub-gh tests for scripts/publish_release.sh: draft staging, resume
# of an interrupted own draft, refusal paths, immutable alarm.
set -euo pipefail

repo_root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/dist"
for asset in tmux-9.9-linux-x86_64.tar.gz tmux-9.9-linux-arm64.tar.gz \
    tmux-9.9-macos-x86_64.tar.gz tmux-9.9-macos-arm64.tar.gz \
    LICENSES.tar.gz SHA256SUMS; do
  printf '%s\n' "$asset" >"$work/dist/$asset"
done
asset_digest="sha256:$(sha256sum "$work/dist/tmux-9.9-linux-x86_64.tar.gz" | cut -d' ' -f1)"
sums_digest="sha256:$(sha256sum "$work/dist/SHA256SUMS" | cut -d' ' -f1)"
{
  for f in "$work/dist"/*; do
    printf '{"name": "%s", "digest": "sha256:%s", "state": "uploaded"}\n' \
      "$(basename "$f")" "$(sha256sum "$f" | cut -d' ' -f1)"
  done
} >"$work/assets.json"
export ASSETS_JSON=$work/assets.json
export GITHUB_REPOSITORY=cgraf78/tmux-builds
export STUB_STATE=$work/state
mkdir -p "$STUB_STATE"

cat >"$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
# Minimal gh stub driven by files in $STUB_STATE:
#   releases.json  - body for the paginated releases list (one page)
#   release.json   - body for GET releases/<id> (draft, then published
#                    once $STUB_STATE/published exists)
#   immutable      - "true"/"false" for the published release
# Records every invocation in $STUB_STATE/calls.
set -euo pipefail
printf '%s\n' "$*" >>"$STUB_STATE/calls"
draft_json() {
  cat <<JSON
{"id": 42, "tag_name": "v9.9-1", "draft": true, "prerelease": false,
 "published_at": null, "target_commitish": "abc123",
 "author": {"login": "github-actions[bot]"},
 "assets": $(jq -s . "$ASSETS_JSON")}
JSON
}
case "$*" in
  *"releases?per_page=100"*)
    if [[ -f $STUB_STATE/created ]]; then
      printf '[[%s]]\n' "$(draft_json)"
    else
      cat "$STUB_STATE/releases.json"
    fi
    ;;
  *"git/ref/tags/"*) printf '{"object": {"type": "commit", "sha": "abc123"}}\n' ;;
  *"DELETE"*"releases/7"*) ;;
  "release create"*) touch "$STUB_STATE/created" ;;
  *"PATCH"*"releases/42"*) touch "$STUB_STATE/published" ;;
  *"releases/42"*)
    if [[ -f $STUB_STATE/published ]]; then
      draft_json | jq --argjson imm "$(cat "$STUB_STATE/immutable")" \
        '.draft = false | .published_at = "2026-12-29T00:00:00Z" | .immutable = $imm'
    else
      draft_json
    fi
    ;;
  *) printf 'unexpected gh call: %s\n' "$*" >&2; exit 1 ;;
esac
STUB
chmod +x "$work/bin/gh"
export PATH="$work/bin:$PATH"

run_publish() {
  rm -f "$STUB_STATE/calls" "$STUB_STATE/created" "$STUB_STATE/published"
  printf 'true\n' >"$STUB_STATE/immutable"
  bash "$repo_root/scripts/publish_release.sh" v9.9-1 9.9 abc123 "$work/dist"
}

fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }

# Fresh publish: draft created, verified, published.
printf '[[]]\n' >"$STUB_STATE/releases.json"
out=$(run_publish) || fail "fresh publish"
grep -q 'Published v9.9-1 with 6 verified assets' <<<"$out" || fail "fresh publish output"
grep -q 'release create v9.9-1 --draft' "$STUB_STATE/calls" || fail "draft staging"
grep -q -- '--verify-tag' "$STUB_STATE/calls" || fail "verify-tag flag"
grep -q -- '--target abc123' "$STUB_STATE/calls" || fail "target flag"

# Interrupted own draft: deleted and restaged.
cat >"$STUB_STATE/releases.json" <<'JSON'
[[{"id": 7, "tag_name": "v9.9-1", "draft": true,
   "target_commitish": "abc123",
   "author": {"login": "github-actions[bot]"}}]]
JSON
out=$(run_publish) || fail "resume own draft"
grep -q 'Deleting interrupted draft' <<<"$out" || fail "resume message"
grep -q 'DELETE.*releases/7' "$STUB_STATE/calls" || fail "draft deleted"

# Someone else's draft: refuse, never delete.
cat >"$STUB_STATE/releases.json" <<'JSON'
[[{"id": 7, "tag_name": "v9.9-1", "draft": true,
   "target_commitish": "abc123", "author": {"login": "cgraf78"}}]]
JSON
if run_publish >/dev/null 2>&1; then fail "foreign draft accepted"; fi
grep -q 'DELETE' "$STUB_STATE/calls" && fail "foreign draft deleted"

# Already published: refuse to overwrite.
cat >"$STUB_STATE/releases.json" <<'JSON'
[[{"id": 7, "tag_name": "v9.9-1", "draft": false,
   "target_commitish": "abc123",
   "author": {"login": "github-actions[bot]"}}]]
JSON
if run_publish >/dev/null 2>&1; then fail "published overwrite accepted"; fi

# Mutable publication alarms.
printf '[[]]\n' >"$STUB_STATE/releases.json"
rm -f "$STUB_STATE/calls" "$STUB_STATE/created" "$STUB_STATE/published"
printf 'false\n' >"$STUB_STATE/immutable"
if bash "$repo_root/scripts/publish_release.sh" v9.9-1 9.9 abc123 "$work/dist" \
    >"$work/out" 2>&1; then
  fail "mutable publish accepted"
fi
grep -q 'ALARM: release v9.9-1 published but is not immutable' "$work/out" ||
  fail "immutable alarm message"

# Missing platform archive: refuse before staging anything.
mv "$work/dist/tmux-9.9-macos-arm64.tar.gz" "$work/stashed"
printf '[[]]\n' >"$STUB_STATE/releases.json"
if run_publish >/dev/null 2>&1; then fail "missing archive accepted"; fi
! grep -qs 'release create' "$STUB_STATE/calls" || fail "staged despite missing archive"
mv "$work/stashed" "$work/dist/tmux-9.9-macos-arm64.tar.gz"

printf 'Publish release tests passed.\n'
