#!/usr/bin/env bash
# Fix the tags of the music collection: MusicBrainz where it recognises an
# album, the folder names where it does not. See retag.py for the rules.
#
#   tools/retag/retag.sh scan [FOLDER]     ask MusicBrainz; only reads the music
#   tools/retag/retag.sh report [FOLDER]   what each album would become
#   tools/retag/retag.sh write [FOLDER]    write the tags (--dry-run to count)
#   tools/retag/retag.sh undo FILE         put back what a `write` replaced
#
# Runs as any user, without sudo. The first run installs beets, whose matcher
# it uses, into $RETAG_STATE (default ~/music-retag), next to the scan
# results, the report and the undo files. The music is MUSIC_FOLDER (default
# /mnt/Heritage/Musica).

set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export RETAG_STATE="${RETAG_STATE:-$HOME/music-retag}"
# retag.py calls beets' internals, so the version is fixed.
beets_version=2.14.1
venv="$RETAG_STATE/venv"

if ! "$venv/bin/python" -c \
  "import beets, sys; sys.exit(beets.__version__ != '$beets_version')" 2>/dev/null; then
  echo "installing beets $beets_version into $venv" >&2
  mkdir -p "$RETAG_STATE"
  python3 -m venv "$venv"
  "$venv/bin/pip" install --quiet "beets==$beets_version"
fi

exec "$venv/bin/python" "$here/retag.py" "$@"
