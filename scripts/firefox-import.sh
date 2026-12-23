#!/bin/sh
# Prints Firefox bookmarks (arg B) or recent history (arg H) as TSV: kind<TAB>title<TAB>url.
# Uses the profile that is signed in to a Firefox Account (signedInUser.json), so
# synced bookmarks and history are included. Works on a copy, so Firefox can keep running.
set -eu

kind=${1:-H}
prof=""
for d in "$HOME"/.config/mozilla/firefox/*/ "$HOME"/.mozilla/firefox/*/; do
	if [ -f "$d/places.sqlite" ] && [ -f "$d/signedInUser.json" ]; then
		prof=$d
		break
	fi
done
[ -n "$prof" ] || { echo "no signed-in Firefox profile found" >&2; exit 1; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$prof/places.sqlite" "$tmp/places.sqlite"
[ -f "$prof/places.sqlite-wal" ] && cp "$prof/places.sqlite-wal" "$tmp/places.sqlite-wal" || true

case "$kind" in
B) sql="select 'B', replace(replace(coalesce(b.title,''),char(9),' '),char(10),' '), p.url
       from moz_bookmarks b join moz_places p on p.id = b.fk
       where b.type = 1 and p.url like 'http%' order by b.dateAdded desc limit 200;" ;;
H) sql="select 'H', replace(replace(coalesce(title,''),char(9),' '),char(10),' '), url
       from moz_places where url like 'http%' and last_visit_date is not null
       order by last_visit_date desc limit 200;" ;;
*) echo "usage: $0 B|H" >&2; exit 2 ;;
esac

sqlite3 -separator "$(printf '\t')" "$tmp/places.sqlite" "$sql"
