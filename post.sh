#!/bin/zsh
# Usage: ./post.sh <project-dir> ["Title"]  — render a recording project and post it. Last line printed is the link.
# On failure the last line on stderr starts with "error:" and says what went wrong in plain words; the app
# shows that line. The recording itself is never touched, so Retry (or running this again) is always safe.
set -e
cd "${0:A:h}"
export PATH="/usr/local/bin:/opt/homebrew/bin:$PATH"
PROJ="$1"
OUT="$PROJ/clip.mp4"
fail() { echo "error: $1" >&2; exit 1; }
[ -d "$PROJ" ] || fail "recording folder is missing: $PROJ"
# Rendering writes a full clip and posting copies it, so check for room first instead of dying halfway.
FREE_MB=$(df -m "$PROJ" | awk 'NR==2 {print $4}')
[ "$FREE_MB" -gt 800 ] || fail "only ${FREE_MB} MB free on disk; free up space and press Retry (the recording is saved)"
# A recording that was cut off (app quit, disk full) has tracks with no index; rebuild them first.
python3 recover.py "$PROJ" || fail "some tracks couldn't be rebuilt (see post.log); the raw files are still in $PROJ"
python3 render.py "$PROJ" "$OUT" || fail "rendering failed (see post.log); the recording is saved in $PROJ"
echo "STAGE upload"
./add-clip.sh "$OUT" "${2:-Untitled clip}" || fail "upload failed; press Retry (the rendered clip is saved)"
