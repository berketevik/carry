"""Tasks: a suggestion the owner started, kept as a task with its talk and its drafts.

Four things are kept apart, all in the state's `jobs.db` next to the runs:
- a task (thread) is the lasting purpose: its title, its project, which draft is current, whether
  it waits for the owner, whether it is archived. Archiving hides the task; it never closes the
  work it is about.
- the talk (messages) is what the owner and the assistant said in that task, in order. A message
  sent twice under the same client id is one message.
- a run is one call of the assistant: the first draft, or one follow-up. Its state lives in
  `runs` alone (`jobs.py`); `thread_runs` only says which task, which message and which draft a
  run belongs to.
- a draft (document version) is a checked result that never changes. A change is a new version;
  restoring an old one is a new version made from it, so nothing is ever lost.
A source snapshot holds the passages a task may use and what each ref stood for when it was
taken; a ref in an old answer keeps meaning what it meant then.

Carry keeps the conversation, the assistant keeps none: each follow-up gets this task's purpose,
the draft the owner chose, the last messages and the passages still open to it, through standard
input, and nothing of any other task. The assistant may answer, rewrite the draft or ask one
question; the app decides ids, versions and states. An answer that arrives after the owner
stopped the run changes nothing, and a rewrite of a draft that is no longer current is kept as
a version without replacing the current one.

Runs kept before tasks existed become tasks the first time this is opened: one for each
suggestion, with their drafts as versions; one the owner had removed from Home stays archived.
"""
import difflib
import json
from pathlib import Path
import re
import sqlite3
import time
import uuid
from contextlib import closing

from . import jobs
from .errors import CarryError

SCHEMA = """
CREATE TABLE IF NOT EXISTS threads (
    id TEXT PRIMARY KEY, scope TEXT NOT NULL, suggestion_id TEXT, kind TEXT NOT NULL, title TEXT NOT NULL,
    project TEXT NOT NULL, card TEXT NOT NULL, active_version INTEGER, awaiting INTEGER NOT NULL DEFAULT 0,
    read_seq INTEGER NOT NULL DEFAULT 0, created_at REAL NOT NULL, last_at REAL NOT NULL, archived_at REAL);
CREATE UNIQUE INDEX IF NOT EXISTS threads_by_suggestion ON threads (suggestion_id) WHERE suggestion_id IS NOT NULL;
CREATE TABLE IF NOT EXISTS messages (
    id INTEGER PRIMARY KEY AUTOINCREMENT, thread_id TEXT NOT NULL, seq INTEGER NOT NULL, sender TEXT NOT NULL,
    type TEXT NOT NULL, text TEXT NOT NULL, refs TEXT, options TEXT, run_id TEXT, snapshot_id INTEGER,
    version INTEGER, client_id TEXT, at REAL NOT NULL, UNIQUE (thread_id, seq));
CREATE UNIQUE INDEX IF NOT EXISTS messages_by_client ON messages (thread_id, client_id) WHERE client_id IS NOT NULL;
CREATE TABLE IF NOT EXISTS thread_runs (
    run_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, message_id INTEGER, base_version INTEGER, snapshot_id INTEGER,
    current_version INTEGER);
CREATE INDEX IF NOT EXISTS thread_runs_by_thread ON thread_runs (thread_id);
CREATE TABLE IF NOT EXISTS document_versions (
    thread_id TEXT NOT NULL, number INTEGER NOT NULL, parent INTEGER, origin TEXT NOT NULL, run_id TEXT,
    text TEXT NOT NULL, refs TEXT NOT NULL, snapshot_id INTEGER, by TEXT NOT NULL, at REAL NOT NULL,
    PRIMARY KEY (thread_id, number));
CREATE TABLE IF NOT EXISTS source_snapshots (
    id INTEGER PRIMARY KEY AUTOINCREMENT, thread_id TEXT NOT NULL, version TEXT NOT NULL, sources TEXT NOT NULL,
    prompt TEXT NOT NULL, at REAL NOT NULL);
"""
TEXT = 4000          # characters of one message of the owner's
TALK = 12            # earlier messages a follow-up is given
TALK_CHARS = 6000
BUDGET = 60000       # characters a follow-up may send in all; beyond it the owner is asked to narrow it
PAGE = 50
REF = re.compile(r'\[(S\d+)\]')
SOURCE_LINE = re.compile(r'^(?:[\w ]{1,24}:\s*)?(\[S\d+\][\s,;.]*)+$')
_migrated = set()


def _db(state_dir):
    db = jobs._connect(state_dir)
    db.executescript(SCHEMA)
    key = str(Path(state_dir).resolve())
    if key not in _migrated:
        _migrate(db)
        _migrated.add(key)
    return db


