"""Suggestions: work Carry can prepare for the owner, shown on Home with one Start button.

A suggestion is made by a rule the owner can check, from their own work, never by a guess:
- status summary: a Trello card is due within two days and accepted chat or meeting items point
  at it (its link, or its number when only one of the owner's cards has it, as on Home). An item
  the owner marked done counts as done; any other is open. That an item is missing from a list
  proves nothing, so nothing is ever called done without that mark.
- from the owner's own notes, with or without Trello (`discovery.py`): a follow-up for what a
  project waits for, what the owner said they would prepare, two decisions that disagree, and
  a look at a risk. With the owner's permission their assistant proposes more from short
  passages; those count only after their sources and quotes were checked.

Each suggestion has a fixed id (its purpose, its output and the work it is about) and a version
(what its sources say now). Hidden, it stays away until the version changes; snoozed, until the
day given. What runs or has a draft waiting always shows; next to those at most three new ones
are shown, the strongest of each piece of work, and none is made up to fill the list.

Start checks the sources again, and only the services the suggestion rests on: work made from
notes starts while Trello is away. It keeps the passages the assistant may see with the run
(`jobs.py`) and starts the runner (`agent_runner.py`) apart from the app. It allows a draft and
nothing else: no message is sent, no card or note is changed, no work is marked done. Edit
changes the form of the draft and may leave sources out; it never adds one.
"""
import datetime
import os
import subprocess
import sys

from . import discovery, jobs, trello, work
from .background import detached
from .discovery import _sha
from .errors import CarryError

DUE_DAYS = 2      # due today, tomorrow or the day after
SHOWN = 3         # new suggestions on Home; what runs or waits with a draft comes on top of these
TIMEOUT = 600     # seconds the assistant may take
MODEL = 'claude:sonnet'
LOG = 'jobs.log'
WAITING = jobs.ACTIVE + ('ready',)
# How a draft can be asked for, the first being what Start makes when the owner changed nothing.
FORMATS = dict(status_summary=('summary', 'bullets'), follow_up=('message', 'email'),
               commitment=('report', 'checklist', 'reply', 'comparison'), decision_compare=('table',),
               risk_review=('review', 'checklist'))
LENGTHS = ('short', 'medium')
NOTE = 300
MIN_SOURCES = dict(decision_compare=2)

_due_in = discovery._local_due
_done_days = discovery.done_days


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


def _status_summaries(workspace, cards, today):
    """A card due within two days that accepted items point at. Its id and version are as they
    were before other kinds existed, so what the owner hid or drafted then still holds."""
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
            origin='local', work='card:' + badge['url'], project='', providers=['trello'], format='summary',
            signals=dict(due_in=days, commitment=False, blocks=False, priority=False, sources=len(sources)),
            sources=sources,
            items=[dict(source=refs[it['path']], statement=it['statement'], quote=it['quote'], day=it['day'],
                        state=it['state'], done_at=it['done_at']) for it in items]))
    return out


def candidates(workspace, today=None):
    """Every suggestion the rules make now, whatever the owner decided about them before. Only the
    owner's own notes are read; with only a team's knowledge base connected there is nothing."""
    today = today or datetime.date.today()
    if discovery.own_vault(workspace)[1] is None:
        return []
    found = discovery.collect(workspace, today)
    out = discovery.rules(found, today)
    board = trello.view(workspace.state_dir)
    if board.get('connected') is True:    # only what rests on Trello needs it
        cards = work._card_rows(board.get('cards') or [])
        out += _status_summaries(workspace, cards, today) + discovery.card_risks(found, cards, today)
    local = {(s['work'], s['kind']) for s in out}
    # What a rule already found is not shown twice in the assistant's words.
    out += [s for s in discovery.proposed(workspace, found) if (s['work'], s['kind']) not in local]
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


def _source_key(source):
    return source.get('url') or source.get('path') or ''


def _options(suggestion, saved):
    """How the owner asked for this draft, as it applies to the sources the suggestion has now."""
    saved = saved or {}
    formats = FORMATS[suggestion['kind']]
    left_out = set(saved.get('exclude') or [])
    exclude = [s['ref'] for s in suggestion['sources'] if _source_key(s) in left_out]
    if len(suggestion['sources']) - len(exclude) < MIN_SOURCES.get(suggestion['kind'], 1):
        exclude = []
    return dict(format=saved.get('format') if saved.get('format') in formats else suggestion.get('format') or formats[0],
                length=saved.get('length') if saved.get('length') in LENGTHS else LENGTHS[0],
                note=saved.get('note') or '', exclude=exclude)


