"""Jobs: what the owner started from a suggestion on Home, kept on this device.

One SQLite file in the state folder, apart from the search index: rebuilding the index never
touches it, so the history of what ran stays. Four kinds of record:
- suggestions: what the owner decided about a suggestion (hidden at a version, snoozed until a day).
- runs: one start of a suggestion, with the passages the assistant was allowed to see.
- events: what was observed while a run went on, nothing guessed.
- outputs: the draft a run produced and the sources it cited.
- options: how the owner asked for a suggestion's draft (its form, its length, a note, sources left out).
- feedback: why the owner turned a suggestion down, as a reason and a kind, never its text.
- discoveries: what the owner's assistant proposed for a project's passages, kept under their version.

A run is queued, running, ready, failed, stopped (by the owner) or interrupted (its process was
gone before it reported an end). Only one run is active at a time; a second start returns the
active run instead of starting another. An interrupted run is never started again by itself.
"""
import json
import os
import signal
import sqlite3
import subprocess
import sys
import time
import uuid
from contextlib import closing
from pathlib import Path

from .errors import CarryError

DB = 'jobs.db'
ACTIVE = ('queued', 'running')
ENDED = ('ready', 'failed', 'stopped', 'interrupted')
STARTUP_GRACE = 20   # seconds a queued run may wait for its process to report
SCHEMA = """
CREATE TABLE IF NOT EXISTS suggestions (
    id TEXT PRIMARY KEY, hidden_version TEXT, snoozed_until TEXT, updated_at REAL NOT NULL);
CREATE TABLE IF NOT EXISTS runs (
    id TEXT PRIMARY KEY, suggestion_id TEXT NOT NULL, version TEXT NOT NULL, status TEXT NOT NULL,
    client TEXT NOT NULL, request TEXT NOT NULL, created_at REAL NOT NULL, started_at REAL, ended_at REAL,
    pid INTEGER, error TEXT, closed_at REAL);
CREATE INDEX IF NOT EXISTS runs_by_suggestion ON runs (suggestion_id, created_at);
CREATE TABLE IF NOT EXISTS events (
    id INTEGER PRIMARY KEY AUTOINCREMENT, run_id TEXT NOT NULL, at REAL NOT NULL, kind TEXT NOT NULL, detail TEXT);
CREATE TABLE IF NOT EXISTS outputs (
    run_id TEXT PRIMARY KEY, draft TEXT NOT NULL, refs TEXT NOT NULL, created_at REAL NOT NULL);
CREATE TABLE IF NOT EXISTS options (
    suggestion_id TEXT PRIMARY KEY, options TEXT NOT NULL, updated_at REAL NOT NULL);
CREATE TABLE IF NOT EXISTS feedback (
    id INTEGER PRIMARY KEY AUTOINCREMENT, suggestion_id TEXT NOT NULL, kind TEXT NOT NULL, reason TEXT NOT NULL, at REAL NOT NULL);
CREATE TABLE IF NOT EXISTS discoveries (
    project TEXT NOT NULL, evidence TEXT NOT NULL, model TEXT NOT NULL, schema INTEGER NOT NULL, day TEXT NOT NULL,
    proposals TEXT, error TEXT, at REAL NOT NULL, PRIMARY KEY (project, evidence, model, schema));
"""


def _connect(state_dir):
    path = Path(state_dir) / DB
    path.parent.mkdir(parents=True, exist_ok=True)
    db = sqlite3.connect(path, timeout=10, isolation_level=None)
    db.row_factory = sqlite3.Row
    db.executescript(SCHEMA)
    return db


def _run(row):
    return dict(id=row['id'], suggestion=row['suggestion_id'], version=row['version'], status=row['status'],
                client=row['client'], created_at=row['created_at'], started_at=row['started_at'],
                ended_at=row['ended_at'], error=row['error'], closed=row['closed_at'] is not None)