def split_draft(kind, draft):
    """(document, refs) of a first draft. A message the owner may send carries no source marks:
    the line that lists them goes, the marks stay known as its refs. Other kinds keep theirs,
    since a statement and its source belong together there."""
    refs = sorted(set(REF.findall(draft)))
    if kind != 'follow_up':
        return draft.strip(), refs
    lines = draft.strip().split('\n')
    while lines and (not lines[-1].strip() or SOURCE_LINE.match(lines[-1].strip())):
        lines.pop()
    return re.sub(r'[ \t]*\[S\d+\]', '', '\n'.join(lines)).strip(), refs


def _next_seq(db, thread_id):
    return db.execute('SELECT COALESCE(MAX(seq), 0) + 1 FROM messages WHERE thread_id = ?', (thread_id,)).fetchone()[0]


def _say(db, thread_id, sender, kind, text, now, refs=None, options=None, run_id=None, snapshot_id=None, version=None, client_id=None):
    seq = _next_seq(db, thread_id)
    cursor = db.execute(
        'INSERT INTO messages (thread_id, seq, sender, type, text, refs, options, run_id, snapshot_id, version, client_id, at) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
        (thread_id, seq, sender, kind, text, json.dumps(refs or []), json.dumps(options or []), run_id, snapshot_id, version, client_id, now))
    db.execute('UPDATE threads SET last_at = ? WHERE id = ?', (now, thread_id))
    return cursor.lastrowid, seq


def _add_version(db, thread_id, text, refs, origin, by, now, parent=None, run_id=None, snapshot_id=None, make_active=True):
    number = db.execute('SELECT COALESCE(MAX(number), 0) + 1 FROM document_versions WHERE thread_id = ?', (thread_id,)).fetchone()[0]
    db.execute('INSERT INTO document_versions (thread_id, number, parent, origin, run_id, text, refs, snapshot_id, by, at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
               (thread_id, number, parent, origin, run_id, text, json.dumps(refs or []), snapshot_id, by, now))
    if make_active:
        db.execute('UPDATE threads SET active_version = ? WHERE id = ?', (number, thread_id))
    return number


def _snapshot(db, thread_id, version, sources, prompt, now):
    """The passages this task may use, kept once for each version of its sources."""
    last = db.execute('SELECT id, version FROM source_snapshots WHERE thread_id = ? ORDER BY id DESC LIMIT 1', (thread_id,)).fetchone()
    if last is not None and last['version'] == version:
        return last['id']
    return db.execute('INSERT INTO source_snapshots (thread_id, version, sources, prompt, at) VALUES (?, ?, ?, ?, ?)',
                      (thread_id, version, json.dumps(sources, ensure_ascii=False), json.dumps(prompt, ensure_ascii=False), now)).lastrowid


def _open(db, scope, suggestion_id, request, now, archived=None):
    row = db.execute('SELECT id FROM threads WHERE suggestion_id = ?', (suggestion_id,)).fetchone()
    if row is not None:
        return row['id']
    thread_id = uuid.uuid4().hex[:16]
    card = request.get('suggestion') or {}
    db.execute('INSERT INTO threads (id, scope, suggestion_id, kind, title, project, card, created_at, last_at, archived_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
               (thread_id, scope, suggestion_id, request.get('kind') or 'status_summary', request.get('title') or '',
                card.get('project') or '', json.dumps(card, ensure_ascii=False), now, now, archived))
    return thread_id


def _migrate(db):
    """Runs kept before tasks existed, each suggestion's as one task; safe to run again."""
    if db.execute('SELECT 1 FROM runs r LEFT JOIN thread_runs t ON t.run_id = r.id WHERE t.run_id IS NULL LIMIT 1').fetchone() is None:
        return
    db.execute('BEGIN IMMEDIATE')
    try:
        # Read again inside the transaction: another process may have moved them meanwhile.
        rows = db.execute('SELECT r.* FROM runs r LEFT JOIN thread_runs t ON t.run_id = r.id WHERE t.run_id IS NULL ORDER BY r.created_at').fetchall()
        for row in rows:
            try:
                request = json.loads(row['request'])
            except ValueError:
                request = {}
            if not isinstance(request, dict) or 'prompt' not in request:
                continue    # not a run a task can be made of; it stays in the history as it is
            sources = request.get('sources') or []
            scope = next((s.get('source_id') for s in sources if s.get('source_id')), '')
            # One the owner had removed from Home is not brought back: its task starts archived.
            thread_id = _open(db, scope, row['suggestion_id'], request, row['created_at'], archived=row['closed_at'])
            snapshot_id = _snapshot(db, thread_id, row['version'], sources, request['prompt'], row['created_at'])
            db.execute('INSERT INTO thread_runs (run_id, thread_id, snapshot_id) VALUES (?, ?, ?)', (row['id'], thread_id, snapshot_id))
            out = db.execute('SELECT * FROM outputs WHERE run_id = ?', (row['id'],)).fetchone()
            if out is not None and row['status'] == 'ready':
                kind = request.get('kind') or 'status_summary'
                text, _ = split_draft(kind, out['draft'])
                number = _add_version(db, thread_id, text, json.loads(out['refs']), 'run', row['client'], out['created_at'],
                                      run_id=row['id'], snapshot_id=snapshot_id)
                _say(db, thread_id, 'assistant', 'revision', '', out['created_at'], refs=json.loads(out['refs']), run_id=row['id'],
                     snapshot_id=snapshot_id, version=number)
        db.execute('UPDATE threads SET read_seq = (SELECT COALESCE(MAX(seq), 0) FROM messages WHERE thread_id = threads.id) WHERE read_seq = 0')
        db.execute('COMMIT')
    except sqlite3.Error:
        db.execute('ROLLBACK')
        raise


