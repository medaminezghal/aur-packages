#!/usr/bin/env bash
# Plan the build check of a PR: find the package folders whose PKGBUILD changed
# and split them into rounds. A package that depends on another package of the
# same PR is built in a later round, with that package's build installed, so it
# is never built against the older version from the pacman repository.
#
# Usage: plan-builds.sh <base-ref> [<dir>...]
#   With dirs, plan exactly those (workflow_dispatch); otherwise the folders whose
#   PKGBUILD changed between the merge base of <base-ref> and HEAD.
#
# Prints, and writes to $GITHUB_OUTPUT when set:
#   round1..round$MAX_ROUNDS  JSON arrays of {"dir": ..., "deps": "<dir> <dir>"},
#                             deps being every package of the PR it needs, also
#                             through other packages of the PR.
# Fails when the packages depend on each other in a cycle, or need more rounds
# than the workflow has jobs for.
set -euo pipefail

# As many rounds as the workflow has round jobs.
workflow=$(dirname "$0")/../workflows/build-test-package.yml
MAX_ROUNDS=${MAX_ROUNDS:-$(grep -cE '^  round[0-9]+:$' "$workflow")}
base=${1:?usage: plan-builds.sh <base-ref> [<dir>...]}
shift

if (( $# > 0 )); then
  dirs=("$@")
else
  # A PKGBUILD moved to another folder without changes (R100) needs no new build,
  # and a deleted one (D) nothing to build.
  mapfile -t dirs < <(git diff --name-status -M "$base...HEAD" -- '*/PKGBUILD' \
                        | awk '$1 != "R100" && $1 != "D" { print $NF }' \
                        | sed 's|/PKGBUILD$||' \
                        | sort -u)
fi

for dir in "${dirs[@]}"; do
  [[ -f "$dir/PKGBUILD" ]] || { echo "::error::$dir/PKGBUILD not found"; exit 1; }
done

# Names each package folder makes (pkgname, provides) and needs to build
# (depends, makedepends) or to test (checkdepends), version constraints removed.
declare -A provides build_needs check_needs
names() { # dir arrays...
  (cd "$1" && shift && bash -c 'source PKGBUILD > /dev/null
    for a in "$@"; do eval "printf \"%s\n\" \"\${$a[@]}\""; done' _ "$@") \
    | sed 's/[<>=].*//' | grep -v '^$' | sort -u || true
}
for dir in "${dirs[@]}"; do
  provides[$dir]=$(names "$dir" pkgname provides)
  build_needs[$dir]=$(names "$dir" depends makedepends)
  check_needs[$dir]=$(names "$dir" checkdepends)
done

# uses dir other kind: whether dir needs a package of other to build or to test
uses() {
  local list
  [[ "$3" == build ]] && list=${build_needs[$1]} || list=${check_needs[$1]}
  [[ -n "$list" && -n "${provides[$2]}" ]] \
    && grep -qxFf <(printf '%s\n' "${provides[$2]}") <<< "$list"
}

# direct[dir]: the other folders of the PR whose packages dir needs
declare -A direct
for dir in "${dirs[@]}"; do direct[$dir]=""; done

# needed dir: every folder dir needs, directly or through others, one per line.
# Folder names have no spaces, so splitting the lists on them is safe.
needed() {
  local -A seen=()
  # shellcheck disable=SC2206
  local queue=(${direct[$1]}) d
  while (( ${#queue[@]} > 0 )); do
    d=${queue[0]}
    queue=("${queue[@]:1}")
    [[ -n "${seen[$d]:-}" ]] && continue
    seen[$d]=1
    # shellcheck disable=SC2206
    queue+=(${direct[$d]})
  done
  (( ${#seen[@]} > 0 )) && printf '%s\n' "${!seen[@]}" | sort
  return 0
}

for dir in "${dirs[@]}"; do
  for other in "${dirs[@]}"; do
    [[ "$other" != "$dir" ]] && uses "$dir" "$other" build && direct[$dir]+=" $other"
  done
done
# A test dependency that would close a cycle is left out: that package is then
# tested with the version from the pacman repository.
for dir in "${dirs[@]}"; do
  for other in "${dirs[@]}"; do
    [[ "$other" == "$dir" ]] && continue
    [[ " ${direct[$dir]} " == *" $other "* ]] && continue
    uses "$dir" "$other" check || continue
    if needed "$other" | grep -qxF "$dir"; then
      echo "::notice::$dir is tested with $other from the pacman repository: $other needs $dir (cycle)"
    else
      direct[$dir]+=" $other"
    fi
  done
done

# Rounds: a folder goes in the first round after every folder it needs.
declare -A round
left=("${dirs[@]}")
r=0
while (( ${#left[@]} > 0 )); do
  r=$((r + 1))
  ready=()
  for dir in "${left[@]}"; do
    ok=true
    for dep in ${direct[$dir]}; do
      if [[ -z "${round[$dep]:-}" ]] || (( ${round[$dep]} >= r )); then
        ok=false
        break
      fi
    done
    $ok && ready+=("$dir")
  done
  if (( ${#ready[@]} == 0 )); then
    echo "::error::These packages depend on each other in a cycle: ${left[*]}"
    exit 1
  fi
  for dir in "${ready[@]}"; do round[$dir]=$r; done
  rest=()
  for dir in "${left[@]}"; do [[ -n "${round[$dir]:-}" ]] || rest+=("$dir"); done
  left=("${rest[@]}")
done

if (( r > MAX_ROUNDS )); then
  echo "::error::The packages need $r build rounds, but build-test-package.yml has $MAX_ROUNDS. Add round jobs to it (see the comment at its top)."
  exit 1
fi

for (( i = 1; i <= MAX_ROUNDS; i++ )); do
  json=$(for dir in "${dirs[@]}"; do
           if [[ "${round[$dir]:-}" == "$i" ]]; then
             jq -cn --arg dir "$dir" --arg deps "$(needed "$dir" | xargs)" '{dir: $dir, deps: $deps}'
           fi
         done | jq -cs .)
  echo "round$i=$json"
  [[ -n "${GITHUB_OUTPUT:-}" ]] && echo "round$i=$json" >> "$GITHUB_OUTPUT"
done

if (( ${#dirs[@]} == 0 )); then
  echo "No PKGBUILD changes, nothing to build."
fi
