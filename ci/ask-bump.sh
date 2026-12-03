#!/bin/bash
# Move the build to a released ASK tag: ASK_REF in pins.sh, and KERNEL_VERSION
# with it when the release cuts its line against another kernel (LINUX_VERSION
# in ASK's linux-ask_<line>.bb; prepare-tree.sh refuses a mismatch). The kernel
# tree is built by ASK's own tool, so a kernel move is only a version change
# here; the build shows whether VyOS's kernel patches still apply.
#
#   ci/ask-bump.sh [--commit] <mono-X.Y.Z | X.Y.Z>
#     --commit  commit the change (needs a clean tree)
#
# Exit 2: the tag is not released for ASK_LINE (its RELEASED_LINES does not
# list it), so it is not for this build. Already pinned to the tag: no change,
# exit 0. The tag is read from ASK_REPO as pins.sh has it, never from a local
# override in pins.local.sh.
set -euo pipefail

TOP=$(cd "$(dirname "$0")/.." && pwd)
PINS=$TOP/pins.sh
COMMIT=""
[ "${1:-}" = --commit ] && { COMMIT=1; shift; }
TAG=${1:?usage: $0 [--commit] <mono-X.Y.Z>}
case "$TAG" in mono-*) ;; *) TAG=mono-$TAG ;; esac
[[ "$TAG" =~ ^mono-[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "E: not an ASK release tag: $TAG" >&2; exit 1; }

pin() { sed -n "s/^$1=//p" "$PINS"; }
ASK_REPO=$(pin ASK_REPO); ASK_LINE=$(pin ASK_LINE)
OLD_REF=$(pin ASK_REF);   OLD_K=$(pin KERNEL_VERSION)
ASK_WEB=${ASK_REPO%.git}

if [ -n "$COMMIT" ] && [ -n "$(git -C "$TOP" status --porcelain)" ]; then
    echo "E: uncommitted changes; refusing to commit" >&2; exit 1
fi

# The tag alone, without file contents until they are read: under a second.
ASK=$(mktemp -d)
trap 'rm -rf "$ASK"' EXIT
git init -q --bare "$ASK"
git -C "$ASK" fetch -q --depth 1 --filter=blob:none "$ASK_REPO" "+refs/tags/$TAG:refs/tags/$TAG" \
    || { echo "E: $TAG is not in $ASK_REPO" >&2; exit 1; }

LINES=$(git -C "$ASK" show "$TAG:RELEASED_LINES" 2>/dev/null | sed 's/#.*//' | tr -s ' \t' '\n' | grep . || true)
printf '%s\n' "$LINES" | grep -qx "$ASK_LINE" || {
    echo "I: $TAG is released for $(echo ${LINES:-none}), not the $ASK_LINE line; nothing to do" >&2
    exit 2
}
NEW_K=$(git -C "$ASK" show "$TAG:meta-ask/recipes-kernel/linux/linux-ask_$ASK_LINE.bb" \
    | sed -n 's/^LINUX_VERSION = "\(.*\)"/\1/p')
[ -n "$NEW_K" ] || { echo "E: no LINUX_VERSION in $TAG's linux-ask_$ASK_LINE.bb" >&2; exit 1; }

if [ "$OLD_REF" = "$TAG" ] && [ "$OLD_K" = "$NEW_K" ]; then
    echo "I: already on $TAG, Linux $NEW_K; nothing to do"
    exit 0
fi

sed -i "s/^ASK_REF=.*/ASK_REF=$TAG/" "$PINS"
if [ "$OLD_K" != "$NEW_K" ]; then
    sed -i "s/^KERNEL_VERSION=.*/KERNEL_VERSION=$NEW_K/; s/^KERNEL_REVISION=.*/KERNEL_REVISION=1/" "$PINS"
    sed -i "s/(Linux $OLD_K,/(Linux $NEW_K,/" "$TOP/README.md"
    sed -i "s/line: $OLD_K +/line: $NEW_K +/; s/^kernel_version = \"$OLD_K\"/kernel_version = \"$NEW_K\"/" \
        "$TOP/image/flavors/mono-gateway-dk.toml"
    KLINE="It cuts the $ASK_LINE line against Linux $NEW_K, so the kernel moves from $OLD_K."
else
    KLINE="The kernel stays at Linux $NEW_K."
fi
echo "I: $OLD_REF -> $TAG, Linux $OLD_K -> $NEW_K"

[ -n "$COMMIT" ] || exit 0
{
    echo "Move to ASK $TAG"
    echo
    echo "$TAG is released for the $ASK_LINE line. $KLINE" | fmt -w 72
    echo "Its release message: $ASK_WEB/releases/tag/$TAG"
    echo
    echo "Made by ci/ask-bump.sh for the ask-release workflow."
} | git -C "$TOP" commit -q -a -F -
echo "I: committed $(git -C "$TOP" log -1 --format='%h %s')"
