"""Build a large synthetic archive: a heavy user's few years of meetings.

    PYTHONPATH=../meeting-archive/src python3 scripts/make-big-archive.py OUT.db 3000

Used by `make measure`. Written with the reference implementation's own store,
so the file is exactly what the CLI would have produced. 3,000 meetings of 15
to 45 minutes each come to about 280 MB.
"""
import datetime, random, sys
from meeting_archive.store import Store, Meeting

path, count = sys.argv[1], int(sys.argv[2])
random.seed(7)
WORDS = ("budget roadmap launch customer pricing hiring design review quarter revenue churn pipeline contract "
         "deadline migration database latency incident feedback onboarding renewal forecast partner legal "
         "the a of and to in we that is it for on with as this be are was will can should need want think").split()
def transcript(lines):
    out, t = [], 0
    for _ in range(lines):
        text = " ".join(random.choice(WORDS) for _ in range(random.randint(8, 30)))
        out.append(f"[{t//3600:02d}:{t%3600//60:02d}:{t%60:02d} - {(t+7)//3600:02d}:{(t+7)%3600//60:02d}:{(t+7)%60:02d}] {random.choice(['Pat','Sam','Ana','Lee'])}: {text}")
        t += 9
    return "\n".join(out)
now = datetime.datetime.now(datetime.timezone.utc)
def meetings():
    for n in range(count):
        start = now - datetime.timedelta(hours=11 * n + 3)
        text = transcript(random.randint(150, 420))     # ~15 to 45 minutes of talk
        yield Meeting(source="granola", source_id=f"big_{n:06d}", title=f"{random.choice(WORDS).title()} sync {n}",
                      start_utc=start.isoformat(), end_utc=(start + datetime.timedelta(minutes=40)).isoformat(),
                      short_summary="Discussed " + " ".join(random.choice(WORDS) for _ in range(10)),
                      summary="## Decisions\n- " + " ".join(random.choice(WORDS) for _ in range(40)),
                      transcript=text, raw={"id": f"big_{n:06d}", "transcript": text},
                      attendees=[("pat@example.com", "Pat Example"), ("sam@example.org", None)])
store = Store(path)
print(store.sync("granola", meetings()))
store.close()
