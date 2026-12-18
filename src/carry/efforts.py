"""Projects: the owner's effort notes (`type: effort`) on one page, with what they say about progress.

Read only: nothing here writes a note, its frontmatter or Carry's state. The page shows what the
notes record and invents nothing; a field a note does not have is simply not shown.

- Every Markdown note of the owner's vault (the source the app shows first, its exclusions kept)
  whose `type` is `effort`. The template gives `intensity`; `stage`, `next_action`, `waiting_on`,
  `stage_basis`, `review_required`, `priority`, `focus_week` and `review_by` show when a note has them.
- Progress is counted, never estimated: ticked and open checklist boxes (`- [x]`, `- [ ]`), and the
  rows of a time log, a table whose header has a date column first and a duration column
  ("Date | Time spent | Done", "Tarih | Süre | Yapılanlar"). Only the duration at the start of a
  cell is read ("~2:00", "1,5 sa", "45 min", "1 h 30 min"); what follows in brackets (clock times,
  run times) is not, a range ("2-3 h") or an empty cell adds nothing and is counted as missing,
  and a "Total" row is skipped so it is not counted twice.
- Chats and meetings: the items of the inbox recaps that Carry linked to the note (`↔ [[Note]]`),
  from the last weeks; an item rejected in Review or marked done on Home is left out. Nothing is
  matched by a similar name.
- Latest activity is the newest dated evidence in the note: a time-log row, a dated source, the
  OKF `generated.at`, a linked chat item, else its `created` day. A file's time is not used: a
  sync or a bulk commit touches many notes at once.
- Points worth a look are reported, never fixed: a done effort with open boxes, a passed
  `review_by` or `stale_after`, an effort marked "on" with no dated activity for a month.
"""
import datetime
import re
from pathlib import Path

from . import digest, okf
from .markdown import parse_frontmatter
from .paths import walk_markdown
from .profile import fold

INTENSITIES = ('on', 'ongoing', 'simmering', 'sleeping')
CARRY_DAYS = 45      # chat and meeting items shown under an effort
QUIET_DAYS = 30      # an effort marked "on" with no dated activity for longer is pointed out
TIMELINE_DAYS = 400  # time-log rows sent to the app
HEAD_BYTES = 4096
DAY = re.compile(r'(\d{4}-\d{2}-\d{2})')
MONTH = re.compile(r'(\d{4}-\d{2})(?!-\d)')
CHECK = re.compile(r'^\s*[-*+] \[([ xX])\] (.+)$')
SEPARATOR = re.compile(r'^:?-{2,}:?$')
UNIT = re.compile(r'(\d+(?:[.,]\d+)?)\s*(hours?|hrs?|h|saat|sa|minutes?|mins?|dakika|dk)(?![^\W\d_])')
MINUTES = ('minute', 'minutes', 'min', 'mins', 'dakika', 'dk')
# Whole header words. "time", "saat" and "zaman" are left out: they also name a clock-time column
# ("Time", "Saat" with 14:30), which must not be read as hours.
DATE_HEADS = {'date', 'day', 'tarih', 'gun'}
DURATION_HEADS = {'duration', 'hours', 'spent', 'effort', 'sure', 'efor'}
TOTAL_ROWS = ('total', 'toplam')
LINK = re.compile(r'\[\[([^\]|#]+)')
_notes = {}    # path: ((mtime_ns, size), parsed note or None when it is not an effort)


def hours(cell):
    """The duration at the start of a time-log cell, in hours; None when there is none to read."""
    text = re.sub(r'[*_~≈]', '', cell or '').strip().lower()
    text = re.split(r'[(;]', text, maxsplit=1)[0].strip()
    if not text or re.search(r'\d\s*[-–]\s*\d', text):
        return None
    clock = re.fullmatch(r'(\d+):(\d{2})', text)
    if clock:
        return round(int(clock.group(1)) + int(clock.group(2)) / 60, 2)
    total, found = 0.0, False
    for number, unit in UNIT.findall(text):
        value = float(number.replace(',', '.'))
        total += value / 60 if unit in MINUTES else value
        found = True
    return round(total, 2) if found else None


def _day(cell):
    m = DAY.search(cell or '')
    if m:
        return m.group(1)
    m = MONTH.search(cell or '')
    return m.group(1) + '-01' if m else ''