def _insert_run(db, suggestion_id, version, client, request, now):
    run_id = uuid.uuid4().hex[:16]
    db.execute('INSERT INTO runs (id, suggestion_id, version, status, client, request, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)',
               (run_id, suggestion_id, version, 'queued', client, json.dumps(request, ensure_ascii=False), now))
    db.execute('INSERT INTO events (run_id, at, kind) VALUES (?, ?, ?)', (run_id, now, 'queued'))
    return run_id


def begin(state_dir, suggestion, client, request, scope):
    """(run, created, task id): the first draft of a suggestion, as a run of its task. The task,
    the passages it may use and the run are recorded together, before anything is started. While
    a run is active no other is created: the same suggestion gets its active run back."""
    with closing(_db(state_dir)) as db:
        db.execute('BEGIN IMMEDIATE')
        try:
            active = db.execute(f'SELECT * FROM runs WHERE status IN {jobs.ACTIVE}').fetchone()
            if active is not None:
                db.execute('COMMIT')
                if active['suggestion_id'] != suggestion['id']:
                    raise CarryError('job_another_running')
                link = db.execute('SELECT thread_id FROM thread_runs WHERE run_id = ?', (active['id'],)).fetchone()
                return jobs._run(active), False, link['thread_id'] if link else None
            now = time.time()
            thread_id = _open(db, scope, suggestion['id'], request, now)
            # Started again from Home: the task is the owner's again, whatever was decided before.
            db.execute('UPDATE threads SET archived_at = NULL, awaiting = 0, last_at = ?, card = ?, title = ? WHERE id = ?',
                       (now, json.dumps(request.get('suggestion') or {}, ensure_ascii=False), request.get('title') or '', thread_id))
            snapshot_id = _snapshot(db, thread_id, suggestion['version'], request.get('sources') or [], request['prompt'], now)
            run_id = _insert_run(db, suggestion['id'], suggestion['version'], client, request, now)
            base = db.execute('SELECT active_version FROM threads WHERE id = ?', (thread_id,)).fetchone()['active_version']
            db.execute('INSERT INTO thread_runs (run_id, thread_id, base_version, snapshot_id, current_version) VALUES (?, ?, ?, ?, ?)',
                       (run_id, thread_id, base, snapshot_id, base))
            db.execute('COMMIT')
        except sqlite3.Error:
            db.execute('ROLLBACK')
            raise
        return jobs._run(db.execute('SELECT * FROM runs WHERE id = ?', (run_id,)).fetchone()), True, thread_id


def complete(state_dir, run_id, reply):
    """Keep what a run produced and mark it ready, together, and only while it still runs: after
    the owner stopped it nothing it says counts. `reply` is the checked answer: a first draft
    (`draft`), or a follow-up's answer, revision or question. True when it was kept."""
    now = time.time()
    with closing(_db(state_dir)) as db:
        db.execute('BEGIN IMMEDIATE')
        try:
            if db.execute("UPDATE runs SET status = 'ready', ended_at = ? WHERE id = ? AND status = 'running'", (now, run_id)).rowcount != 1:
                db.execute('COMMIT')
                return False
            link = db.execute('SELECT * FROM thread_runs WHERE run_id = ?', (run_id,)).fetchone()
            kind = reply['type']
            refs = reply.get('refs') or []
            if kind in ('draft', 'revision'):
                db.execute('INSERT OR REPLACE INTO outputs (run_id, draft, refs, created_at) VALUES (?, ?, ?, ?)',
                           (run_id, reply.get('draft') or reply['document'], json.dumps(refs), now))
            if link is not None:
                thread_id = link['thread_id']
                thread = db.execute('SELECT * FROM threads WHERE id = ?', (thread_id,)).fetchone()
                number = None
                if kind in ('draft', 'revision'):
                    # The new draft becomes the current one unless the owner made another one
                    # current while the assistant worked: then it is kept as a version of its
                    # own, for them to pick, and theirs stays.
                    current = thread['active_version'] == link['current_version']
                    number = _add_version(db, thread_id, reply['document'], refs, 'run', reply.get('by') or 'assistant', now,
                                          parent=link['base_version'], run_id=run_id, snapshot_id=link['snapshot_id'], make_active=current)
                _say(db, thread_id, 'assistant', 'revision' if kind == 'draft' else kind, reply.get('message') or '', now, refs=refs,
                     options=reply.get('options'), run_id=run_id, snapshot_id=link['snapshot_id'], version=number)
                db.execute('UPDATE threads SET awaiting = ? WHERE id = ?', (1 if kind == 'question' else 0, thread_id))
            db.execute('INSERT INTO events (run_id, at, kind) VALUES (?, ?, ?)', (run_id, now, 'ready'))
            db.execute('COMMIT')
        except sqlite3.Error:
            db.execute('ROLLBACK')
            raise
    return True