def start(state_dir, suggestion, client, request):
    """(run, created): the run for this suggestion, recorded before anything is started. While a
    run is active no other is created: the same suggestion gets its active run back, another one
    is refused."""
    with closing(_connect(state_dir)) as db:
        db.execute('BEGIN IMMEDIATE')
        try:
            active = db.execute(f"SELECT * FROM runs WHERE status IN {ACTIVE}").fetchone()
            if active is not None:
                db.execute('COMMIT')
                if active['suggestion_id'] != suggestion['id']:
                    raise CarryError('job_another_running')
                return _run(active), False
            run_id = uuid.uuid4().hex[:16]
            now = time.time()
            db.execute('INSERT INTO runs (id, suggestion_id, version, status, client, request, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)',
                       (run_id, suggestion['id'], suggestion['version'], 'queued', client, json.dumps(request, ensure_ascii=False), now))
            db.execute('INSERT INTO events (run_id, at, kind) VALUES (?, ?, ?)', (run_id, now, 'queued'))
            db.execute('COMMIT')
        except sqlite3.Error:
            db.execute('ROLLBACK')
            raise
        return _run(db.execute('SELECT * FROM runs WHERE id = ?', (run_id,)).fetchone()), True


def set_pid(state_dir, run_id, pid):
    with closing(_connect(state_dir)) as db:
        db.execute('UPDATE runs SET pid = ? WHERE id = ? AND pid IS NULL', (pid, run_id))


def request_of(state_dir, run_id):
    """What a queued run may send to the assistant; None once it is no longer queued."""
    with closing(_connect(state_dir)) as db:
        row = db.execute("SELECT request, client FROM runs WHERE id = ? AND status = 'queued'", (run_id,)).fetchone()
    return (json.loads(row['request']), row['client']) if row else None


def event(state_dir, run_id, kind, detail=None):
    with closing(_connect(state_dir)) as db:
        db.execute('INSERT INTO events (run_id, at, kind, detail) VALUES (?, ?, ?, ?)', (run_id, time.time(), kind, detail))


def move(state_dir, run_id, status, expect, error=None, pid=None):
    """Change a run's state only from the states in `expect`: a stopped run stays stopped
    whatever its process reports afterwards. True when it changed."""
    now = time.time()
    with closing(_connect(state_dir)) as db:
        db.execute('BEGIN IMMEDIATE')
        marks = ','.join('?' * len(expect))
        changed = db.execute(
            f'UPDATE runs SET status = ?, error = ?, pid = COALESCE(?, pid), '
            f'started_at = CASE WHEN ? = \'running\' THEN ? ELSE started_at END, '
            f'ended_at = CASE WHEN ? IN {ENDED} THEN ? ELSE ended_at END WHERE id = ? AND status IN ({marks})',
            (status, error, pid, status, now, status, now, run_id, *expect)).rowcount == 1
        if changed:
            db.execute('INSERT INTO events (run_id, at, kind, detail) VALUES (?, ?, ?, ?)', (run_id, now, status, error))
        db.execute('COMMIT')
    return changed


def finish(state_dir, run_id, draft, refs):
    """Keep the draft and mark the run ready, together, and only while it still runs."""
    now = time.time()
    with closing(_connect(state_dir)) as db:
        db.execute('BEGIN IMMEDIATE')
        changed = db.execute("UPDATE runs SET status = 'ready', ended_at = ? WHERE id = ? AND status = 'running'", (now, run_id)).rowcount == 1
        if changed:
            db.execute('INSERT OR REPLACE INTO outputs (run_id, draft, refs, created_at) VALUES (?, ?, ?, ?)',
                       (run_id, draft, json.dumps(refs), now))
            db.execute('INSERT INTO events (run_id, at, kind) VALUES (?, ?, ?)', (run_id, now, 'ready'))
        db.execute('COMMIT')
    return changed


def _command_line(pid):
    from .desktop import _command_line as read
    try:
        return read(int(pid))
    except (OSError, ValueError, TypeError, subprocess.SubprocessError):
        return ''


def _alive(row, procs):
    """Whether the run's own process still lives. The handle of the process this app started is
    asked first (a finished child would otherwise count as alive until it is reaped); a pid from
    an earlier launch counts only while it is still this run's runner."""
    proc = (procs or {}).get(row['id'])
    if proc is not None:
        return proc.poll() is None
    if row['pid'] is None:
        return time.time() - row['created_at'] < STARTUP_GRACE
    command = _command_line(row['pid'])
    return 'carry.agent_runner' in command and row['id'] in command