def _cells(line):
    return [c.strip().replace('\\|', '|') for c in line.strip().strip('|').split('|')]


def _words(cell):
    return set(re.findall(r'\w+', fold(cell)))


def _duration_column(header):
    """The duration column of a time log's header, or None when the table is not a time log: the
    first column is a date ("Date", "Tarih") and a later one a duration ("Time spent", "Süre"),
    matched by whole words so "Güncelleme" is no day and "before" no effort."""
    if not header or not _words(header[0]) & DATE_HEADS:
        return None
    return next((i for i, c in enumerate(header) if i and _words(c) & DURATION_HEADS), None)


def read_body(body):
    """(open boxes, ticked boxes, time-log rows) of a note's body."""
    open_, ticked, rows = [], [], []
    lines = body.split('\n')
    i = 0
    while i < len(lines):
        line = lines[i]
        box = CHECK.match(line)
        if box:
            (ticked if box.group(1) in 'xX' else open_).append(box.group(2).strip())
        elif line.strip().startswith('|') and (i == 0 or not lines[i - 1].strip().startswith('|')):
            column = _duration_column(_cells(line))
            i += 1
            while i < len(lines) and lines[i].strip().startswith('|'):
                cells = _cells(lines[i])
                i += 1
                if column is None or all(SEPARATOR.match(c) for c in cells if c):
                    continue
                if any(fold(cells[0]).strip('*_ ').startswith(t) for t in TOTAL_ROWS):
                    continue
                duration = cells[column] if column < len(cells) else ''
                text = ' | '.join(c for n, c in enumerate(cells[1:], 1) if n != column and c)
                rows.append(dict(date=cells[0], day=_day(cells[0]), duration=duration, hours=hours(duration), text=text))
            continue
        i += 1
    return open_, ticked, rows


def _text(value):
    if value is None or value is False:
        return ''
    if isinstance(value, (list, tuple)):
        return '; '.join(t for t in map(_text, value) if t)
    return str(value).strip()


def _read(path):
    """The note's frontmatter and body when it is an effort, else None; read again only once changed."""
    try:
        info = path.stat()
    except OSError:
        return None
    stamp = (info.st_mtime_ns, info.st_size)
    cached = _notes.get(path)
    if cached and cached[0] == stamp:
        return cached[1]
    note = None
    try:
        with open(path, 'rb') as f:
            head = f.read(HEAD_BYTES)
            if head.startswith(b'---') and b'type' in head:
                text = (head + f.read()).decode('utf-8', errors='ignore')
                front, body = parse_frontmatter(text)
                if isinstance(front, dict) and str(front.get('type', '')).strip().lower() == 'effort':
                    note = (front, body)
    except OSError:
        return None
    _notes[path] = (stamp, note)
    return note


def _vault(workspace):
    from .vaultview import default_vault
    sid = default_vault(workspace)
    if not sid:
        return None, None
    source = workspace.source(sid)
    root = Path(source.root).expanduser()
    return (None, None) if source.github or not root.is_dir() else (source, root)


def _recap_items(root, done, today):
    """Inbox recap items Carry linked to a note, by the note's folded name."""
    from .work import INBOX_DIR, _parsed
    since = (today - datetime.timedelta(days=CARRY_DAYS)).isoformat()
    linked, seen = {}, set()
    paths = sorted([*(root / INBOX_DIR).glob('*.md')], key=lambda p: p.name, reverse=True)
    for path in paths:
        parsed = _parsed(path)
        if parsed is None:
            continue
        rel = path.relative_to(root).as_posix()
        for it in parsed['items']:
            target = LINK.search(it.get('match') or '')
            if not target or it['decision'] in ('folded', 'skipped') or (rel, it['id']) in done:
                continue
            day = str(it.get('said') or it.get('date') or parsed['created'] or '')[:10]
            key = fold(it['statement'])
            if day < since or key in seen:
                continue
            seen.add(key)
            state = {'accepted': 'accepted', 'fixed': 'accepted', 'unsure': 'unsure'}.get(it['decision'], 'waiting')
            linked.setdefault(fold(target.group(1).strip().rsplit('/', 1)[-1]), []).append(
                dict(day=day, kind=it.get('kind', ''), text=it['statement'], state=state, recap=rel, meeting=parsed['kind'] == 'meeting'))
    return linked