def _thread(db, thread_id):
    row = db.execute('SELECT * FROM threads WHERE id = ?', (thread_id,)).fetchone() if isinstance(thread_id, str) else None
    if row is None:
        raise CarryError('thread_not_found')
    return row


def _latest_run(db, thread_id):
    return db.execute('SELECT r.* FROM runs r JOIN thread_runs t ON t.run_id = r.id WHERE t.thread_id = ? ORDER BY r.created_at DESC LIMIT 1',
                      (thread_id,)).fetchone()


def _state(thread, run):
    """What a task is doing, in one word: the run's own state while one is active, then whether
    the owner is asked something, then how the last run ended."""
    if run is not None and run['status'] in jobs.ACTIVE:
        return run['status']
    if thread['awaiting']:
        return 'needs_reply'
    if run is not None and run['status'] in ('failed', 'stopped', 'interrupted'):
        return run['status']
    return 'ready' if thread['active_version'] else 'empty'


def _row(db, thread):
    run = _latest_run(db, thread['id'])
    last = db.execute('SELECT seq, sender, type, text FROM messages WHERE thread_id = ? ORDER BY seq DESC LIMIT 1', (thread['id'],)).fetchone()
    said = db.execute("SELECT COALESCE(MAX(seq), 0) FROM messages WHERE thread_id = ? AND sender != 'owner'", (thread['id'],)).fetchone()[0]
    return dict(id=thread['id'], kind=thread['kind'], title=thread['title'], project=thread['project'], state=_state(thread, run),
                card=json.loads(thread['card']), active_version=thread['active_version'], last_at=thread['last_at'],
                archived=thread['archived_at'] is not None, unread=said > thread['read_seq'],
                run=jobs._run(run) if run is not None else None, last=last['text'][:140] if last else '')


def listing(state_dir, show='all', query='', limit=PAGE, offset=0, procs=None):
    """The owner's tasks: those that wait for them and those that run first, then the latest.
    `show` is all, running, needs_reply, ready or archived; `query` is looked for in the title and
    the project, here on this Mac."""
    jobs.reconcile(state_dir, procs)
    with closing(_db(state_dir)) as db:
        rows = [_row(db, t) for t in db.execute('SELECT * FROM threads').fetchall()]
    waiting = sum(1 for r in rows if r['state'] == 'needs_reply' and not r['archived'])
    wanted = ' '.join(str(query or '').casefold().split())
    keep = dict(all=lambda r: not r['archived'], running=lambda r: not r['archived'] and r['state'] in jobs.ACTIVE,
                needs_reply=lambda r: not r['archived'] and r['state'] == 'needs_reply',
                ready=lambda r: not r['archived'] and r['state'] == 'ready', archived=lambda r: r['archived'])
    if show not in keep:
        raise CarryError('invalid_thread_filter')
    rows = [r for r in rows if keep[show](r) and (not wanted or wanted in f"{r['title']} {r['project']}".casefold())]
    rank = lambda r: 0 if r['state'] == 'needs_reply' else 1 if r['state'] in jobs.ACTIVE else 2
    rows.sort(key=lambda r: -r['last_at'])
    rows.sort(key=rank)
    limit = max(1, min(int(limit or PAGE), 200))
    offset = max(0, int(offset or 0))
    return dict(threads=rows[offset:offset + limit], total=len(rows), waiting=waiting, next=offset + limit if offset + limit < len(rows) else None)


def _message(row):
    return dict(seq=row['seq'], sender=row['sender'], type=row['type'], text=row['text'], refs=json.loads(row['refs'] or '[]'),
                options=json.loads(row['options'] or '[]'), run=row['run_id'], snapshot=row['snapshot_id'], version=row['version'], at=row['at'])


def _version(row, full=True):
    out = dict(number=row['number'], parent=row['parent'], origin=row['origin'], by=row['by'], at=row['at'],
               refs=json.loads(row['refs'] or '[]'), snapshot=row['snapshot_id'])
    return dict(out, text=row['text']) if full else out