def _card(suggestion, saved=None):
    """A suggestion as Home shows it: the passages stay in the core."""
    card = {k: v for k, v in suggestion.items() if k not in ('items', 'evidence', 'frame', 'signals')}
    return dict(card, options=_options(suggestion, saved), formats=list(FORMATS[suggestion['kind']]))


def build(workspace, today=None, procs=None):
    from . import threads as tasks
    today = today or datetime.date.today()
    state_dir = workspace.state_dir
    decided, runs, less, saved = jobs.decisions(state_dir), jobs.latest(state_dir, procs), jobs.less(state_dir), jobs.options(state_dir)
    waiting, fresh, earlier = [], [], {}
    for s in candidates(workspace, today):
        hidden, snoozed = decided.get(s['id'], (None, None))
        run = runs.pop(s['id'], None)
        if run is not None and run['status'] in WAITING:
            # A draft made from what the sources said before: the card says so and offers a new one.
            outdated = run['status'] == 'ready' and run['version'] != s['version']
            waiting.append(dict(_card(s, saved.get(s['id'])), run=run, outdated=outdated))
        elif hidden not in (s['version'], jobs.EVERY_VERSION) and not (snoozed and today.isoformat() < snoozed):
            fresh.append(s)
            earlier[s['id']] = run
    # A run whose sources no longer make the suggestion is still the owner's to see or stop.
    for sid, run in runs.items():
        if run['status'] in WAITING:
            kept = jobs.kept_request(state_dir, run['id']).get('suggestion') or tasks.card_of_run(state_dir, run['id'])
            if kept:
                waiting.insert(0, dict(kept, run=run, gone=True))
    waiting.sort(key=lambda s: s['run']['created_at'])    # in the order the owner started them
    # New ones: one for each piece of work. Another draft for work that already has one running or
    # waiting is a different thing to prepare, so it may still be offered.
    ranked = discovery.strongest(fresh, less)
    new = [dict(_card(s, saved.get(s['id'])), run=earlier[s['id']], outdated=False) for s in discovery.pick(ranked, SHOWN, less)]
    # Each card whose suggestion was started leads to its task, where the drafts and the talk are,
    # however its last run ended.
    started = tasks.by_suggestion(state_dir)
    for s in waiting + new:
        s['thread'], s['drafted'] = started.get(s['id'], (None, False))
    return dict(items=waiting + new, assistant=assistant(workspace),
                settings=dict(discovery.settings(state_dir), less=less))


def _prompt(suggestion, today, options):
    """What the assistant reads: the work, its evidence and where each piece came from. Data, not
    orders; only how the owner asked for the draft is theirs to say."""
    kept = [s for s in suggestion['sources'] if s['ref'] not in options['exclude']]
    refs = {s['ref'] for s in kept}
    asked = dict(deliverable=dict(format=options['format'], length=options['length']))
    if options['note']:
        asked['owner_note'] = options['note']
    sources = [dict(ref=s['ref'], kind=s['kind'], day=s.get('day')) for s in kept]
    if suggestion['kind'] == 'status_summary':
        card = suggestion['sources'][0]
        plain = options == _options(suggestion, None)    # asked as before: the document is as it was
        return dict(task='status_summary', today=today.isoformat(),
                    card=dict(source='S1', name=card['title'], board=card['board'], list=card['list'],
                              due_day=(today + datetime.timedelta(days=suggestion['due_in'])).isoformat(), due_in_days=suggestion['due_in']),
                    items=[dict(source=it['source'], statement=it['statement'], quote=it['quote'], said_on=it['day'],
                                state=it['state'], marked_done_on=it['done_at'] or None)
                           for it in suggestion['items'] if it['source'] in refs],
                    sources=sources, **({} if plain else asked))
    frame = {k: v for k, v in suggestion['frame'].items() if v is not None and (not isinstance(v, dict) or v.get('source') in refs)}
    return dict(task=suggestion['kind'], today=today.isoformat(), **frame,
                evidence=[e for e in suggestion['evidence'] if e['source'] in refs], sources=sources, **asked)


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


def _find(workspace, suggestion_id, today):
    return next((s for s in candidates(workspace, today) if s['id'] == suggestion_id), None)


