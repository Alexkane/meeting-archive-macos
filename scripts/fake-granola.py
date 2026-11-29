"""A stand-in Granola API on 127.0.0.1, for trying the app without a real key.

    python3 scripts/fake-granola.py [PORT]        (default 8765)

Use it with a test home, so nothing real is touched:

    MEETING_ARCHIVE_HOME=/tmp/ma-home MEETING_ARCHIVE_GRANOLA_URL=http://127.0.0.1:8765 \
        "build/Meeting Archive.app/Contents/MacOS/MeetingArchive"

Any key starting "grn_test" is accepted (a long one, like a real key, exercises
the app's check-on-paste); "grn_noplan" gets 403 and anything else 401.
Create a file named "down" next to this script's working directory to make
every request fail with 503 (the "provider is down" drill).
"""
import datetime
import json
import os
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

NOTE = json.loads((Path(__file__).parent.parent / "Tests/Fixtures/granola_note.json").read_text())


def note(n: int) -> dict:
    """The fixture note, varied enough to look like a few different meetings."""
    titles = ["Design review", "Weekly sync", "Customer call: Acme", "Hiring debrief", "Roadmap planning"]
    copy = json.loads(json.dumps(NOTE))
    copy["id"] = f"not_{n:014d}"
    copy["title"] = titles[n % len(titles)]
    # Dated back from today, a few days apart and unevenly, so the archive has
    # a recent history: "synced just now" reads true and the app's
    # meetings-per-week sparkline has a shape to draw.
    day = (datetime.date.today() - datetime.timedelta(days=DAYS_AGO[n])).isoformat()
    for key in ("scheduled_start_time", "scheduled_end_time"):
        copy["calendar_event"][key] = copy["calendar_event"][key].replace("2026-04-01", day)
    copy["web_url"] = f"https://notes.granola.ai/d/{n}"
    return copy


# Days before today, newest first. Fixed, not random: the tour's pictures and
# counts should be the same on every run.
DAYS_AGO = [1, 2, 4, 8, 9, 11, 15, 16, 17, 23, 30, 31, 37, 44, 45, 46, 52, 59, 66, 73, 74, 87, 101, 108, 122, 136, 150, 164]
NOTES = {n["id"]: n for n in (note(i) for i in range(len(DAYS_AGO)))}


class Handler(BaseHTTPRequestHandler):
    def reply(self, status: int, body: dict) -> None:
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self) -> None:  # noqa: N802 (http.server's name)
        if os.path.exists("down"):
            return self.reply(503, {"error": "down for the drill"})
        key = self.headers.get("Authorization", "").removeprefix("Bearer ")
        if key == "grn_noplan":
            return self.reply(403, {"error": "plan"})
        if not key.startswith("grn_test"):
            return self.reply(401, {"error": "bad key"})
        url = urlparse(self.path)
        if url.path == "/v1/notes":
            size = int(parse_qs(url.query).get("page_size", ["30"])[0])
            return self.reply(200, {"notes": [{"id": i, "deleted_at": None} for i in list(NOTES)[:size]],
                                    "hasMore": False, "cursor": None})
        note_id = url.path.removeprefix("/v1/notes/")
        if note_id in NOTES:
            return self.reply(200, NOTES[note_id])
        self.reply(404, {"error": "not found"})

    def log_message(self, *args) -> None:
        pass


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8765
    HTTPServer(("127.0.0.1", port), Handler).serve_forever()