def _age(day, today):
    try:
        return (today - datetime.date.fromisoformat(day[:10])).days
    except (TypeError, ValueError):
        return None


def build(workspace, today=None):
    from .work import done_items
    today = today or datetime.date.today()
    iso = today.isoformat()
    source, root = _vault(workspace)
    if root is None:
        return dict(source_id=None, today=iso, efforts=[], timeline=[], tags=[])
    linked = _recap_items(root, done_items(workspace.state_dir), today)
    seen = set()
    efforts, timeline = [], []
    for rel, path in walk_markdown(root, extensions=tuple(source.extensions), max_bytes=float('inf'), exclude=tuple(source.exclude)):
        note = _read(path)
        if note is None:
            continue
        seen.add(path)
        front, body = note
        title = _text(front.get('title')) or path.stem
        if '{{' in title or '{{' in _text(front.get('created')):
            continue    # a template, not an effort
        open_, ticked, rows = read_body(body)
        items = sorted(linked.get(fold(path.stem), []), key=lambda x: x['day'], reverse=True)
        generated = okf.generated(front) or {}
        evidence = [(max((r['day'] for r in rows), default=''), 'log'), (_text(generated.get('at'))[:10], 'generated'),
                    (items[0]['day'] if items else '', 'recap'), (_text(front.get('created'))[:10], 'created')]
        for entry in okf.source_entries(front):
            m = DAY.search(entry['resource'] + ' ' + _text(entry.get('title')))
            if m:
                evidence.append((m.group(1), 'source'))
        evidence = [(d, kind) for d, kind in evidence if DAY.fullmatch(d) and d <= iso]
        activity, activity_from = max(evidence, default=('', ''))
        intensity, stage = okf.intensity(front), _text(front.get('stage'))
        review_by, stale = _text(front.get('review_by'))[:10], okf.stale_after(front)
        flags = []
        if stage == 'done' and open_:
            flags.append(dict(code='done_with_open', count=len(open_)))
        if review_by and DAY.fullmatch(review_by) and review_by < iso and stage != 'done':
            flags.append(dict(code='review_by_passed', day=review_by))
        if stale is not None and okf.is_stale(front):
            flags.append(dict(code='stale', day=stale.date().isoformat()))
        quiet = _age(activity, today) if activity else None
        if intensity == 'on' and stage != 'done' and quiet is not None and quiet > QUIET_DAYS:
            flags.append(dict(code='quiet', days=quiet))
        for r in rows:
            if r['day'] and (_age(r['day'], today) or 0) <= TIMELINE_DAYS:
                timeline.append(dict(r, path=rel, title=title))
        efforts.append(dict(
            path=rel, title=title, description=okf.description(front), intensity=intensity, stage=stage,
            stage_basis=_text(front.get('stage_basis')), next_action=_text(front.get('next_action')),
            waiting_on=_text(front.get('waiting_on')), review_required=front.get('review_required') is True,
            priority=_text(front.get('priority')), focus_week=_text(front.get('focus_week'))[:10], review_by=review_by,
            draft=okf.is_draft(front), created=_text(front.get('created'))[:10],
            tags=[t for t in (_text(t) for t in (front.get('tags') if isinstance(front.get('tags'), list) else [])) if t and fold(t) != 'effort'],
            checks=dict(open=len(open_), done=len(ticked), open_items=open_[:40], done_items=ticked[-8:]),
            hours=round(sum(r['hours'] for r in rows if r['hours'] is not None), 2), entries=len(rows),
            missing=sum(1 for r in rows if r['hours'] is None), rows=sorted(rows, key=lambda r: r['day'], reverse=True)[:40],
            activity=activity, activity_from=activity_from, carry=items[:20], flags=flags))
    for gone in [p for p, (_, note) in _notes.items() if note is not None and p not in seen]:
        del _notes[gone]    # an effort removed or renamed since
    timeline.sort(key=lambda r: (r['day'], r['title']), reverse=True)
    counted = {}
    for e in efforts:
        for t in e['tags']:
            counted[t] = counted.get(t, 0) + 1
    tags = sorted((t for t, n in counted.items() if n > 1), key=lambda t: (-counted[t], fold(t)))
    return dict(source_id=source.source_id, today=iso, efforts=efforts, timeline=timeline[:1500], tags=tags[:40])
