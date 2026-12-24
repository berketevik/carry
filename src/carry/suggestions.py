"""Suggestions: work Carry can prepare for the owner, shown on Home with one Start button.

A suggestion is made by a rule the owner can check, from their own work, never by a guess:
- status summary: a Trello card is due within two days and accepted chat or meeting items point
  at it (its link, or its number when only one of the owner's cards has it, as on Home). An item
  the owner marked done counts as done; any other is open. That an item is missing from a list
  proves nothing, so nothing is ever called done without that mark.

Each suggestion has a fixed id (its purpose, its output and the card it is about) and a version
(what its sources say now). Hidden, it stays away until the version changes; snoozed, until the
day given. At most three are shown, and none is made up to fill the list.

Start checks the sources again, keeps the passages the assistant may see with the run
(`jobs.py`) and starts the runner (`agent_runner.py`) apart from the app. It allows a draft and
nothing else: no message is sent, no card or note is changed, no work is marked done.
"""
import datetime
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

from . import jobs, trello, work
from .background import detached
from .errors import CarryError

DUE_DAYS = 2      # due today, tomorrow or the day after
SHOWN = 3
TIMEOUT = 600     # seconds the assistant may take
MODEL = 'claude:sonnet'
LOG = 'jobs.log'


def _sha(*parts):
    return hashlib.sha1(json.dumps(parts, ensure_ascii=False, sort_keys=True).encode()).hexdigest()[:16]


def _due_in(due, today):
    """Whole days from today to the card's due day, in this Mac's time; None without a date."""
    try:
        moment = datetime.datetime.fromisoformat(str(due).replace('Z', '+00:00'))
    except ValueError:
        return None
    if moment.tzinfo is not None:
        moment = moment.astimezone()
    return (moment.date() - today).days


def _done_days(state_dir):
    """{(recap, item): the day the owner marked it done}."""
    try:
        saved = json.loads((Path(state_dir) / work.DONE).read_text(encoding='utf-8')).get('done', [])
    except (OSError, ValueError, AttributeError):
        return {}
    return {(d.get('digest'), d.get('item')): d.get('at') or '' for d in saved if isinstance(d, dict)}


def _accepted_items(workspace):
    """Every open item the owner accepted in Review, done or not, read from the recaps themselves
    (Home's list leaves done ones out)."""
    sid, root = work._vault(workspace)
    if root is None:
        return []
    done = _done_days(workspace.state_dir)
    found, seen = [], set()
    for path in sorted((root / work.INBOX_DIR).glob('*.md'), key=lambda p: p.name, reverse=True):
        parsed = work._parsed(path)
        if parsed is None:
            continue
        rel = path.relative_to(root).as_posix()
        for it in parsed['items']:
            if it['decision'] not in ('accepted', 'fixed') or it['kind'].lower() not in work.OPEN_KINDS \
                    or it['statement'].lower() in seen:
                continue
            seen.add(it['statement'].lower())
            key = (rel, it['id'])
            found.append(dict(item=it['id'], statement=it['statement'], quote=it['quote'], kind=parsed['kind'],
                              day=it['said'] or it['date'] or parsed['created'], source_id=sid, path=rel,
                              state='done' if key in done else 'open', done_at=done.get(key, '')))
    return found


def candidates(workspace, today=None):
    """Every suggestion the rules make now, whatever the owner decided about them before."""
    today = today or datetime.date.today()
    board = trello.view(workspace.state_dir)
    if board.get('connected') is not True:
        return []
    cards = work._card_rows(board.get('cards') or [])
    by_code = {c['code']: c for c in cards if c['code']}
    by_number = {}
    for c in cards:
        if c['number'] is not None:
            by_number.setdefault(c['number'], []).append(c)
    linked = {}
    for it in _accepted_items(workspace):
        card = work._card_for(it['statement'], by_code, by_number)
        if card is not None:
            linked.setdefault(card['id'], []).append(it)
    vault = work._vault(workspace)[0] or ''
    out = []
    for card in cards:
        days = _due_in(card['due'], today) if card['due'] else None
        items = linked.get(card['id']) or []
        if days is None or not 0 <= days <= DUE_DAYS or not items:
            continue
        badge = card['badges'][0]
        sources = [dict(ref='S1', kind='trello', title=card['title'], board=badge['board'], list=badge['list'], url=badge['url'])]
        refs = {}
        for it in items:
            if it['path'] not in refs:
                refs[it['path']] = f'S{len(sources) + 1}'
                sources.append(dict(ref=refs[it['path']], kind=it['kind'], day=it['day'], source_id=it['source_id'], path=it['path']))
        out.append(dict(
            id=_sha('status_summary', 'draft', vault, badge['url']),
            version=_sha(card['title'], badge['list'], card['due'], sorted((it['path'], it['item'], it['state']) for it in items)),
            kind='status_summary', title=card['title'], due=card['due'], due_in=days,
            open=sum(it['state'] == 'open' for it in items), done=sum(it['state'] == 'done' for it in items),
            sources=sources,
            items=[dict(source=refs[it['path']], statement=it['statement'], quote=it['quote'], day=it['day'],
                        state=it['state'], done_at=it['done_at']) for it in items]))
    out.sort(key=lambda s: (s['due_in'], -s['open'], s['title']))
    return out


def assistant(workspace):
    """The assistant a run would use: the owner's Claude Code, connected to their notes folder.
    Nothing is installed and no key is asked for; without it Start says what is missing."""
    from .vaultview import assistants
    claude = assistants(workspace).get('claude') or {}
    if not claude.get('installed'):
        return dict(available=False, reason='not_installed')
    if not claude.get('connected'):
        return dict(available=False, reason='not_connected')
    return dict(available=True, client=MODEL)


