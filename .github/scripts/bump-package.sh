#!/usr/bin/env bash
# Bump one package to a new upstream version and update its checksums.
#
# Usage: bump-package.sh <dir> <pkgver>
# Prints what was done: "version" (new pkgver, pkgrel=1), "checksum" (same
# pkgver, pkgrel+1, e.g. a re-tagged release) or "skip" (older than packaged).
# Must run as root on Arch (makepkg runs as the tmpbuilder user).
set -euo pipefail

pkgdir=$(realpath "${1:?usage: bump-package.sh <dir> <pkgver>}")
pkgver=${2:?usage: bump-package.sh <dir> <pkgver>}

current_pkgver=$(bash -c "source '$pkgdir/PKGBUILD' && echo \$pkgver")
current_pkgrel=$(bash -c "source '$pkgdir/PKGBUILD' && echo \$pkgrel")

# Skip if the incoming version is older than what's already packaged.
# vercmp returns: <0 if $1 < $2, 0 if equal, >0 if $1 > $2
cmp=$(vercmp "$pkgver" "$current_pkgver")

if (( cmp < 0 )); then
  echo "$pkgdir: incoming version $pkgver is older than current $current_pkgver, skipping." >&2
  echo skip
  exit 0
fi

if (( cmp == 0 )); then
  new_pkgrel=$((current_pkgrel + 1))
  sed -i "s/^pkgrel=.*/pkgrel=$new_pkgrel/" "$pkgdir/PKGBUILD"
  bump_type=checksum
  echo "$pkgdir: same version, incrementing pkgrel to $new_pkgrel" >&2
else
  sed -i "s/^pkgver=.*/pkgver=$pkgver/" "$pkgdir/PKGBUILD"
  sed -i "s/^pkgrel=.*/pkgrel=1/"       "$pkgdir/PKGBUILD"
  bump_type=version
  echo "$pkgdir: new version $current_pkgver → $pkgver" >&2
fi

tmpdir=$(mktemp -d)
cp "$pkgdir"/* "$tmpdir/"
id tmpbuilder > /dev/null 2>&1 || useradd -m tmpbuilder
chown -R tmpbuilder:tmpbuilder "$tmpdir"
new_checksums=$(sudo -u tmpbuilder bash -c "cd \"$tmpdir\" && makepkg -g")
rm -rf "$tmpdir"

if [[ -n "$new_checksums" ]]; then
  awk -v new="$new_checksums" '
    /^(ck|md5|sha[0-9]+|b2)sums(_[a-z0-9_]+)?=/ {
      if (!inserted) {
        print new
        inserted=1
      }
      in_block=1
      if (/\)$/) in_block=0
      next
    }
    in_block {
      if (/\)/) in_block=0
      next
    }
    { print }
  ' "$pkgdir/PKGBUILD" > "$pkgdir/PKGBUILD.tmp" && mv "$pkgdir/PKGBUILD.tmp" "$pkgdir/PKGBUILD"
else
  echo "$pkgdir: no generic sources to checksum, keeping existing checksums." >&2
fi

echo "$bump_type"
