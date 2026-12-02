#!/bin/bash
# Draft the opening of the release notes for HEAD, with Claude. The ask-release
# workflow puts it above the test pre-release's own notes (versions, install
# and upgrade), where it is read and edited before the release is approved;
# this only saves writing it from scratch.
#
#   ci/release-notes.sh [--dry-run] <out.md>
#     --dry-run  print the prompt instead of calling Claude
#
# Inputs, relative to the newest published (not pre-) release:
#   - every ASK tag message after that release's ASK_REF up to HEAD's (the
#     user-visible story of each ASK release)
#   - this repository's commits since it
#   - the kernel version before and after
#   - that release's notes as the style example, when they have one
#
# Calls Claude through the Claude Code CLI (`claude -p`) on the host's
# logged-in account, so it runs where Claude Code is set up (the self-hosted
# runner), with no API key. MONO_NOTES_MODEL overrides the model.
set -euo pipefail

TOP=$(cd "$(dirname "$0")/.." && pwd)
DRY=""
[ "${1:-}" = --dry-run ] && { DRY=1; shift; }
OUTF=${1:?usage: $0 [--dry-run] <out.md>}
MODEL=${MONO_NOTES_MODEL:-claude-opus-5-5}
REPO=${GITHUB_REPOSITORY:-we-are-mono/vyos}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

PREV=$(gh release list -R "$REPO" --exclude-pre-releases --exclude-drafts -L 1 --json tagName -q '.[0].tagName')
[ -n "$PREV" ] || { echo "E: $REPO has no published release" >&2; exit 1; }
git -C "$TOP" fetch -q origin "+refs/tags/$PREV:refs/tags/$PREV"

pin() { git -C "$TOP" show "$1:pins.sh" | sed -n "s/^$2=//p"; }
OLD_ASK=$(pin "$PREV" ASK_REF);        NEW_ASK=$(pin HEAD ASK_REF)
OLD_K=$(pin "$PREV" KERNEL_VERSION);   NEW_K=$(pin HEAD KERNEL_VERSION)
ASK_REPO=$(pin HEAD ASK_REPO)

# ASK tag messages for every release in (OLD_ASK, NEW_ASK], oldest first. Tags
# and commits only, no trees: about a megabyte.
git clone -q --bare --filter=tree:0 "$ASK_REPO" "$TMP/ask.git"
: > "$TMP/ask"
if [ "$OLD_ASK" != "$NEW_ASK" ]; then
    for t in $(git -C "$TMP/ask.git" tag -l 'mono-*' | sort -V); do
        [ "$(printf '%s\n%s\n' "$OLD_ASK" "$t" | sort -V | tail -1)" = "$t" ] || continue
        [ "$t" = "$OLD_ASK" ] && continue
        [ "$(printf '%s\n%s\n' "$t" "$NEW_ASK" | sort -V | tail -1)" = "$NEW_ASK" ] || continue
        { echo "### $t"; git -C "$TMP/ask.git" for-each-ref "refs/tags/$t" --format='%(contents)'; echo; } >> "$TMP/ask"
    done
fi

git -C "$TOP" log --first-parent --reverse --format='- %s (%ad)%n%w(0,2,2)%b' --date=short "$PREV..HEAD" \
    | grep -v -e '^  Co-Authored-By:' -e '^  Signed-off-by:' > "$TMP/commits" || true
[ -s "$TMP/commits" ] || { echo "E: no commits since $PREV" >&2; exit 1; }

# Style example: the previous release's drafted part, the text above its
# '---' rule. Releases before this workflow have none.
gh release view "$PREV" -R "$REPO" --json body -q .body > "$TMP/prev"
grep -q '^## ' "$TMP/prev" && grep -qx -- '---' "$TMP/prev" \
    && sed '/^---$/,$d' "$TMP/prev" > "$TMP/example" || : > "$TMP/example"

cat > "$TMP/system" <<'EOF'
You write the release notes for VyOS on the Mono Gateway, a router built on the
NXP LS1046A that runs VyOS with Mono's ASK hardware offload and kernel. The
notes are the GitHub release description, read by Gateway owners, not by kernel
developers.

Shape:
- A level-2 heading naming the one or two changes owners will care about most,
  ending with the ASK release in parentheses, e.g. "## PPPoE policing fixed
  (ASK mono-1.6.2)". Name the kernel in the heading too if it moved.
- One line saying what moved: "This release takes ASK from mono-A to mono-B."
  and, if the kernel changed, the kernel versions in the same sentence.
- A bullet list, most important first. Each bullet opens with a bold sentence
  that states the effect an owner notices, then one to three plain sentences on
  what was wrong before and what happens now. Say what owners must do, if
  anything.
- Wrap lines at about 78 columns.
If you are given example notes, match their shape and voice.

Leave out: internal issue numbers (like A460), commit hashes, test and
qualification details, CI or tooling changes, refactors with no visible
effect, changes that only concern OpenWrt or the 6.12 kernel line, and the
names of any specific installation or customer. Do not invent effects the
inputs do not state; if a change's effect on owners is unclear, describe it
plainly and briefly rather than guessing. Do not add version lists, install or
upgrade instructions: they are appended separately.

Reply with the Markdown notes only, starting with the heading.
EOF

{
    if [ -s "$TMP/example" ]; then
        echo "<example_notes>"; cat "$TMP/example"; echo "</example_notes>"; echo
    fi
    echo "<facts>"
    echo "Previous release: $PREV"
    echo "ASK: $OLD_ASK -> $NEW_ASK"
    echo "Kernel: Linux $OLD_K -> Linux $NEW_K"
    echo "</facts>"; echo
    echo "<ask_release_messages>"; cat "$TMP/ask"; echo "</ask_release_messages>"; echo
    echo "<vyos_build_commits>"; cat "$TMP/commits"; echo "</vyos_build_commits>"; echo
    echo "Write the release notes for the next release from these inputs."
} > "$TMP/user"

if [ -n "$DRY" ]; then
    printf '=== system ===\n'; cat "$TMP/system"
    printf '\n=== user ===\n'; cat "$TMP/user"
    exit 0
fi

# Headless Claude Code on the host's own login. Nothing of the host leaks in:
# our system prompt replaces the default, no tools, no MCP servers, no user or
# project settings (so no hooks), no saved session, and it runs from the empty
# temp dir (no CLAUDE.md, no memory).
( cd "$TMP" && claude -p --model "$MODEL" --effort high \
    --system-prompt "$(cat "$TMP/system")" \
    --tools "" --strict-mcp-config --setting-sources "" \
    --no-session-persistence --output-format json < "$TMP/user" ) > "$TMP/resp.json" || {
    echo "E: claude -p failed:" >&2; cat "$TMP/resp.json" >&2; exit 1; }
[ "$(jq -r '.is_error' "$TMP/resp.json")" = false ] || {
    echo "E: claude reported an error:" >&2; jq -r '.result // .' "$TMP/resp.json" >&2; exit 1; }
jq -r '.result' "$TMP/resp.json" | sed -e :a -e '/^\n*$/{$d;N;ba' -e '}' > "$OUTF"
grep -q '^## ' "$OUTF" || { echo "E: the reply has no heading:" >&2; cat "$OUTF" >&2; exit 1; }
echo "I: drafted $OUTF ($PREV -> HEAD, ASK $OLD_ASK -> $NEW_ASK)"
