#!/usr/bin/env bash
# Add built packages to the pacman repository hosted on this repo's GitHub
# release, delete the files of the versions they replace, and remove the
# packages that were deleted from this repository.
#
# Usage: update-pacman-repo.sh [package file]...
# Env:   REPO_NAME, RELEASE_TAG, GITHUB_REPOSITORY, GH_TOKEN,
#        GPG_KEY (fingerprint of the signing key, usable through gpg-agent),
#        REMOVE (optional, space-separated pkgbase or package names to remove
#        from the repository; packages published in this run are never removed)
set -euo pipefail

: "${REPO_NAME:?}" "${RELEASE_TAG:?}" "${GITHUB_REPOSITORY:?}" "${GPG_KEY:?}"
read -ra remove <<< "${REMOVE:-}"
(( $# > 0 || ${#remove[@]} > 0 )) || { echo "::error::No package files and nothing to remove"; exit 1; }

db="$REPO_NAME.db.tar.zst"
files_db="$REPO_NAME.files.tar.zst"
work=$(mktemp -d)
scripts=$(dirname "$(realpath "$0")")

# Every call to GitHub is tried again until it works.
gh() {
  "$scripts/gh-retry.sh" "$@"
}

assets() {
  gh release view "$RELEASE_TAG" -R "$GITHUB_REPOSITORY" --json assets -q '.assets[].name'
}

sign() {
  gpg --batch --yes --use-agent --detach-sign --no-armor -u "$GPG_KEY" -o "$1.sig" "$1"
}

if ! gh release view "$RELEASE_TAG" -R "$GITHUB_REPOSITORY" > /dev/null 2>&1; then
  if (( $# == 0 )); then
    echo "The repository is not published yet, nothing to remove."
    exit 0
  fi
  gh release create "$RELEASE_TAG" -R "$GITHUB_REPOSITORY" \
    --title "pacman repository" \
    --notes "Prebuilt packages used by the build checks. Managed by the publish-to-repo workflow." \
    --latest=false
fi

existing=$(assets)
for f in "$db" "$files_db"; do
  # The plain copy holds the same data, for when a failed upload left only that one.
  for copy in "$f" "${f%.tar.zst}"; do
    if grep -qxF "$copy" <<< "$existing"; then
      gh release download "$RELEASE_TAG" -R "$GITHUB_REPOSITORY" -p "$copy" -O "$work/$f" --clobber
      break
    fi
  done
done

# Map each package name to the file name and pkgbase the repository currently holds for it.
declare -A old=() old_base=() old_entry=()
to_delete=()
mkdir "$work/dbx" "$work/filesx"
if [[ -f "$work/$db" ]]; then
  bsdtar -xf "$work/$db" -C "$work/dbx"
fi
read_db() {
  local desc name file
  for desc in "$work"/dbx/*/desc; do
    [[ -f "$desc" ]] || continue
    name=$(sed -n '/^%NAME%$/{n;p;q}' "$desc")
    file=$(sed -n '/^%FILENAME%$/{n;p;q}' "$desc")
    old[$name]=$file
    old_base[$name]=$(sed -n '/^%BASE%$/{n;p;q}' "$desc")
    old_entry[$name]=$(basename "$(dirname "$desc")")
  done
}
read_db

# The files database holds the same entries: take from it those the database lost, as
# long as their package is still in the release.
if [[ -f "$work/$files_db" ]]; then
  bsdtar -xf "$work/$files_db" -C "$work/filesx"
  restored=0
  for desc in "$work"/filesx/*/desc; do
    [[ -f "$desc" ]] || continue
    name=$(sed -n '/^%NAME%$/{n;p;q}' "$desc")
    file=$(sed -n '/^%FILENAME%$/{n;p;q}' "$desc")
    if [[ -z "${old[$name]:-}" ]] && grep -qxF "$file" <<< "$existing"; then
      entry=$(basename "$(dirname "$desc")")
      mkdir "$work/dbx/$entry"
      cp "$desc" "$work/dbx/$entry/desc"
      restored=$((restored + 1))
    fi
  done
  if (( restored > 0 )); then
    echo "::warning::Restored $restored package(s) missing from the database."
    bsdtar --zstd -cf "$work/$db" -C "$work/dbx" .
    read_db
  fi

  # Older versions it still lists beside the current one, as the lost database didn't
  # say they were replaced.
  stale=false
  for desc in "$work"/filesx/*/desc; do
    [[ -f "$desc" ]] || continue
    name=$(sed -n '/^%NAME%$/{n;p;q}' "$desc")
    file=$(sed -n '/^%FILENAME%$/{n;p;q}' "$desc")
    if [[ -n "${old[$name]:-}" && "${old[$name]}" != "$file" && -d "$work/filesx/${old_entry[$name]}" ]]; then
      echo "Removing the old entry of $name ($file)."
      rm -r "$(dirname "$desc")"
      to_delete+=("$file" "$file.sig")
      stale=true
    fi
  done
  if $stale; then
    bsdtar --zstd -cf "$work/$files_db" -C "$work/filesx" .
  fi
fi

# Never start a new database over an existing repository.
if (( ${#old[@]} == 0 )) && grep -q '\.pkg\.tar\.[a-z0-9]*$' <<< "$existing"; then
  echo "::error::The release holds packages but no usable database, not replacing it."
  exit 1
fi

new_pkgs=()
declare -A new_names=() new_bases=()
for pkg in "$@"; do
  info=$(bsdtar -xOf "$pkg" .PKGINFO)
  if grep -qxF 'xdata = pkgtype=debug' <<< "$info"; then
    echo "Skipping debug package $(basename "$pkg")"
    continue
  fi
  name=$(sed -n 's/^pkgname = //p' <<< "$info")
  pkgbase=$(sed -n 's/^pkgbase = //p' <<< "$info")
  new_names[$name]=1
  new_bases[${pkgbase:-$name}]=1

  # GitHub renames release assets with ':' (epoch), so store them with '_'.
  # repo-add records this file name, which is the name pacman downloads.
  base=$(basename "$pkg")
  file=${base//:/_}
  cp "$pkg" "$work/$file"
  sign "$work/$file"
  new_pkgs+=("$file")

  if [[ -n "${old[$name]:-}" && "${old[$name]}" != "$file" ]]; then
    to_delete+=("${old[$name]}" "${old[$name]}.sig")
  fi
done

# Packages to take out of the repository.
dropped=()
declare -A is_dropped=()

# Packages no longer built by a published pkgbase (removed from a split pkgname=()).
for name in "${!old[@]}"; do
  if [[ -n "${new_bases[${old_base[$name]:-$name}]:-}" && -z "${new_names[$name]:-}" ]]; then
    is_dropped[$name]=1
  fi
done

# Packages deleted from this repository: every package of a removed pkgbase, or the package itself.
for token in "${remove[@]}"; do
  found=false
  for name in "${!old[@]}"; do
    if [[ "$name" == "$token" || "${old_base[$name]:-$name}" == "$token" ]]; then
      found=true
      if [[ -n "${new_names[$name]:-}" ]]; then
        echo "Keeping $name: it is published by this run."
      else
        is_dropped[$name]=1
      fi
    fi
  done
  $found || echo "$token is not in the repository, nothing to remove."
done

for name in "${!is_dropped[@]}"; do
  dropped+=("$name")
  to_delete+=("${old[$name]}" "${old[$name]}.sig")
done

if (( ${#new_pkgs[@]} == 0 && ${#dropped[@]} == 0 )); then
  echo "Nothing to publish or remove."
  exit 0
fi

if (( ${#new_pkgs[@]} > 0 )); then
  (cd "$work" && repo-add --sign --key "$GPG_KEY" "$db" "${new_pkgs[@]}")
fi
if (( ${#dropped[@]} > 0 )); then
  (cd "$work" && repo-remove --sign --key "$GPG_KEY" "$db" "${dropped[@]}")
  printf 'Removed from repository: %s\n' "${dropped[@]}"
fi

# Plain copies under the names pacman requests (release assets can't be symlinks).
for f in "$REPO_NAME.db" "$REPO_NAME.files"; do
  cp --remove-destination "$work/$f.tar.zst" "$work/$f"
  cp --remove-destination "$work/$f.tar.zst.sig" "$work/$f.sig"
done
gpg --batch --armor --export "$GPG_KEY" > "$work/$REPO_NAME.asc"

upload() {
  # --clobber deletes the old file before it uploads the new one, so a failed upload
  # leaves neither: try again.
  local now try
  for try in 1 2 3 4 5; do
    gh release upload "$RELEASE_TAG" -R "$GITHUB_REPOSITORY" --clobber "${@/#/$work/}" && break
    (( try < 5 )) || { echo "::error::Could not upload $*"; exit 1; }
    echo "Upload failed, trying again..."
    sleep $((try * 10))
  done
  now=$(assets)
  for f in "$@"; do
    grep -qxF "$f" <<< "$now" || { echo "::error::Asset $f is missing after upload (renamed by GitHub?)"; exit 1; }
  done
}

# Packages first, then the database, so the database never points to missing files.
if (( ${#new_pkgs[@]} > 0 )); then
  pkg_assets=()
  for f in "${new_pkgs[@]}"; do
    pkg_assets+=("$f" "$f.sig")
  done
  upload "${pkg_assets[@]}"
fi
# One copy at a time, so the other one is still there if an upload fails.
for f in "$db" "$REPO_NAME.db" "$files_db" "$REPO_NAME.files"; do
  upload "$f" "$f.sig"
done
upload "$REPO_NAME.asc"

# Old files last, once the database no longer points to them. Everything is published by
# now, so a failure here is only a warning: the next run deletes what is left.
delete_asset() {
  local left
  if gh release delete-asset "$RELEASE_TAG" "$1" -R "$GITHUB_REPOSITORY" -y; then
    return 0
  fi
  # GitHub may have deleted it and still answered with an error, so the next try didn't find it.
  left=$(assets) && ! grep -qxF "$1" <<< "$left"
}

cleanup() {
  local now current f pkg failed=0
  local -A listed=() listed_names=() delete=()
  if ! now=$(assets) || ! current=$(bsdtar -xOf "$work/$db" '*/desc' | sed -n '/^%FILENAME%$/{n;p}') \
     || [[ -z "$current" ]]; then
    echo "::warning::Could not list the old files, they are left for the next run."
    return 0
  fi
  while read -r f; do
    listed[$f]=1
    listed_names[${f%-*-*-*}]=1
  done <<< "$current"
  for f in "${to_delete[@]}"; do
    delete[$f]=1
  done

  while read -r f; do
    pkg=${f%.sig}
    [[ "$pkg" == *.pkg.tar.* && -z "${listed[$pkg]:-}" ]] || continue
    # Also the files earlier runs left, but only those of a package the database holds
    # in another version: a package it doesn't hold at all may be one it lost.
    if [[ -z "${delete[$f]:-}" && -z "${listed_names[${pkg%-*-*-*}]:-}" ]]; then
      echo "::warning::$f is not in the database, keeping it."
      continue
    fi
    if delete_asset "$f"; then
      echo "Deleted old asset $f"
      continue
    fi
    echo "::warning::Could not delete old asset $f"
    failed=$((failed + 1))
    if (( failed == 3 )); then
      echo "::warning::Too many failures, the other old files are left for the next run."
      return 0
    fi
  done <<< "$now"
}
cleanup

if (( ${#new_pkgs[@]} > 0 )); then
  printf 'Published: %s\n' "${new_pkgs[@]}"
fi
