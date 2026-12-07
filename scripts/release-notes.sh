#!/usr/bin/env bash
# Print the release notes for a version tag, from the commits since the previous release
# (format and sections: cliff.toml). Used by .github/workflows/release.yml.
#
#   scripts/release-notes.sh v1.2.3          notes for an existing tag
#   scripts/release-notes.sh v1.2.3 HEAD     preview: notes for HEAD as if it were tagged v1.2.3
#
# A stable release covers everything since the previous stable release, so the notes of a
# v1.2.0 that followed v1.2.0-beta.1 and -beta.2 include what the betas shipped. A pre-release
# covers only what's new since the tag right before it.
set -euo pipefail

tag="${1:?usage: release-notes.sh <tag> [ref]}"
cd "$(dirname "$0")/.."

if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
  end="$tag"; tag_args=()
else
  end="${2:?tag $tag does not exist; pass the ref to preview, e.g. HEAD}"
  tag_args=(--tag "$tag")
fi

ignore_args=()
if [[ "$tag" == *-* ]]; then
  prev="$(git describe --tags --abbrev=0 --match 'v[0-9]*' "$end^" 2>/dev/null || true)"
else
  prev="$(git describe --tags --abbrev=0 --match 'v[0-9]*' --exclude '*-*' "$end^" 2>/dev/null || true)"
  ignore_args=(--ignore-tags '.*-.*')   # don't split the notes at the betas in between
fi

# git-cliff needs a range. With no earlier release, start at the root commit (the initial import,
# which the range itself leaves out).
from="${prev:-$(git rev-list --max-parents=0 "$end" | tail -n 1)}"
notes="$(git cliff "$from..$end" ${tag_args[@]+"${tag_args[@]}"} ${ignore_args[@]+"${ignore_args[@]}"} --strip all)"
[[ -n "$notes" ]] || notes="No user-facing changes."
printf '%s\n' "$notes"
if [[ -n "$prev" ]]; then
  printf '\n**Full changelog:** https://github.com/lictl/remote-mac/compare/%s...%s\n' "$prev" "$tag"
fi
