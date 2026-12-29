#!/usr/bin/env bash
# Stage, verify, and publish a tmux release as a draft first.
#
# Direct publication leaves an incomplete published release when an
# upload is interrupted, and the daily schedule then reads that version
# as covered and never retries. Staging a draft, verifying the exact
# asset inventory and digests, and only then publishing keeps an
# interrupted run resumable: a leftover draft this workflow can prove
# is its own (bot author, tag still at the build commit) is deleted
# and restaged;
# any other existing release or draft fails for human inspection.
# Publication also verifies the release is immutable, so a disabled
# immutable-releases setting alarms instead of silently publishing a
# mutable release.
#
# Usage: publish_release.sh <tag> <version> <target-sha> <dist-dir>
# Environment: GITHUB_REPOSITORY, GH_TOKEN.
set -euo pipefail

tag=$1
version=$2
target_sha=$3
dist_dir=$4
repo=${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}

# The defined complete set: four platform archives, licenses, sums.
# Deriving expectations from whatever landed in dist/ would publish a
# missing-platform release the schedule then reads as covered.
for asset in \
  "tmux-$version-linux-x86_64.tar.gz" \
  "tmux-$version-linux-arm64.tar.gz" \
  "tmux-$version-macos-x86_64.tar.gz" \
  "tmux-$version-macos-arm64.tar.gz" \
  LICENSES.tar.gz SHA256SUMS; do
  if [[ ! -f $dist_dir/$asset ]]; then
    printf 'Missing expected release asset %s in %s.\n' "$asset" "$dist_dir" >&2
    exit 1
  fi
done
asset_count=$(find "$dist_dir" -maxdepth 1 -type f | wc -l)
if [[ $asset_count -ne 6 ]]; then
  printf 'Expected exactly 6 release assets in %s, found %s.\n' "$dist_dir" "$asset_count" >&2
  exit 1
fi

# Resolve a tag to its commit, dereferencing annotated tags.
tag_commit() {
  local ref object_type object_sha
  ref=$(gh api "repos/$repo/git/ref/tags/$tag")
  object_type=$(jq -r '.object.type' <<<"$ref")
  object_sha=$(jq -r '.object.sha' <<<"$ref")
  if [[ $object_type == tag ]]; then
    gh api "repos/$repo/git/tags/$object_sha" --jq '.object.sha'
  else
    printf '%s\n' "$object_sha"
  fi
}

expected=$(
  cd "$dist_dir"
  for file in *; do
    [[ -f $file ]] || continue
    sum=$(sha256sum "$file")
    printf 'sha256:%s  %s\n' "${sum%% *}" "$file"
  done | sort
)
if [[ -z $expected ]]; then
  printf 'No release assets in %s.\n' "$dist_dir" >&2
  exit 1
fi

# A release already published for this tag is never overwritten.
# A leftover draft is restaged only when provably this workflow's own.
existing=$(
  gh api --paginate --slurp "repos/$repo/releases?per_page=100" |
    jq -c --arg tag "$tag" '[.[][] | select(.tag_name == $tag)]'
)
count=$(jq 'length' <<<"$existing")
if [[ $count -gt 1 ]]; then
  printf 'Multiple releases exist for %s; refusing to publish.\n' "$tag" >&2
  exit 1
elif [[ $count -eq 1 ]]; then
  if [[ $(jq -r '.[0].draft' <<<"$existing") != true ]]; then
    printf 'Release %s is already published; refusing to overwrite it.\n' "$tag" >&2
    exit 1
  fi
  author=$(jq -r '.[0].author.login' <<<"$existing")
  # target_commitish is not proof once the tag pre-exists; the tag
  # ref itself must still point at the build commit.
  tag_sha=$(tag_commit)
  if [[ $author != 'github-actions[bot]' || $tag_sha != "$target_sha" ]]; then
    printf 'Draft %s is not provably this workflow'\''s own (author %s, tag at %s); inspect it manually.\n' \
      "$tag" "$author" "$tag_sha" >&2
    exit 1
  fi
  printf 'Deleting interrupted draft %s to restage it.\n' "$tag"
  gh api --method DELETE "repos/$repo/releases/$(jq -r '.[0].id' <<<"$existing")" --silent
fi

gh release create "$tag" \
  --draft \
  --verify-tag \
  --target "$target_sha" \
  --repo "$repo" \
  --title "tmux $tag" \
  --notes "Sixel-enabled builds of tmux version $version for Linux (musl) and macOS." \
  "$dist_dir"/*

release_id=$(
  gh api --paginate --slurp "repos/$repo/releases?per_page=100" |
    jq -er --arg tag "$tag" \
      '[.[][] | select(.tag_name == $tag and .draft)]
       | if length == 1 then .[0].id else error("expected one draft") end'
)

verify_inventory() {
  local release_json=$1 label=$2 uploaded
  uploaded=$(jq -r '.assets[] | "\(.digest)  \(.name)"' <<<"$release_json" | sort)
  if [[ $uploaded != "$expected" ]]; then
    printf '%s asset inventory or digests do not match the verified build.\n' "$label" >&2
    exit 1
  fi
  if [[ $(jq '[.assets[] | select(.state != "uploaded")] | length' <<<"$release_json") -ne 0 ]]; then
    printf '%s has assets that are not fully uploaded.\n' "$label" >&2
    exit 1
  fi
}

draft=$(gh api "repos/$repo/releases/$release_id")
tag_sha=$(tag_commit)
if [[ $(jq -r '.tag_name' <<<"$draft") != "$tag" ||
      $(jq -r '.draft' <<<"$draft") != true ||
      $tag_sha != "$target_sha" ]]; then
  printf 'Draft %s does not target the build commit; refusing to publish.\n' "$tag" >&2
  exit 1
fi
verify_inventory "$draft" "Draft $tag"

gh api --method PATCH "repos/$repo/releases/$release_id" \
  -F draft=false -F prerelease=false --silent

published=$(gh api "repos/$repo/releases/$release_id")
if [[ $(jq -r '.draft' <<<"$published") != false ||
      $(jq -r '.prerelease' <<<"$published") != false ||
      $(jq -r '.published_at' <<<"$published") == null ]]; then
  printf 'Release %s did not publish cleanly.\n' "$tag" >&2
  exit 1
fi
verify_inventory "$published" "Release $tag"
if [[ $(tag_commit) != "$target_sha" ]]; then
  printf 'Tag %s moved during publication; inspect release %s.\n' "$tag" "$tag" >&2
  exit 1
fi
if [[ $(jq -r '.immutable' <<<"$published") != true ]]; then
  printf 'ALARM: release %s published but is not immutable; enable immutable releases and do not adopt it.\n' \
    "$tag" >&2
  exit 1
fi
printf 'Published %s with %s verified assets.\n' "$tag" "$(wc -l <<<"$expected")"
