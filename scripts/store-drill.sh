#!/bin/bash
# Run the sandboxed App Store build (DRY_RUN=1 scripts/store.sh) end to end on
# this Mac: the app syncs from the stand-in Granola, the helper reads the
# archive from its own sandbox, asks the app to sync, and with the app quit
# answers without reaching Granola. `make store-drill` runs both.
#
# The drill home is inside the App Group folder, the one place both sandboxed
# programs can reach, and it is removed at the end along with the settings
# the drill wrote. No real archive, Keychain item or Claude setting is touched.
# It uses the App Group's real settings domain (a sandbox allows no other), so
# don't run it on a Mac where the App Store build is installed and set up.
set -u
cd "$(dirname "$0")/.." || exit 1
GROUP=5H57QN2QSF.com.kanetechgroup.MeetingArchive
G="$HOME/Library/Group Containers/$GROUP"
H="$G/drill"
PREFS="$G/Library/Preferences/$GROUP"
APP="build/Meeting Archive.app"
HELPER="$APP/Contents/Helpers/meeting-archive-mcp"
DB="$H/MeetingArchive/meetings.db"
runs() { sqlite3 -readonly "$DB" "select count(*) from sync_runs where source='granola'" 2>/dev/null; }
ask='{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_meetings","arguments":{"limit":1}}}'

mkdir -p "$H"
printf 'grn_test_store_drill_key_000000000000' > "$H/granola-api-key.txt"
defaults write "$PREFS" onboardingComplete -bool true
python3 scripts/fake-granola.py 18765 >/dev/null 2>&1 & F=$!
sleep 1
open -n "$APP" --env MEETING_ARCHIVE_HOME="$H" --env MEETING_ARCHIVE_GRANOLA_URL=http://127.0.0.1:18765
sleep 20
A=$(pgrep -f "Meeting Archive.app/Contents/MacOS/MeetingArchive" | head -1)
echo "app pid: ${A:-none}; sandboxed: $(ps -E -p "${A:-1}" -o command= 2>/dev/null | grep -o 'APP_SANDBOX_CONTAINER_ID=[^ ]*' | head -1)"
echo "archive: $(sqlite3 -readonly "$DB" 'select count(*) from meetings' 2>&1) meetings, $(runs) granola run(s)"
ls -la "$DB" 2>&1 | awk '{print $1, $NF}'

echo "-- helper, 20 s after the app's sync: archive readable, nothing requested"
printf '%s\n' "$ask" | env MEETING_ARCHIVE_HOME="$H" "$HELPER" --refresh granola 2>"$H/h1.err" | cut -c1-110
echo "runs: $(runs); helper stderr: $(cat "$H/h1.err")"
sleep 45
echo "-- helper, 65 s on, 5-second interval: the app should sync"
printf '%s\n' "$ask" | env MEETING_ARCHIVE_HOME="$H" "$HELPER" --refresh granola --refresh-interval 5 2>"$H/h2.err" | cut -c1-110
sleep 8
echo "runs: $(runs); helper stderr: $(cat "$H/h2.err")"
ls -d "$HOME/Library/Containers/com.kanetechgroup.MeetingArchive.mcp" >/dev/null 2>&1 && echo "helper ran in its own sandbox container: yes"

kill "$A" 2>/dev/null; sleep 4
echo "-- app closed: helper answers from the archive, never reaches Granola"
printf '%s\n' "$ask" | env MEETING_ARCHIVE_HOME="$H" "$HELPER" --refresh granola --refresh-interval 5 2>"$H/h3.err" | cut -c1-110
echo "runs: $(runs); helper stderr: $(cat "$H/h3.err")"
sqlite3 -readonly "$DB" "select id, status, seen, inserted from sync_runs"
echo "integrity: $(sqlite3 -readonly "$DB" 'pragma integrity_check')"
echo "-- sandbox refusals logged in the last 3 minutes:"
log show --last 3m --style compact --predicate 'sender == "Sandbox" AND (eventMessage CONTAINS "MeetingArchive" OR eventMessage CONTAINS "meeting-archive-mcp")' 2>/dev/null | grep -v "^Timestamp" | cut -c1-220 | head -12

kill $F 2>/dev/null
rm -rf "$H"
defaults delete "$PREFS" 2>/dev/null
pgrep -fl "MacOS/MeetingArchive|meeting-archive-mcp" | grep -v pgrep
