#!/usr/bin/env bash
# release.sh: the version (build.zig.zon, the one place that states it) and
# whether this run of ci.yml releases it, as the outputs `version`, `release`
# and `sha`. Run by its Version job, with the whole history and the tags; it
# changes nothing. It fails where the version cannot be released:
#   - a pull request into main that changes what a release ships without a
#     version newer than the last release's;
#   - a release asked for by hand (INPUT_RELEASE) that is not of main's
#     newest commit, or whose version has a tag already;
#   - a run by hand whose inputs do not go together: a dry run (INPUT_DRY_RUN)
#     never releases or signs, and a run to reuse (INPUT_REUSE_RUN) is for a
#     release, a signing or a dry run.
# It also gives `tree`, the tree this run builds, which pull request runs
# record; `want`, the tree a release looks for in a pull request run to reuse
# (reuse.sh tree); and `reuse`, whether this run looks for one.
#
# Until the first release (no v* tag yet) main also takes drafts (CLAUDE.md):
# a push to it releases nothing. When emanspeaks says RIPTIDE is ready,
# `ready` below becomes true on dev, and the merge that takes it into main is
# the first release (#822). From then on a push to main releases, as zfls's
# does, when its version has no tag and something a release ships has changed
# since the last one.
set -euo pipefail

ready=false

say() { echo "$*" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"; }
fail() { echo "::error::$*"; exit 1; }

version=$(sed -nE 's/^    \.version = "([^"]+)",$/\1/p' build.zig.zon)
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
  fail "cannot read a MAJOR.MINOR.PATCH .version from build.zig.zon (got '$version')"
last=$(git for-each-ref --count=1 --sort=-version:refname --format='%(refname:short)' 'refs/tags/v[0-9]*')
tagged=false
if git rev-parse -q --verify "refs/tags/v$version" > /dev/null; then tagged=true; fi
# whether this commit is main's newest; when main has moved on, the run for
# the newer commit releases it all
newest() { git fetch -q origin main && [ "$(git rev-parse FETCH_HEAD)" = "$(git rev-parse HEAD)" ]; }

# shellcheck source=changes.sh
source .github/workflows/changes.sh
release=false
case "$EVENT" in
  pull_request)
    if [ -z "$last" ]; then
      say "No release yet; v$version will be the first."
    elif [ -z "$(shipped_change "$last")" ]; then
      say "Nothing a release ships has changed since $last; merged, this makes no release."
    elif [ "$tagged" = true ] || [ "$(printf '%s\n' "$version" "${last#v}" | sort -V | tail -n 1)" != "$version" ]; then
      fail "build.zig.zon's version is $version, but $last is released: set a newer one on dev"
    else
      say "v$version is newer than the last release, $last; merged, it is released."
    fi
    ;;
  workflow_dispatch)
    if [ "${INPUT_DRY_RUN:-false}" = true ]; then
      [ "${INPUT_RELEASE:-false}" != true ] && [ "${INPUT_SIGN:-false}" != true ] ||
        fail "a dry run neither releases nor signs: leave release and sign out"
    elif [ -n "${INPUT_REUSE_RUN:-}" ] && [ "${INPUT_RELEASE:-false}" != true ] && [ "${INPUT_SIGN:-false}" != true ]; then
      fail "reuse_run is for a release, a signing or a dry run"
    fi
    if [ "${INPUT_RELEASE:-false}" = true ]; then
      [ "$REF" = refs/heads/main ] || fail "a release is made from main only, not from $REF"
      newest || fail "main has moved past this commit; start the release again"
      [ "$tagged" = false ] || fail "v$version is released already"
      release=true
    fi
    ;;
  push)
    if [ "$REF" != refs/heads/main ]; then
      say "Not main: nothing is released."
    elif [ -z "$last" ] && [ "$ready" != true ]; then
      say "A draft: until RIPTIDE is ready for its first release, a push to main releases nothing."
    elif [ -n "$last" ] && [ -z "$(shipped_change "$last")" ]; then
      say "Nothing a release ships has changed since $last: no release."
    elif [ "$tagged" = true ]; then
      echo "::warning::main holds v$version, which is released already; testing only. Set a newer version on dev and merge it."
    elif ! newest; then
      say "main has moved past this commit: testing only."
    else
      release=true
    fi
    ;;
  *) fail "no such event here: $EVENT" ;;
esac

dry=${INPUT_DRY_RUN:-false}
reuse=false
if [ "$release" = true ] || [ "$dry" = true ]; then reuse=true; fi
tree=$(git rev-parse 'HEAD^{tree}')
want=$(bash .github/workflows/reuse.sh tree "$dry")
{
  echo "version=$version"
  echo "release=$release"
  echo "sha=$(git rev-parse HEAD)"
  echo "tree=$tree"
  echo "want=$want"
  echo "reuse=$reuse"
} >> "${GITHUB_OUTPUT:-/dev/stdout}"
say "v$version at $(git rev-parse HEAD) (tree $tree), release: $release, dry run: $dry"
[ "$reuse" = false ] || say "A release of the tree $want: it looks for a pull request run that built it."
