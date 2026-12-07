#!/usr/bin/env bash
# Check commit subjects against the Conventional Commits rule in docs/development.md, which
# the release notes depend on (cliff.toml sorts them by type).
#
#   scripts/check-commits.sh --range <a>..<b>   every non-merge commit in a range (CI)
#   scripts/check-commits.sh --file <path>      a commit message file (.githooks/commit-msg)
#   scripts/check-commits.sh --subject <text>   one subject, e.g. a PR title that becomes
#                                               the subject of a squash merge
set -euo pipefail

types="feat|fix|perf|refactor|docs|test|build|ci|chore|style|revert"
pattern="^($types)(\([a-z0-9][a-z0-9/._-]*\))?!?: [^ ].*"
failed=0

check() {   # check <subject> <where>
  local subject="$1" where="$2"
  # Subjects git writes itself are fine: merges, reverts, and fixup!/squash! for autosquash.
  [[ "$subject" =~ ^(Merge\ |Revert\ \"|fixup!\ |squash!\ |amend!\ ) ]] && return 0
  if [[ ! "$subject" =~ $pattern ]]; then
    printf '::error::%s: subject must look like "type(scope): description" with type one of %s: %s\n' \
      "$where" "${types//|/, }" "$subject"
    failed=1
  elif (( ${#subject} > 72 )); then
    printf '::error::%s: subject is %d characters, the limit is 72: %s\n' "$where" "${#subject}" "$subject"
    failed=1
  fi
}

case "${1:-}" in
  --range)
    range="${2:?--range needs <a>..<b>}"
    while IFS=$'\t' read -r sha subject; do
      check "$subject" "commit ${sha:0:7}"
    done < <(git log --no-merges --format=$'%H\t%s' "$range")
    ;;
  --file)
    # First line that isn't a comment (git strips "#" lines after the hook runs).
    subject="$(grep -v '^#' "${2:?--file needs a path}" | head -n 1 || true)"
    check "$subject" "commit message"
    ;;
  --subject)
    check "${2?--subject needs text}" "title"
    ;;
  *)
    echo "usage: $0 --range <a>..<b> | --file <path> | --subject <text>" >&2
    exit 2
    ;;
esac

if (( failed )); then
  echo "See docs/development.md › Commit messages." >&2
fi
exit "$failed"
