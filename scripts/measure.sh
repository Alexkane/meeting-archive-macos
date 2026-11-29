#!/bin/bash
# What it costs to leave Meeting Archive running: the app at rest, the helper
# at rest and under load, and a nightly backup, all on a 3,000-meeting archive
# in a throwaway home. Prints the numbers; `make measure` runs it.
#
# Every program started here is given MEETING_ARCHIVE_HOME explicitly on its
# own command line. A helper started without it runs against the real home,
# real archive and real Keychain, which is exactly how this script's first
# draft once did.
set -u
cd "$(dirname "$0")/.." || exit 1
REFERENCE="${MEETING_ARCHIVE_REFERENCE:-../meeting-archive}"
H="$PWD/build/measure-home"
APP="build/Meeting Archive.app/Contents"
DOMAIN=com.kanetechgroup.MeetingArchive.testhome
in_home() { env MEETING_ARCHIVE_HOME="$H" MEETING_ARCHIVE_GRANOLA_URL=http://127.0.0.1:18765 "$@"; }
footprint() { vmmap --summary "$1" 2>/dev/null | awk -F': *' '/Physical footprint:/{print $2; exit}'; }

if [ ! -f "$H/MeetingArchive/meetings.db" ]; then
    echo "building a 3,000-meeting archive…"
    rm -rf "$H"; mkdir -p "$H/MeetingArchive"
    PYTHONPATH="$REFERENCE/src" python3 scripts/make-big-archive.py "$H/MeetingArchive/meetings.db" 3000 >/dev/null || exit 1
fi
echo "archive: $(du -h "$H/MeetingArchive/meetings.db" | cut -f1), $(sqlite3 -readonly "$H/MeetingArchive/meetings.db" 'select count(*) from meetings') meetings"
defaults delete $DOMAIN 2>/dev/null
defaults write $DOMAIN onboardingComplete -bool true
defaults write $DOMAIN syncOnRead -bool false      # measure reading, not the stand-in provider

echo; echo "== the app, menu bar only, no window open =="
# Started directly, not through in_home: a shell function sent to the background
# runs in a subshell, and $! would then be that subshell (which measured as a
# very impressive 944 KB and no processor time at all).
env MEETING_ARCHIVE_HOME="$H" MEETING_ARCHIVE_GRANOLA_URL=http://127.0.0.1:18765 "$APP/MacOS/MeetingArchive" >/dev/null 2>&1 & A=$!
sleep 30
C0=$(ps -o cputime= -p $A | tr -d ' ')
echo "memory after 30 s: $(footprint $A)"
sleep 120
echo "processor time used in the next 120 s: $C0 -> $(ps -o cputime= -p $A | tr -d ' ')"
echo "memory after 150 s: $(footprint $A)"
ps -o comm= -p $A | grep -q MeetingArchive || echo "WARNING: the measured process was not the app"
kill $A; wait $A 2>/dev/null

echo; echo "== the helper: 300 searches, 300 full reads, 100 lists =="
python3 - > "$H/requests.jsonl" <<'PY'
import json
words = "budget roadmap launch customer pricing hiring design review quarter revenue churn pipeline contract deadline migration".split()
print(json.dumps({"jsonrpc":"2.0","id":0,"method":"initialize","params":{"clientInfo":{"name":"measure"}}}))
n = 1
for i in range(300):
    print(json.dumps({"jsonrpc":"2.0","id":n,"method":"tools/call","params":{"name":"search_meetings","arguments":{"query":words[i % len(words)] + " " + words[(i*7+3) % len(words)],"limit":10}}})); n += 1
for i in range(300):
    print(json.dumps({"jsonrpc":"2.0","id":n,"method":"tools/call","params":{"name":"get_meeting","arguments":{"id":"granola:big_%06d" % (i*9)}}})); n += 1
for i in range(100):
    print(json.dumps({"jsonrpc":"2.0","id":n,"method":"tools/call","params":{"name":"list_meetings","arguments":{"limit":200}}})); n += 1
PY
( /usr/bin/time -l env MEETING_ARCHIVE_HOME="$H" "$APP/Helpers/meeting-archive-mcp" --refresh granola \
    < "$H/requests.jsonl" > "$H/replies.jsonl" ) 2> "$H/time.txt"
echo "replies: $(wc -l < "$H/replies.jsonl" | tr -d ' ') of 701"
awk '/real/{printf "time: %s s for 700 calls\n", $1} /peak memory footprint/{printf "peak memory: %.1f MB\n", $1/1e6}' "$H/time.txt"

echo; echo "== a nightly backup =="
MEETING_ARCHIVE_MEASURE_DB="$H/MeetingArchive/meetings.db" swift test --filter Measurements 2>&1 | grep -E "MEASURED|✘" | sed 's/^MEASURED //'

defaults delete $DOMAIN 2>/dev/null