def reconcile(state_dir, procs=None):
    """An active run whose process is gone was cut off: say so, never start it again."""
    with closing(_connect(state_dir)) as db:
        rows = db.execute(f'SELECT * FROM runs WHERE status IN {ACTIVE}').fetchall()
    for row in rows:
        if not _alive(row, procs):
            # Its process has ended, so whatever it had to report is already written.
            move(state_dir, row['id'], 'interrupted', ACTIVE, error='process_gone')
    for run_id in [r for r, proc in (procs or {}).items() if proc.poll() is not None]:
        del procs[run_id]  # ended and collected: nothing more to ask it


def status(state_dir, run_id, procs=None):
    reconcile(state_dir, procs)
    with closing(_connect(state_dir)) as db:
        row = db.execute('SELECT * FROM runs WHERE id = ?', (run_id,)).fetchone()
        if row is None:
            raise CarryError('job_not_found')
        events = db.execute('SELECT at, kind, detail FROM events WHERE run_id = ? ORDER BY id', (run_id,)).fetchall()
    return dict(_run(row), events=[dict(at=e['at'], kind=e['kind'], detail=e['detail']) for e in events])


def result(state_dir, run_id):
    """The draft of a ready run with the sources it cited, as the run was allowed to see them."""
    with closing(_connect(state_dir)) as db:
        row = db.execute('SELECT * FROM runs WHERE id = ?', (run_id,)).fetchone()
        if row is None:
            raise CarryError('job_not_found')
        out = db.execute('SELECT * FROM outputs WHERE run_id = ?', (run_id,)).fetchone()
    if row['status'] != 'ready' or out is None:
        raise CarryError('job_no_result')
    request = json.loads(row['request'])
    cited = set(json.loads(out['refs']))
    return dict(_run(row), draft=out['draft'], title=request.get('title', ''), kind=request.get('kind') or 'status_summary',
                sources=[s for s in request.get('sources', []) if s.get('ref') in cited])


def _kill(pid, proc=None):
    """End the runner and what it started. It leads its own process group (`detached`), so the
    assistant it started goes with it."""
    if sys.platform == 'win32':
        subprocess.run(['taskkill', '/PID', str(pid), '/T', '/F'], capture_output=True, creationflags=subprocess.CREATE_NO_WINDOW)
        return
    for sig, wait in ((signal.SIGTERM, 2.0), (signal.SIGKILL, 1.0)):
        try:
            os.killpg(pid, sig)
        except (ProcessLookupError, PermissionError):
            return
        deadline = time.monotonic() + wait
        while time.monotonic() < deadline:
            if proc is not None:
                if proc.poll() is not None:
                    break
            else:
                try:
                    os.killpg(pid, 0)
                except (ProcessLookupError, PermissionError):
                    return
            time.sleep(0.05)


def cancel(state_dir, run_id, procs=None):
    """Stop a run: it is marked stopped first, so nothing its process says afterwards counts,
    then the process and the assistant under it are ended."""
    with closing(_connect(state_dir)) as db:
        row = db.execute('SELECT * FROM runs WHERE id = ?', (run_id,)).fetchone()
    if row is None:
        raise CarryError('job_not_found')
    if row['status'] in ACTIVE and move(state_dir, run_id, 'stopped', ACTIVE):
        proc = (procs or {}).get(run_id)
        pid = proc.pid if proc is not None else row['pid']
        if pid is not None and (proc is not None or _alive(row, None)):
            _kill(pid, proc)
    return status(state_dir, run_id, procs)


def latest(state_dir, procs=None):
    """{suggestion id: its latest run that the owner has not closed}."""
    reconcile(state_dir, procs)
    with closing(_connect(state_dir)) as db:
        rows = db.execute('SELECT * FROM runs WHERE closed_at IS NULL ORDER BY created_at').fetchall()
    return {row['suggestion_id']: _run(row) for row in rows}


def kept_request(state_dir, run_id):
    with closing(_connect(state_dir)) as db:
        row = db.execute('SELECT request FROM runs WHERE id = ?', (run_id,)).fetchone()
    return json.loads(row['request']) if row else {}


def decisions(state_dir):
    """{suggestion id: (hidden at this version, snoozed until this day)}."""
    with closing(_connect(state_dir)) as db:
        rows = db.execute('SELECT * FROM suggestions').fetchall()
    return {row['id']: (row['hidden_version'], row['snoozed_until']) for row in rows}


