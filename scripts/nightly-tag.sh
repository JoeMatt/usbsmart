#!/bin/bash
# Used by the "Nightly release" workflow. Tags the checked-out branch with the next version when
# it has commits the latest version tag does not, and writes tag=vX.Y.Z to $GITHUB_OUTPUT.
# Only the first MARKETING_VERSION and CURRENT_PROJECT_VERSION in project.yml (the app's) change,
# with toolVersion in CLI/main.swift.
# BUMP is patch (default), minor or major. DRY_RUN=1 prints the decision and changes nothing.
set -euo pipefail

say() { echo "$*" >&2; }
field() { sed -n "s/^ *$1: \"\([0-9.]*\)\"\$/\1/p" project.yml | head -1; }
# set_field NAME VALUE: rewrite the first NAME line only.
set_field() {
  awk -v name="$1" -v value="$2" '
    !done && $1 == name ":" { sub(/"[^"]*"/, "\"" value "\""); done = 1 }
    { print }' project.yml > project.yml.new
  mv project.yml.new project.yml
}

last="$(git describe --tags --abbrev=0 --match 'v[0-9]*.[0-9]*.[0-9]*' 2>/dev/null || true)"
if [ -n "$last" ] && [ "$(git rev-list --count "$last..HEAD")" = 0 ]; then
  say "No commits since $last. Nothing to release."
  exit 0
fi

current="$(field MARKETING_VERSION)"
[[ "$current" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { say "No MARKETING_VERSION x.y.z in project.yml"; exit 1; }

if [ -z "${DRY_RUN:-}" ]; then
  sha="$(git rev-parse HEAD)"
  passed="$(gh api "repos/$GITHUB_REPOSITORY/actions/workflows/build.yml/runs?head_sha=$sha&status=success" --jq '.total_count')"
  if [ "$passed" = 0 ]; then
    say "The Build workflow has not passed for $sha. Not releasing tonight."
    exit 0
  fi
fi

# A version raised by hand since the last tag is released as it is.
if [ -n "$last" ] && [ "$current" = "${last#v}" ]; then
  IFS=. read -r major minor patch <<<"$current"
  case "${BUMP:-patch}" in
    major) new="$((major + 1)).0.0" ;;
    minor) new="$major.$((minor + 1)).0" ;;
    patch) new="$major.$minor.$((patch + 1))" ;;
    *) say "Unknown BUMP: $BUMP"; exit 1 ;;
  esac
else
  new="$current"
fi

if git rev-parse -q --verify "refs/tags/v$new" >/dev/null; then
  say "Tag v$new already exists but is not the latest tag on this branch."
  exit 1
fi

say "Releasing v$new (${last:-no earlier tag} has $(git rev-list --count ${last:+$last..}HEAD) newer commits)."
[ -z "${DRY_RUN:-}" ] || exit 0

if [ "$new" != "$current" ]; then
  build="$(field CURRENT_PROJECT_VERSION)"
  set_field MARKETING_VERSION "$new"
  set_field CURRENT_PROJECT_VERSION "$((build + 1))"
  [ "$(field MARKETING_VERSION)" = "$new" ]
  git config user.name 'github-actions[bot]'
  git config user.email '41898282+github-actions[bot]@users.noreply.github.com'
  # The command-line tool prints its own copy of the version.
  sed -i.bak "s/^let toolVersion = \"$current\"\$/let toolVersion = \"$new\"/" CLI/main.swift
  rm CLI/main.swift.bak
  git commit -q -m "Release $new" project.yml CLI/main.swift
fi

git tag "v$new"
git push --atomic origin "HEAD:$GITHUB_REF_NAME" "v$new"
echo "tag=v$new" >> "$GITHUB_OUTPUT"
