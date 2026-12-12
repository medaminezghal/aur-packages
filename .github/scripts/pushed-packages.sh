#!/usr/bin/env bash
# List the package folders a push to main changed, for the publish workflows.
# Covers every commit of the push (a PR merged by rebase pushes several), not
# only the last one.
#
# Usage: pushed-packages.sh <repo|aur|base> <before> [<after>]
#   <before>: the commit main was at before the push (github.event.before). When
#             it is missing or unknown (new branch, shallow clone), <after>^1 is used.
#   <after>:  defaults to HEAD.
#
# repo: one line per folder, "publish <dir>" for a PKGBUILD added or changed,
#       "remove <dir>" for one deleted, or the old folder of one renamed with
#       changes. A PKGBUILD moved without changes (R100) is already in the
#       pacman repository and is left out.
# aur:  one "<dir>" line per folder to push to the AUR: added or changed, or
#       moved out of external/ without changes (the owner became its maintainer
#       on the AUR, so it was never pushed from here). Folders in external/ (AUR
#       packages maintained by others) and deleted PKGBUILDs are left out.
# base: the commit the changes are taken from (<before>, or <after>^1), e.g. to
#       read a deleted PKGBUILD.
set -euo pipefail

mode=${1:?usage: pushed-packages.sh <repo|aur|base> <before> [<after>]}
before=${2:-}
after=${3:-HEAD}

if [[ -z "$before" || "$before" =~ ^0+$ ]] || ! git cat-file -e "$before^{commit}" 2> /dev/null; then
  before="$after^1"
fi

changes() {
  git diff-tree -r --name-status -M "$before" "$after" -- '*/PKGBUILD'
}

case "$mode" in
  base)
    git rev-parse "$before"
    ;;
  repo)
    changes | awk '
      $1 == "R100" { next }
      $1 ~ /^R/    { print "publish " $3; print "remove " $2; next }
      $1 == "D"    { print "remove " $2; next }
                   { print "publish " $2 }' \
      | sed 's|/PKGBUILD$||' | sort -u
    ;;
  aur)
    changes | awk '
      $1 == "D"                            { next }
      $1 == "R100" && $2 !~ /^external\// { next }
      $NF ~ /^external\//                  { next }
                                           { print $NF }' \
      | sed 's|/PKGBUILD$||' | sort -u
    ;;
  *)
    echo "::error::Unknown mode: $mode" >&2
    exit 1
    ;;
esac