def _decide(state_dir, suggestion_id, **fields):
    with closing(_connect(state_dir)) as db:
        db.execute('BEGIN IMMEDIATE')
        db.execute('INSERT OR IGNORE INTO suggestions (id, updated_at) VALUES (?, ?)', (suggestion_id, time.time()))
        for name, value in fields.items():
            db.execute(f'UPDATE suggestions SET {name} = ?, updated_at = ? WHERE id = ?', (value, time.time(), suggestion_id))
        # The owner is done with what this suggestion produced so far.
        db.execute(f'UPDATE runs SET closed_at = ? WHERE suggestion_id = ? AND closed_at IS NULL AND status NOT IN {ACTIVE}',
                   (time.time(), suggestion_id))
        db.execute('COMMIT')


EVERY_VERSION = '*'   # hidden whatever its sources say later: the work is not the owner's
REASONS = ('plain', 'done', 'not_mine', 'less')


def options(state_dir):
    """{suggestion id: how the owner asked for its draft}."""
    with closing(_connect(state_dir)) as db:
        rows = db.execute('SELECT * FROM options').fetchall()
    return {row['suggestion_id']: json.loads(row['options']) for row in rows}


def set_options(state_dir, suggestion_id, chosen):
    with closing(_connect(state_dir)) as db:
        db.execute('INSERT OR REPLACE INTO options (suggestion_id, options, updated_at) VALUES (?, ?, ?)',
                   (suggestion_id, json.dumps(chosen, ensure_ascii=False), time.time()))


def feedback(state_dir, suggestion_id, kind, reason, version):
    """Turn a suggestion down with a reason. Only the reason and the kind are kept, no text. It
    hides this suggestion alone: "not mine" for good, the others until its sources change."""
    if reason not in REASONS or not isinstance(kind, str):
        raise CarryError('invalid_suggestion')
    hide(state_dir, suggestion_id, EVERY_VERSION if reason == 'not_mine' else version)
    with closing(_connect(state_dir)) as db:
        db.execute('INSERT INTO feedback (suggestion_id, kind, reason, at) VALUES (?, ?, ?, ?)', (suggestion_id, kind, reason, time.time()))


def less(state_dir):
    """{kind: how many times the owner asked for less of it}."""
    with closing(_connect(state_dir)) as db:
        rows = db.execute("SELECT kind, COUNT(*) AS n FROM feedback WHERE reason = 'less' GROUP BY kind").fetchall()
    return {row['kind']: row['n'] for row in rows}


def reset_preferences(state_dir):
    """Forget what the owner turned down, snoozed or asked less of; runs and drafts stay."""
    with closing(_connect(state_dir)) as db:
        db.execute('BEGIN IMMEDIATE')
        db.execute('DELETE FROM feedback')
        db.execute('UPDATE suggestions SET hidden_version = NULL, snoozed_until = NULL, updated_at = ?', (time.time(),))
        db.execute('COMMIT')


def discoveries(state_dir, model, schema):
    """{(project, version of its passages): what the assistant proposed, or why it failed}."""
    with closing(_connect(state_dir)) as db:
        rows = db.execute('SELECT * FROM discoveries WHERE model = ? AND schema = ?', (model, schema)).fetchall()
    return {(row['project'], row['evidence']): dict(day=row['day'], error=row['error'],
                                                    proposals=json.loads(row['proposals']) if row['proposals'] else [])
            for row in rows}


def keep_discovery(state_dir, project, evidence, model, schema, day, proposals, error):
    with closing(_connect(state_dir)) as db:
        db.execute('INSERT OR REPLACE INTO discoveries (project, evidence, model, schema, day, proposals, error, at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
                   (project, evidence, model, schema, day, json.dumps(proposals, ensure_ascii=False) if proposals is not None else None, error, time.time()))


def hide(state_dir, suggestion_id, version):
    """Not suggested again until its sources say something new (another version)."""
    if not isinstance(suggestion_id, str) or not isinstance(version, str) or not suggestion_id or not version:
        raise CarryError('invalid_suggestion')
    _decide(state_dir, suggestion_id, hidden_version=version)


def snooze(state_dir, suggestion_id, until):
    """Not suggested again before the day `until` (ISO)."""
    if not isinstance(suggestion_id, str) or not suggestion_id:
        raise CarryError('invalid_suggestion')
    _decide(state_dir, suggestion_id, snoozed_until=until)