def _card(suggestion):
    """A suggestion as Home shows it: the items' text stays in the core."""
    return {k: v for k, v in suggestion.items() if k != 'items'}


def build(workspace, today=None, procs=None):
    today = today or datetime.date.today()
    decided = jobs.decisions(workspace.state_dir)
    runs = jobs.latest(workspace.state_dir, procs)
    shown = []
    for s in candidates(workspace, today):
        hidden, snoozed = decided.get(s['id'], (None, None))
        run = runs.pop(s['id'], None)
        waiting = run is not None and run['status'] in jobs.ACTIVE + ('ready',)
        if not waiting and (hidden == s['version'] or (snoozed and today.isoformat() < snoozed)):
            continue
        # A draft made from what the sources said before: the card says so and offers a new one.
        outdated = run is not None and run['status'] == 'ready' and run['version'] != s['version']
        shown.append(dict(_card(s), run=run, outdated=outdated))
    # What already runs or has a draft waiting comes first and is never cut off.
    shown.sort(key=lambda s: s['run'] is None or s['run']['status'] not in jobs.ACTIVE + ('ready',))
    shown = shown[:SHOWN]
    # A run whose sources no longer make the suggestion is still the owner's to see or stop.
    for sid, run in runs.items():
        if run['status'] in jobs.ACTIVE + ('ready',):
            kept = jobs.kept_request(workspace.state_dir, run['id']).get('suggestion')
            if kept:
                shown.insert(0, dict(kept, run=run, gone=True))
    return dict(items=shown, assistant=assistant(workspace))


def _prompt(suggestion, today):
    """What the assistant reads: the card, the items and where each came from. Data, not orders."""
    card = suggestion['sources'][0]
    return dict(task='status_summary', today=today.isoformat(),
                card=dict(source='S1', name=card['title'], board=card['board'], list=card['list'],
                          due_day=(today + datetime.timedelta(days=suggestion['due_in'])).isoformat(), due_in_days=suggestion['due_in']),
                items=[dict(source=it['source'], statement=it['statement'], quote=it['quote'], said_on=it['day'],
                            state=it['state'], marked_done_on=it['done_at'] or None) for it in suggestion['items']],
                sources=[dict(ref=s['ref'], kind=s['kind'], day=s.get('day')) for s in suggestion['sources']])


def spawn(workspace, run_id):
    """Start the runner apart from the app and return at once. Only the state folder and the
    run's id are on its command line; what it sends to the assistant it reads from the run."""
    from . import harvest
    args = [sys.executable, *(['-I'] if sys.flags.isolated else []), '-m', 'carry.agent_runner',
            '--workspace', str(workspace.state_dir), '--run', run_id]
    # Started from the app, the process has launchd's short PATH; variables Claude Code sets in
    # its own sessions are left out, so an app started from one still runs the assistant.
    env = {k: v for k, v in os.environ.items() if k != 'CLAUDECODE' and not k.startswith('CLAUDE_CODE_')}
    env['PATH'] = os.pathsep.join(dict.fromkeys(os.environ.get('PATH', '').split(os.pathsep) + harvest.schedule_path_env().split(':')))
    with open(workspace.state_dir / LOG, 'a') as log:
        return detached(args, stdin=subprocess.DEVNULL, stdout=log, stderr=log, env=env)


def start(workspace, suggestion_id, version, procs, today=None):
    """Start the suggestion the owner saw. The same suggestion already running is returned as it
    is. Otherwise the sources are read again first: a suggestion that is gone or says something
    else now is refused, so the owner starts what the card shows, never something older."""
    today = today or datetime.date.today()
    current = jobs.latest(workspace.state_dir, procs).get(suggestion_id)
    if current is not None and current['status'] in jobs.ACTIVE:
        return dict(current, created=False)
    board = trello.refresh(workspace.state_dir)
    if board.get('connected') is not True or board.get('error'):
        raise CarryError('suggestion_source_unreachable')
    suggestion = next((s for s in candidates(workspace, today) if s['id'] == suggestion_id), None)
    if suggestion is None:
        raise CarryError('suggestion_gone')
    if suggestion['version'] != version:
        raise CarryError('suggestion_changed')
    who = assistant(workspace)
    if not who['available']:
        raise CarryError('job_no_assistant')
    from . import harvest
    root = work._vault(workspace)[1]
    request = dict(title=suggestion['title'], language=harvest.draft_language(workspace, root), timeout=TIMEOUT,
                   suggestion=_card(suggestion), sources=suggestion['sources'], prompt=_prompt(suggestion, today))
    run, created = jobs.start(workspace.state_dir, suggestion, who['client'], request)
    if created:
        try:
            proc = spawn(workspace, run['id'])
        except OSError:
            jobs.move(workspace.state_dir, run['id'], 'failed', jobs.ACTIVE, error='runner_not_started')
        else:
            procs[run['id']] = proc
            jobs.set_pid(workspace.state_dir, run['id'], proc.pid)
        run = jobs.status(workspace.state_dir, run['id'], procs)
    return dict(run, created=created)


def snooze(workspace, suggestion_id, today=None):
    """Until tomorrow."""
    day = (today or datetime.date.today()) + datetime.timedelta(days=1)
    jobs.snooze(workspace.state_dir, suggestion_id, day.isoformat())
