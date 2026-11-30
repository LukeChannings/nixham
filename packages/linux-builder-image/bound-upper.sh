# bound-upper.sh <persist> <limit>: keep the overlay upper's store directory
# small enough that the volume can still take a new store path. Counts
# <persist>/upper/store and, at or above <limit> entries, moves upper and work
# into a generation of <persist>/discard, leaving the next overlay empty; the lower
# layer, /persist/ssh and the discarded trees are untouched. Logs the count it
# measured either way. Run as root, before the overlay is mounted.
set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo >&2 "usage: $0 <persist> <limit>"
  exit 2
fi
persist=$1 limit=$2
store=$persist/upper/store
discard=$persist/discard

log() { echo "linux-builder: $*" >&2; }

[ -d "$store" ] || exit 0

# -A to leave out . and .., -U to read the directory rather than sort it: no
# store path holds a newline, so lines are entries.
entries=$(ls -AU -- "$store" | wc -l)
log "the store upper holds $entries entries (limit $limit)"

[ "$limit" -gt 0 ] && [ "$entries" -ge "$limit" ] || exit 0

mkdir -p "$discard"
if [ -n "$(ls -AU -- "$discard")" ]; then
  log "WARN $discard is not yet reclaimed; this volume now carries more than one discarded store upper"
fi

# mktemp, not the stamp alone: two resets can fall in the same second, and a
# collision would move the upper inside its predecessor instead of beside it.
generation=$(mktemp -d -- "$discard/$(date -u +%Y%m%dT%H%M%SZ).XXXXXX")
mv -- "$persist/upper" "$generation/upper"
[ ! -e "$persist/work" ] || mv -- "$persist/work" "$generation/work"
log "reset the store upper at $entries entries; discarded it as $generation"