def passages(prompt):
    """{ref: the passages kept under it}, as the Sources panel shows them."""
    out = {}
    for entry in (prompt.get('evidence') or []) + (prompt.get('items') or []):
        text = entry.get('text') or entry.get('statement') or ''
        out.setdefault(entry.get('source'), []).append(dict(text=text, quote=entry.get('quote') or '', day=entry.get('said_on') or '', state=entry.get('state') or ''))
    for name in ('project', 'card'):
        frame = prompt.get(name)
        if isinstance(frame, dict) and frame.get('source'):
            for field in ('next_action', 'waiting_on', 'review_by', 'due_day'):
                if frame.get(field):
                    out.setdefault(frame['source'], []).append(dict(text=str(frame[field]), field=field, quote='', day='', state=''))
            for check in frame.get('open_checks') or []:
                out.setdefault(frame['source'], []).append(dict(text=check, field='open_check', quote='', day='', state='open'))
    return out


def get(state_dir, thread_id, before=None, limit=PAGE, mark_read=True, available=None, fresh=None, procs=None):
    """One task as its page shows it: its drafts, the last messages (older ones a page at a time
    with `before`), its sources with their passages, and what happened when. `available` says
    which sources are still open to it; `fresh` is the version its sources have now."""
    jobs.reconcile(state_dir, procs)
    with closing(_db(state_dir)) as db:
        thread = _thread(db, thread_id)
        limit = max(1, min(int(limit or PAGE), 200))
        rows = db.execute('SELECT * FROM messages WHERE thread_id = ? AND seq < ? ORDER BY seq DESC LIMIT ?',
                          (thread_id, before if isinstance(before, int) else 10 ** 12, limit + 1)).fetchall()
        more = len(rows) > limit
        talk = [_message(r) for r in reversed(rows[:limit])]
        versions = [_version(r) for r in db.execute('SELECT * FROM document_versions WHERE thread_id = ? ORDER BY number', (thread_id,)).fetchall()]
        snaps = db.execute('SELECT * FROM source_snapshots WHERE thread_id = ? ORDER BY id', (thread_id,)).fetchall()
        events = db.execute('SELECT e.at, e.kind, e.detail, e.run_id FROM events e JOIN thread_runs t ON t.run_id = e.run_id WHERE t.thread_id = ? ORDER BY e.id',
                            (thread_id,)).fetchall()
        if mark_read and talk:
            db.execute('UPDATE threads SET read_seq = MAX(read_seq, ?) WHERE id = ?', (talk[-1]['seq'], thread_id))
            thread = _thread(db, thread_id)
        row = _row(db, thread)
    snapshots = []
    for s in snaps:
        found = passages(json.loads(s['prompt']))
        snapshots.append(dict(id=s['id'], version=s['version'], at=s['at'], sources=[
            dict(src, passages=found.get(src['ref'], []), available=available is None or s['id'] != snaps[-1]['id'] or src['ref'] in available)
            for src in json.loads(s['sources'])]))
    timeline = [dict(at=e['at'], kind=e['kind'], detail=e['detail'] if e['kind'] in ('failed', 'interrupted') else None, run=e['run_id']) for e in events]
    timeline += [dict(at=v['at'], kind='version_' + v['origin'], version=v['number'], parent=v['parent']) for v in versions]
    timeline.sort(key=lambda e: (e['at'], 'version' not in e))    # a draft comes before the end of the run that made it
    current = snapshots[-1] if snapshots else None
    return dict(row, messages=talk, more=more, versions=versions, snapshots=snapshots, timeline=timeline,
                sources_changed=bool(current and fresh and fresh != current['version']),
                sources_gone=bool(current and fresh == ''))


def _available_prompt(prompt, available):
    """The kept passages without those of a source the task may no longer read."""
    out = {}
    for key, value in prompt.items():
        if key in ('evidence', 'items'):
            out[key] = [e for e in value if e.get('source') in available]
        elif key == 'sources':
            out[key] = [s for s in value if s.get('ref') in available]
        elif isinstance(value, dict) and value.get('source') and value['source'] not in available:
            continue
        elif key not in ('deliverable', 'owner_note', 'task', 'today'):
            out[key] = value
    return out


