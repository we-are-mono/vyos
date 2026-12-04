#!/bin/bash
# Does the pinned vyos-build still match VyOS's rolling repository?
#
#   ci/vyos-drift.sh
#
# The four VyOS packages whose kernel modules we rebuild (nat-rtsp, jool,
# vyos-ipt-netflow, accel-ppp-ng) come from VyOS's rolling repository, which
# carries only current versions, and their module sources from vyos-build at
# VYOS_BUILD_REF. When VyOS moves one of them on, the packages step stops
# (packages/build-packages.sh, upstream_deb). This runs the same check alone,
# in seconds, so the drift shows before a release build finds it. For each
# package that moved it names the vyos-build commit that builds the new one,
# and says whether the build container changed on the way there.
#
# Exit 0: all four match. Exit 1: drift (or the check could not run).
set -euo pipefail

TOP=$(cd "$(dirname "$0")/.." && pwd)
pin() { sed -n "s/^$1=//p" "$TOP/pins.sh"; }
VYOS_BUILD_REPO=$(pin VYOS_BUILD_REPO)
VYOS_BUILD_REF=$(pin VYOS_BUILD_REF)
VYOS_REPO=https://packages.vyos.net/repositories/rolling
TOML=scripts/package-build/linux-kernel/package.toml
JOOL=scripts/package-build/linux-kernel/build-jool.sh

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# vyos-build's history without file contents until they are read: a few MB.
git clone -q --bare --filter=blob:none --single-branch --branch rolling "$VYOS_BUILD_REPO" "$TMP/vb.git"
VB() { git -C "$TMP/vb.git" "$@"; }
VB cat-file -e "$VYOS_BUILD_REF^{commit}" 2>/dev/null \
    || VB fetch -q origin "$VYOS_BUILD_REF"
curl -sSfL "$VYOS_REPO/dists/rolling/main/binary-arm64/Packages.gz" | gunzip > "$TMP/Packages"

# src_id <ref> <package>: what vyos-build at <ref> builds the package from: a
# commit id from package.toml, or for Jool its release version.
src_id() {
    if [ "$2" = jool ]; then
        echo "$(VB show "$1:$JOOL" | sed -n 's/^PACKAGE_VERSION=//p')-"
        return
    fi
    local name=$2
    [ "$name" = vyos-ipt-netflow ] && name=ipt-netflow
    VB show "$1:$TOML" | python3 -I -c '
import sys, tomllib
name = sys.argv[1]
for p in tomllib.loads(sys.stdin.read())["packages"]:
    if p["name"] == name:
        print(p["commit_id"]); break
else:
    sys.exit(f"{name} not in package.toml")
' "$name"
}
index_field() {
    awk -v p="$1" -v f="$2:" '$1=="Package:" {cur=$2} cur==p && $1==f {print $2; exit}' "$TMP/Packages"
}

drift=0
for pkg in nat-rtsp jool vyos-ipt-netflow accel-ppp-ng; do
    id=$(src_id "$VYOS_BUILD_REF" "$pkg")
    ver=$(index_field "$pkg" Version)
    file=$(basename "$(index_field "$pkg" Filename)")
    if [ -z "$file" ]; then
        echo "W: $pkg is not in VyOS's arm64 index (the build falls back to a cached copy, if it has one)"
        continue
    fi
    case "$ver $file" in
        *"$id"*) echo "I: $pkg $ver matches vyos-build ${VYOS_BUILD_REF:0:12} ($id)"; continue ;;
    esac
    drift=1
    echo "E: VyOS's repository has $pkg $ver ($file); vyos-build ${VYOS_BUILD_REF:0:12} builds it from $id"
    # The rolling commit that switched to the source the index has, if any.
    new=$(src_id rolling "$pkg" 2>/dev/null || true)
    if [ -n "$new" ] && [[ "$ver $file" == *"$new"* ]]; then
        if [ "$pkg" = jool ]; then path=$JOOL; else path=$TOML; fi
        c=$(VB log -1 --format=%H -S "${new%-}" rolling -- "$path")
        echo "E:   vyos-build $(VB log -1 --format='%h (%ad, %s)' --date=short "$c") builds it: move VYOS_BUILD_REF to $c"
        if ! VB diff --quiet "$VYOS_BUILD_REF" "$c" -- docker; then
            echo "E:   its container changed on the way: rebuild the arm64 one (vyos-build-image.yml) and update both VYOS_BUILD_IMAGE pins"
        fi
    else
        echo "E:   vyos-build rolling builds it from ${new:-nothing it names}, which does not match either"
    fi
done
exit $drift