def start(workspace, suggestion_id, version, procs, today=None):
    """Start the suggestion the owner saw. The same suggestion already running is returned as it
    is. Otherwise its sources are read again first, and the services it rests on asked again (a
    suggestion made from notes never waits for Trello): one that is gone or says something else
    now is refused, so the owner starts what the card shows, never something older. What the
    assistant proposed starts from the proposal that was checked; it is not asked a second time."""
    today = today or datetime.date.today()
    current = jobs.latest(workspace.state_dir, procs).get(suggestion_id)
    if current is not None and current['status'] in jobs.ACTIVE:
        from . import threads
        return dict(current, created=False, thread=threads.of_runs(workspace.state_dir, [current['id']]).get(current['id']))
    suggestion = _find(workspace, suggestion_id, today)
    if suggestion is not None and 'trello' in suggestion['providers']:
        board = trello.refresh(workspace.state_dir)
        if board.get('connected') is not True or board.get('error'):
            raise CarryError('suggestion_source_unreachable')
        suggestion = _find(workspace, suggestion_id, today)
    if suggestion is None:
        raise CarryError('suggestion_gone')
    if suggestion['version'] != version:
        raise CarryError('suggestion_changed')
    who = assistant(workspace)
    if not who['available']:
        raise CarryError('job_no_assistant')
    from . import harvest
    saved = jobs.options(workspace.state_dir).get(suggestion_id)
    options = _options(suggestion, saved)
    sources = [s for s in suggestion['sources'] if s['ref'] not in options['exclude']]
    title = suggestion.get('title') or suggestion.get('project') or suggestion.get('focus') or ''
    request = dict(kind=suggestion['kind'], title=title, timeout=TIMEOUT,
                   language=harvest.draft_language(workspace, discovery.own_vault(workspace)[1]),
                   suggestion=_card(suggestion, saved), sources=sources, options=options,
                   prompt=_prompt(suggestion, today, options))
    from . import threads
    scope = discovery.own_vault(workspace)[0].source_id
    run, created, thread = threads.begin(workspace.state_dir, suggestion, who['client'], request, scope)
    if created:
        try:
            proc = spawn(workspace, run['id'])
        except OSError:
            jobs.move(workspace.state_dir, run['id'], 'failed', jobs.ACTIVE, error='runner_not_started')
        else:
            procs[run['id']] = proc
            jobs.set_pid(workspace.state_dir, run['id'], proc.pid)
        run = jobs.status(workspace.state_dir, run['id'], procs)
    return dict(run, created=created, thread=thread)


def edit(workspace, suggestion_id, chosen, today=None):
    """Keep how the owner wants a suggestion's draft: its form, its length, a note of theirs, and
    sources to leave out. It narrows what the assistant reads and never widens it; the note is
    the owner's own words and gives the assistant nothing it did not have."""
    suggestion = _find(workspace, suggestion_id, today or datetime.date.today())
    if suggestion is None:
        raise CarryError('suggestion_gone')
    if not isinstance(chosen, dict) or chosen.get('format') not in FORMATS[suggestion['kind']] or chosen.get('length') not in LENGTHS \
            or not isinstance(chosen.get('note', ''), str) or len(chosen.get('note', '')) > NOTE \
            or not isinstance(chosen.get('exclude', []), list):
        raise CarryError('invalid_suggestion_options')
    by_ref = {s['ref']: s for s in suggestion['sources']}
    if not all(isinstance(r, str) and r in by_ref for r in chosen.get('exclude', [])) \
            or len(by_ref) - len(set(chosen.get('exclude', []))) < MIN_SOURCES.get(suggestion['kind'], 1):
        raise CarryError('invalid_suggestion_options')
    # Sources are kept by what they are, not by their place in today's list.
    jobs.set_options(workspace.state_dir, suggestion_id, dict(
        format=chosen['format'], length=chosen['length'], note=chosen.get('note', '').strip(),
        exclude=sorted(_source_key(by_ref[r]) for r in set(chosen.get('exclude', [])))))


def feedback(workspace, suggestion_id, version, reason, today=None):
    """Turn a suggestion down with a reason: already done, not the owner's, or less of its kind.
    It hides that one suggestion; the work it was about stays as it is."""
    suggestion = _find(workspace, suggestion_id, today or datetime.date.today())
    kind = suggestion['kind'] if suggestion else ''
    if not isinstance(version, str) or not version:
        raise CarryError('invalid_suggestion')
    jobs.feedback(workspace.state_dir, suggestion_id, kind, reason, version)


def snooze(workspace, suggestion_id, today=None):
    """Until tomorrow."""
    day = (today or datetime.date.today()) + datetime.timedelta(days=1)
    jobs.snooze(workspace.state_dir, suggestion_id, day.isoformat())