def send(state_dir, thread_id, text, client_id, target, client, language, timeout, available):
    """Record the owner's message and the run that answers it, together, and return at once with
    the run. The same client id again returns what the first one made: a lost reply sent again
    never runs twice. Refused, with nothing recorded, while another run is active, when the text
    is empty or too long, or when no source is left for the task to stand on."""
    text = text.strip() if isinstance(text, str) else ''
    if not text:
        raise CarryError('message_empty')
    if len(text) > TEXT:
        raise CarryError('message_too_long')
    if not isinstance(client_id, str) or not 8 <= len(client_id) <= 64:
        raise CarryError('message_id_required')
    with closing(_db(state_dir)) as db:
        db.execute('BEGIN IMMEDIATE')
        try:
            thread = _thread(db, thread_id)
            again = db.execute('SELECT * FROM messages WHERE thread_id = ? AND client_id = ?', (thread_id, client_id)).fetchone()
            if again is not None:
                run = db.execute('SELECT r.* FROM runs r JOIN thread_runs t ON t.run_id = r.id WHERE t.message_id = ?', (again['id'],)).fetchone()
                db.execute('COMMIT')
                return dict(message=_message(again), run=jobs._run(run) if run else None, created=False)
            if db.execute(f'SELECT 1 FROM runs WHERE status IN {jobs.ACTIVE}').fetchone() is not None:
                raise CarryError('job_another_running')
            if thread['archived_at'] is not None:
                raise CarryError('thread_archived')
            snap = db.execute('SELECT * FROM source_snapshots WHERE thread_id = ? ORDER BY id DESC LIMIT 1', (thread_id,)).fetchone()
            open_refs = [s['ref'] for s in json.loads(snap['sources'])] if snap is not None else []
            open_refs = [r for r in open_refs if available is None or r in available]
            if not open_refs:
                raise CarryError('thread_no_sources')
            base = target if isinstance(target, int) and not isinstance(target, bool) else thread['active_version']
            if base is not None and db.execute('SELECT 1 FROM document_versions WHERE thread_id = ? AND number = ?', (thread_id, base)).fetchone() is None:
                raise CarryError('version_not_found')
            now = time.time()
            message_id, _ = _say(db, thread_id, 'owner', 'text', text, now, snapshot_id=snap['id'], version=base, client_id=client_id)
            # Asking about an older draft does not make it the current one: only a new version does.
            db.execute('UPDATE threads SET awaiting = 0, archived_at = NULL WHERE id = ?', (thread_id,))
            request = dict(kind='turn', job=thread['kind'], title=thread['title'], language=language, timeout=timeout, refs=open_refs)
            run_id = _insert_run(db, thread['suggestion_id'] or thread_id, snap['version'], client, request, now)
            db.execute('INSERT INTO thread_runs (run_id, thread_id, message_id, base_version, snapshot_id, current_version) VALUES (?, ?, ?, ?, ?, ?)',
                       (run_id, thread_id, message_id, base, snap['id'], thread['active_version']))
            sent = db.execute('SELECT * FROM messages WHERE id = ?', (message_id,)).fetchone()
            run = db.execute('SELECT * FROM runs WHERE id = ?', (run_id,)).fetchone()
            db.execute('COMMIT')
        except (sqlite3.Error, CarryError):
            db.execute('ROLLBACK')
            raise
    return dict(message=_message(sent), run=jobs._run(run), created=True)


def turn(state_dir, run_id):
    """What a follow-up run reads, from this task alone: its purpose, the draft the owner meant,
    the last messages and the passages still open to it. Returns (document, allowed refs, task
    kind, base version, what the owner wrote in this task) or raises when it cannot be put
    together. Older talk is left out first; the message, the draft and the passages never are."""
    with closing(_db(state_dir)) as db:
        link = db.execute('SELECT * FROM thread_runs WHERE run_id = ?', (run_id,)).fetchone()
        if link is None:
            raise CarryError('thread_not_found')
        run = db.execute('SELECT request FROM runs WHERE id = ?', (run_id,)).fetchone()
        thread = _thread(db, link['thread_id'])
        snap = db.execute('SELECT * FROM source_snapshots WHERE id = ?', (link['snapshot_id'],)).fetchone()
        asked = db.execute('SELECT * FROM messages WHERE id = ?', (link['message_id'],)).fetchone()
        base = db.execute('SELECT * FROM document_versions WHERE thread_id = ? AND number = ?', (thread['id'], link['base_version'])).fetchone()
        before = db.execute('SELECT * FROM messages WHERE thread_id = ? AND seq < ? ORDER BY seq DESC LIMIT ?',
                            (thread['id'], asked['seq'], TALK)).fetchall()
        owner = db.execute("SELECT text FROM messages WHERE thread_id = ? AND sender = 'owner'", (thread['id'],)).fetchall()
    allowed = json.loads(run['request']).get('refs') or []
    talk, used = [], 0
    for row in before:    # newest first: the oldest are the ones left out
        said = row['text'] or (f'(draft v{row["version"]})' if row['version'] else '')
        if used + len(said) > TALK_CHARS:
            break
        used += len(said)
        talk.append({'from': row['sender'], 'text': said})
    card = json.loads(thread['card'])
    document = dict(task=dict(kind=thread['kind'], title=thread['title'], project=thread['project'], purpose=card.get('focus') or thread['title']),
                    **_available_prompt(json.loads(snap['prompt']), set(allowed)),
                    document=dict(version=base['number'], text=base['text']) if base is not None else None,
                    conversation=list(reversed(talk)), message=asked['text'])
    if len(json.dumps(document, ensure_ascii=False)) > BUDGET:
        raise CarryError('turn_too_large')
    return document, allowed, thread['kind'], link['base_version'], ' '.join(r['text'] for r in owner)


