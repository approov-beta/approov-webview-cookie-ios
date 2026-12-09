#!/usr/bin/env bash
#
# Fails when a tracked file, a commit message in BASE..HEAD, or the pull request's title or body
# contains a local macOS home path or a private key. Only file names, line numbers and commit
# hashes are printed.
#
# Customer names are not checked here: listing them in a public repository would leak them.
# Reviewers catch those.
#
# Usage: [PR_TEXT=...] .github/scripts/check-private-text.sh [BASE] [HEAD]

set -euo pipefail

# [s] keeps this file from matching its own pattern. The second form is the JSON-escaped path.
pattern='/User[s]/|\\/User[s]\\/|BEGIN [A-Z ]*PRIVATE KEY'

base=${1:-}
head=${2:-HEAD}
found=0

if matches=$(git grep -nIE -e "$pattern" "$head" -- . | cut -d: -f2,3 | sort -u) && [[ -n $matches ]]; then
  while IFS= read -r m; do echo "::error file=${m%%:*},line=${m##*:}::Local path or private key in a tracked file"; done <<< "$matches"
  found=1
fi

# A new branch pushes with an all-zero "before" commit: then only HEAD's own message is checked.
if [[ -z $base || $base =~ ^0+$ ]] || ! git cat-file -e "$base^{commit}" 2>/dev/null; then
  commits=$(git rev-parse "$head")
else
  commits=$(git rev-list "$base..$head")
fi
for c in $commits; do
  if git show -s --format=%B "$c" | grep -qE -e "$pattern"; then
    echo "::error::Local path or private key in the message of commit $c"
    found=1
  fi
done

if [[ -n ${PR_TEXT:-} ]] && grep -qE -e "$pattern" <<< "$PR_TEXT"; then
  echo "::error::Local path or private key in the pull request title or body"
  found=1
fi

if (( found )); then
  echo "Remove it before merging. Amend or reword commits that carry it."
  exit 1
fi
echo "No local paths or private keys found."
