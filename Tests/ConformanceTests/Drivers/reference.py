"""Drive the Python reference implementation for the conformance suite.

Run with PYTHONPATH=<reference repo>/src. The Swift tests do the same work
through ArchiveCore and compare the results (MACOS_APP.md §8, layers 1-3).

    reference.py golden REF_REPO OUT_DB NOTE_JSON   build the golden archive
    reference.py check-backup SNAPSHOT              verify a snapshot Swift wrote
    reference.py markdown DB OUT_DIR TZ             export every meeting as Markdown
    reference.py age-runs DB DAYS STATUS            make the archive look behind
"""
import gzip
import json
import sqlite3
import sys
from pathlib import Path

# The same text ConformanceSupport.longTranscript builds. Non-ASCII on purpose:
# one emoji is 1 code point, 2 UTF-16 units and 4 UTF-8 bytes, so transcript
# paging that counts anything but code points disagrees with Python's.
LONG_TRANSCRIPT = "wörd 🙂 " * 12_000


def golden(ref_repo: str, out_db: str, note_json: str) -> None:
    from meeting_archive.adapters.granola_api import GranolaApiAdapter, GranolaClient
    from meeting_archive.adapters.jamie_csv import JamieCsvAdapter, JamieExport
    from meeting_archive.store import Meeting, Store

    sys.path.insert(0, str(Path(ref_repo) / "tests"))
    from test_granola import NOTE  # the reference's own Granola fixture

    Path(note_json).write_text(json.dumps(NOTE, ensure_ascii=False), encoding="utf-8")
    store = Store(out_db)
    store.sync_from(JamieCsvAdapter(JamieExport(Path(ref_repo) / "tests/fixtures/jamie_export.csv"),
                                    incomplete_ids=["lock00000001"]))
    store.sync("granola", [GranolaApiAdapter(GranolaClient("unused")).to_meeting(NOTE)])
    store.sync("granola", [Meeting(source="granola", source_id="not_LONG", title="Long one",
                                   start_utc="2026-04-01T10:00:00Z", raw={},
                                   transcript=LONG_TRANSCRIPT,
                                   attendees=[("pat@example.com", "Pat Example")])])
    store.close()


def check_backup(snapshot: str) -> None:
    restored = Path(snapshot).with_suffix(".restored")
    restored.write_bytes(gzip.decompress(Path(snapshot).read_bytes()))
    db = sqlite3.connect(restored)
    assert db.execute("PRAGMA integrity_check").fetchone()[0] == "ok"
    count = db.execute("SELECT count(*) FROM meetings").fetchone()[0]
    hits = db.execute("SELECT count(*) FROM meetings_fts WHERE meetings_fts MATCH 'budget'").fetchone()[0]
    print(f"ok {count} {hits}")


def markdown(db: str, out_dir: str, tz: str) -> None:
    from zoneinfo import ZoneInfo

    from meeting_archive import markdown as md
    from meeting_archive.store import Store
    md.export(Store(db), out_dir, tz=ZoneInfo(tz))


def age_runs(db: str, days: str, last_status: str) -> None:
    """Move every Granola run `days` back, and give the newest one `last_status`."""
    from datetime import datetime, timedelta, timezone

    con = sqlite3.connect(db)
    when = (datetime.now(timezone.utc) - timedelta(days=int(days))).isoformat(timespec="seconds")
    con.execute("UPDATE sync_runs SET started_at = ?, finished_at = ? WHERE source = 'granola'", (when, when))
    con.execute("UPDATE sync_runs SET status = ? WHERE id = (SELECT max(id) FROM sync_runs WHERE source = 'granola')",
                (last_status,))
    con.commit()
    con.close()


if __name__ == "__main__":
    {"golden": golden, "check-backup": check_backup, "markdown": markdown,
     "age-runs": age_runs}[sys.argv[1]](*sys.argv[2:])