def archive(state_dir, thread_id, archived, procs=None):
    """Hide a task or bring it back. It says nothing about the work it was for, and a task whose
    run is still going has to be stopped first."""
    if type(archived) is not bool:
        raise CarryError('invalid_thread_request')
    jobs.reconcile(state_dir, procs)
    with closing(_db(state_dir)) as db:
        thread = _thread(db, thread_id)
        run = _latest_run(db, thread_id)
        if archived and run is not None and run['status'] in jobs.ACTIVE:
            raise CarryError('thread_running')
        db.execute('UPDATE threads SET archived_at = ? WHERE id = ?', (time.time() if archived else None, thread_id))
        # Archived, its card leaves Home as well and is not offered again until its sources say
        # something new; the runs and drafts stay.
        if archived and thread['suggestion_id']:
            snap = db.execute('SELECT version FROM source_snapshots WHERE thread_id = ? ORDER BY id DESC LIMIT 1', (thread_id,)).fetchone()
            db.execute(f'UPDATE runs SET closed_at = ? WHERE suggestion_id = ? AND closed_at IS NULL AND status NOT IN {jobs.ACTIVE}',
                       (time.time(), thread['suggestion_id']))
            if snap is not None:
                db.execute('INSERT OR IGNORE INTO suggestions (id, updated_at) VALUES (?, ?)', (thread['suggestion_id'], time.time()))
                db.execute('UPDATE suggestions SET hidden_version = ?, updated_at = ? WHERE id = ?', (snap['version'], time.time(), thread['suggestion_id']))


def version(state_dir, thread_id, number):
    with closing(_db(state_dir)) as db:
        _thread(db, thread_id)
        row = db.execute('SELECT * FROM document_versions WHERE thread_id = ? AND number = ?', (thread_id, number)).fetchone()
    if row is None:
        raise CarryError('version_not_found')
    return _version(row)


def _new_version(state_dir, thread_id, text, refs, origin, parent, note):
    now = time.time()
    with closing(_db(state_dir)) as db:
        db.execute('BEGIN IMMEDIATE')
        try:
            _thread(db, thread_id)
            snap = db.execute('SELECT snapshot_id FROM document_versions WHERE thread_id = ? AND number = ?', (thread_id, parent)).fetchone()
            if snap is None:
                raise CarryError('version_not_found')
            number = _add_version(db, thread_id, text, refs, origin, 'owner', now, parent=parent, snapshot_id=snap['snapshot_id'])
            _say(db, thread_id, 'carry', note, '', now, version=number, snapshot_id=snap['snapshot_id'], options=[str(parent)])
            db.execute('COMMIT')
        except (sqlite3.Error, CarryError):
            db.execute('ROLLBACK')
            raise
    return number


def restore(state_dir, thread_id, number):
    """Make an old draft the current one again, as a new version made from it; every version
    that came between stays where it was."""
    old = version(state_dir, thread_id, number)
    return _new_version(state_dir, thread_id, old['text'], old['refs'], 'restore', number, 'restored')


def save(state_dir, thread_id, text, parent):
    """The owner's own edit of a draft, kept as a new version."""
    if not isinstance(text, str) or not text.strip() or len(text) > 40000:
        raise CarryError('invalid_document')
    old = version(state_dir, thread_id, parent)
    if old['text'].strip() == text.strip():
        return parent
    return _new_version(state_dir, thread_id, text.strip(), old['refs'], 'owner', parent, 'edited')


def compare(state_dir, thread_id, older, newer):
    """Two drafts word by word: what stayed, what went and what came."""
    a, b = version(state_dir, thread_id, older)['text'], version(state_dir, thread_id, newer)['text']
    left, right = re.findall(r'\S+|\s+', a), re.findall(r'\S+|\s+', b)
    parts = []
    for op, i1, i2, j1, j2 in difflib.SequenceMatcher(None, left, right, autojunk=False).get_opcodes():
        if op in ('equal',):
            parts.append(dict(op='same', text=''.join(left[i1:i2])))
        else:
            if i2 > i1:
                parts.append(dict(op='removed', text=''.join(left[i1:i2])))
            if j2 > j1:
                parts.append(dict(op='added', text=''.join(right[j1:j2])))
    return dict(older=older, newer=newer, parts=parts)


def recheck(state_dir, thread_id, version, sources, prompt):
    """Take the task's sources as they are now. What was said before keeps the refs it had."""
    now = time.time()
    with closing(_db(state_dir)) as db:
        db.execute('BEGIN IMMEDIATE')
        try:
            _thread(db, thread_id)
            before = db.execute('SELECT id FROM source_snapshots WHERE thread_id = ? ORDER BY id DESC LIMIT 1', (thread_id,)).fetchone()
            snapshot_id = _snapshot(db, thread_id, version, sources, prompt, now)
            if before is None or before['id'] != snapshot_id:
                _say(db, thread_id, 'carry', 'sources_updated', '', now, snapshot_id=snapshot_id)
            db.execute('COMMIT')
        except (sqlite3.Error, CarryError):
            db.execute('ROLLBACK')
            raise


