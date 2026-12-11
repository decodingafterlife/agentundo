#!/bin/bash
# Fails if a tracked file, or an untracked one that is not ignored (so a problem shows before it is
# staged), refers to the maintainer's local, untracked documents (the ignored notes folder and the
# agent instruction file). They are not in the repository, so a reference to them
# explains nothing to a reader: comments must state the rule itself.
set -euo pipefail
cd "$(dirname "$0")/.."

# SAFETY, SPEC and DEVELOPMENT as words or file names (identifiers such as DEVELOPMENT_TEAM do not
# match); PLAN and CLAUDE only as file names, since "QUERY PLAN" is ordinary SQL.
pattern='(^|[^A-Za-z0-9_])(notes/|(SAFETY|SPEC|DEVELOPMENT)(\.md)?([^A-Za-z0-9_]|$)|(PLAN|CLAUDE)\.md)'

# .gitignore must name the folder to ignore it; this script must name what it looks for.
# --untracked adds untracked files that are not ignored (as `git ls-files --others --exclude-standard`).
if git grep --untracked -nIE "$pattern" -- . ':!.gitignore' ':!scripts/check-no-local-notes.sh'; then
  echo "error: files above refer to local-only documents; explain the rule in place instead." >&2
  exit 1
fi
echo "No references to local-only documents."