def by_suggestion(state_dir):
    """{suggestion id: (its task, whether the task has a draft)}."""
    with closing(_db(state_dir)) as db:
        rows = db.execute('SELECT id, suggestion_id, active_version FROM threads WHERE suggestion_id IS NOT NULL').fetchall()
    return {r['suggestion_id']: (r['id'], r['active_version'] is not None) for r in rows}


def of_runs(state_dir, run_ids):
    """{run id: its task}."""
    with closing(_db(state_dir)) as db:
        rows = db.execute('SELECT run_id, thread_id FROM thread_runs').fetchall()
    wanted = set(run_ids)
    return {r['run_id']: r['thread_id'] for r in rows if r['run_id'] in wanted}


def card_of_run(state_dir, run_id):
    """The card of the task a run belongs to, as it was when the task was started."""
    with closing(_db(state_dir)) as db:
        row = db.execute('SELECT t.card FROM threads t JOIN thread_runs r ON r.thread_id = t.id WHERE r.run_id = ?', (run_id,)).fetchone()
    return json.loads(row['card']) if row else None


def suggestion_of(state_dir, thread_id):
    with closing(_db(state_dir)) as db:
        thread = _thread(db, thread_id)
        snap = db.execute('SELECT * FROM source_snapshots WHERE thread_id = ? ORDER BY id DESC LIMIT 1', (thread_id,)).fetchone()
    return dict(suggestion=thread['suggestion_id'], kind=thread['kind'], scope=thread['scope'],
                sources=json.loads(snap['sources']) if snap else [], version=snap['version'] if snap else '')


# -- with the workspace: which sources are still open, and starting the run of a message ------

def _available(workspace, sources):
    """The refs of the sources a task may still read: a note has to be in the owner's own notes
    folder and still there. A source taken away is not carried into a new turn."""
    from .vaultview import own_sources
    roots = {s.source_id: Path(s.root).expanduser() for s in own_sources(workspace)}
    out = set()
    for src in sources:
        if src.get('path'):
            root = roots.get(src.get('source_id'))
            if root is not None and (root / src['path']).is_file():
                out.add(src['ref'])
        else:
            out.add(src['ref'])    # a card: kept as it was read; it is asked again only at a first draft
    return out


def _fresh(workspace, kept):
    """The version the task's sources have now; '' when nothing makes its suggestion any more."""
    from . import suggestions
    import datetime
    found = suggestions._find(workspace, kept['suggestion'], datetime.date.today()) if kept['suggestion'] else None
    return found['version'] if found else ''


def view(workspace, thread_id, procs=None, before=None, limit=PAGE, mark_read=True):
    kept = suggestion_of(workspace.state_dir, thread_id)
    out = get(workspace.state_dir, thread_id, before=before, limit=limit, mark_read=mark_read,
              available=_available(workspace, kept['sources']), procs=procs)
    if out['state'] not in jobs.ACTIVE and out['snapshots']:
        # Whether the notes say something else now is asked only while nothing runs: it reads
        # every project note, and the app must stay free to stop a run.
        fresh = _fresh(workspace, kept)
        out.update(sources_changed=bool(fresh) and fresh != out['snapshots'][-1]['version'], sources_gone=fresh == '')
    return out


def post(workspace, thread_id, text, client_id, target, procs):
    """The owner's message to a task: recorded with its run, the run started apart from the app."""
    from . import discovery, harvest, suggestions
    who = suggestions.assistant(workspace)
    if not who['available']:
        raise CarryError('job_no_assistant')
    kept = suggestion_of(workspace.state_dir, thread_id)
    language = harvest.draft_language(workspace, discovery.own_vault(workspace)[1])
    out = send(workspace.state_dir, thread_id, text, client_id, target, who['client'], language, suggestions.TIMEOUT,
               _available(workspace, kept['sources']))
    if out['created']:
        run_id = out['run']['id']
        try:
            proc = suggestions.spawn(workspace, run_id)
        except OSError:
            jobs.move(workspace.state_dir, run_id, 'failed', jobs.ACTIVE, error='runner_not_started')
        else:
            procs[run_id] = proc
            jobs.set_pid(workspace.state_dir, run_id, proc.pid)
        out['run'] = jobs.status(workspace.state_dir, run_id, procs)
    return dict(out, thread=thread_id)


def refresh_sources(workspace, thread_id):
    """Take the sources as the notes have them now, when the task's suggestion still stands."""
    from . import suggestions
    import datetime
    kept = suggestion_of(workspace.state_dir, thread_id)
    today = datetime.date.today()
    found = suggestions._find(workspace, kept['suggestion'], today) if kept['suggestion'] else None
    if found is None:
        raise CarryError('suggestion_gone')
    options = suggestions._options(found, jobs.options(workspace.state_dir).get(found['id']))
    recheck(workspace.state_dir, thread_id, found['version'], [s for s in found['sources'] if s['ref'] not in options['exclude']],
            suggestions._prompt(found, today, options))
