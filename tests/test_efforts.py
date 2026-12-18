"""Projects: the owner's effort notes on one page, read only, showing what the notes record.

Progress is counted (checklist boxes, time-log rows), latest activity comes from dated evidence in
the note, chat items join only through the link Carry wrote, and nothing is flagged for a field
a note simply does not have."""
import datetime
import os

from _support import HASHING, WorkspaceCase

from carry import efforts
from carry.config import RetrievalConfig, SourceConfig, Workspace
from carry.desktop import Bridge

TODAY = datetime.date(2026, 12, 18)


def note(front, body=''):
    return '---\n' + front.strip() + '\n---\n' + body


def recap(day, items, name='claude 0a1b2c3d'):
    lines = ['---', 'type: output', f'created: {day}', 'status: draft',
             'session: {"extractor": "claude:sonnet", "trigger": "end"}', '---', '', '# Session recap', '', '## New', '']
    for tag, text, match, decision in items:
        link = f' ↔ [[{match}]]' if match else ''
        mark = f' <!-- carry: {decision} {day} -->' if decision else ''
        lines += [f'- **{tag}:** {text}{link}{mark}', f'  > {text[:20]} *(exchange 1, owner, {day})*']
    return '\n'.join(lines) + '\n'


LOG = """
## Time spent

| Date | Done | Time spent |
|---|---|---|
| 2026-12-10 | Kickoff | ~1:30 |
| 2026-12-12 | Build (14:00-16:00 at the desk) | 2 h |
| 2026-12-14 | Review | ~45 min (09:10-09:55) |
| 2026-12-15 | Estimate only | 2-3 h |
| 2026-12-16 | Forgot | |
| **Total** | | **5 h** |

| Date | Meeting | Room |
|---|---|---|
| 2026-12-11 | Weekly | 4 h |
"""


class EffortsTest(WorkspaceCase):
    def setUp(self):
        super().setUp()
        self.vault = self.base / 'vault'
        for folder in ('notes', '+', 'x/Templates', 'workbench'):
            (self.vault / folder).mkdir(parents=True)
        (self.vault / '.carry').mkdir()
        (self.vault / '.carry' / 'vault.json').write_text('{"language": "English"}', encoding='utf-8')
        self.workspace = Workspace.create(
            self.base / 'state2', sources=[SourceConfig('notes', self.vault, writable=True, exclude=('x', 'workbench', '+'))],
            embedding=HASHING, retrieval=RetrievalConfig(top_k=6, auto_refresh=False))

    def write(self, rel, text):
        path = self.vault / rel
        path.write_text(text, encoding='utf-8')
        return path

    def build(self):
        return efforts.build(self.workspace, today=TODAY)

    def by_title(self, result=None):
        return {e['title']: e for e in (result or self.build())['efforts']}

    def test_only_effort_notes_outside_the_exclusions_and_templates(self):
        self.write('notes/Rapor teslimi.md', note('type: effort\nintensity: "on"\ncreated: 2026-12-01'))
        self.write('notes/Bir kavram.md', note('type: thing\ncreated: 2026-12-01'))
        self.write('workbench/Taslak iş.md', note('type: effort\nintensity: "on"'))
        self.write('x/Templates/Effort.md', note('type: effort\nintensity: ongoing\ncreated: {{date}}'))
        self.write('notes/{{title}}.md', note('type: effort\ncreated: 2026-12-01'))
        result = self.build()
        self.assertEqual([e['title'] for e in result['efforts']], ['Rapor teslimi'])
        self.assertEqual(result['source_id'], 'notes')
        self.assertEqual(result['efforts'][0]['path'], 'notes/Rapor teslimi.md')

    def test_fields_a_note_has_show_and_missing_ones_are_not_flagged(self):
        self.write('notes/Tam.md', note('''
type: effort
intensity: "on"
stage: blocked
stage_basis: "Müşteri A'nın yanıtı bekleniyor (2026-12-15)."
next_action: Taslağı gönder
waiting_on: Müşteri A onayı
review_required: true
priority: 1
focus_week: 2026-12-14
description: "Bir rapor işi."
status: draft
created: 2026-12-15
tags: [effort, work, musteri-a]
'''))
        self.write('notes/Yalın.md', note('type: effort\nintensity: ongoing\ncreated: 2026-12-15'))
        e = self.by_title()
        full, bare = e['Tam'], e['Yalın']
        self.assertEqual((full['stage'], full['next_action'], full['waiting_on'], full['priority'], full['focus_week']),
                         ('blocked', 'Taslağı gönder', 'Müşteri A onayı', '1', '2026-12-14'))
        self.assertTrue(full['review_required'] and full['draft'])
        self.assertEqual(full['description'], 'Bir rapor işi.')
        self.assertEqual(full['tags'], ['work', 'musteri-a'])
        self.assertEqual((bare['stage'], bare['next_action'], bare['waiting_on'], bare['flags']), ('', '', '', []))
        self.assertFalse(bare['review_required'])

    def test_an_unquoted_on_is_the_on_intensity(self):
        self.write('notes/Yaml.md', note('type: effort\nintensity: on\ncreated: 2026-12-15'))
        self.assertEqual(self.by_title()['Yaml']['intensity'], 'on')

    def test_checklist_boxes_are_counted(self):
        self.write('notes/Liste.md', note('type: effort\ncreated: 2026-12-01', '- [x] Bir\n- [X] İki\n  - [ ] İç madde\n* [ ] Üç\n- [] değil\n'))
        checks = self.by_title()['Liste']['checks']
        self.assertEqual((checks['done'], checks['open']), (2, 2))
        self.assertEqual(checks['open_items'], ['İç madde', 'Üç'])

    def test_a_time_log_is_read_by_its_header_and_only_the_leading_duration(self):
        self.write('notes/Kayıt.md', note('type: effort\nintensity: "on"\ncreated: 2026-12-01', LOG))
        e = self.by_title()['Kayıt']
        self.assertEqual([r['hours'] for r in e['rows']], [None, None, 0.75, 2.0, 1.5])
        self.assertEqual((e['hours'], e['entries'], e['missing']), (4.25, 5, 2))
        self.assertEqual(e['rows'][2]['text'], 'Review')
        result = self.build()
        self.assertEqual([r['day'] for r in result['timeline']], ['2026-12-16', '2026-12-15', '2026-12-14', '2026-12-12', '2026-12-10'])

    def test_only_a_date_and_a_duration_header_make_a_time_log(self):
        tables = """
| Date | Time | Event |
|---|---|---|
| 2026-12-10 | 14:30 | Call |

| Tarih | Saat | Konu |
|---|---|---|
| 2026-12-11 | 09:15 | Toplantı |

| Güncelleme | Süre | Not |
|---|---|---|
| 2026-12-12 | 3 sa | Bir |

| Date | Done before | Note |
|---|---|---|
| 2026-12-13 | 2 h | İki |

| Tarih | Harcanan süre | Yapılan |
|---|---|---|
| 2026-12-14 | 1 sa | Üç |
"""
        self.write('notes/Tablolar.md', note('type: effort\ncreated: 2026-12-01', tables))
        e = self.by_title()['Tablolar']
        self.assertEqual([(r['day'], r['hours']) for r in e['rows']], [('2026-12-14', 1.0)])

    def test_durations(self):
        for cell, expected in [('~2:00', 2), ('~1,5 sa', 1.5), ('0.25 h', .25), ('30 dk', .5), ('3 saat', 3), ('1 sa 30 dk', 1.5),
                               ('45 min', .75), ('2 hours', 2), ('**~23 sa**', 23), ('~4 saat (13:40-17:30; ~1,5 saat aktif)', 4),
                               ('1,5 sa etkin (koşu 1 sa 3 dk)', 1.5), ('~2-3h', None), ('', None), ('—', None), ('5 satır', None)]:
            self.assertEqual(efforts.hours(cell), expected, cell)

    def test_latest_activity_is_the_newest_dated_evidence_not_the_file_time(self):
        path = self.write('notes/Eski.md', note('''
type: effort
intensity: "on"
created: 2026-10-01
sources:
  - resource: "/sources/2026-10-20 — chat-raw (claude@mbp).md"
'''))
        os.utime(path, (TODAY.toordinal(), datetime.datetime(2026, 12, 18).timestamp()))
        e = self.by_title()['Eski']
        self.assertEqual((e['activity'], e['activity_from']), ('2026-10-20', 'source'))
        self.assertEqual(e['flags'], [dict(code='quiet', days=59)])
        self.write('notes/Eski.md', note('type: effort\nintensity: "on"\ncreated: 2026-10-01\ngenerated: { by: claude-code/m, at: 2026-12-17T10:00:00+03:00 }'))
        e = self.by_title()['Eski']
        self.assertEqual((e['activity'], e['activity_from'], e['flags']), ('2026-12-17', 'generated', []))

    def test_points_worth_a_look(self):
        self.write('notes/Bitti.md', note('type: effort\nintensity: sleeping\nstage: done\ncreated: 2026-12-01', '- [ ] Kalan\n'))
        self.write('notes/Gecikmiş.md', note('type: effort\nintensity: ongoing\nreview_by: 2026-12-01\nstale_after: 2026-12-10\ncreated: 2026-12-15'))
        e = self.by_title()
        self.assertEqual(e['Bitti']['flags'], [dict(code='done_with_open', count=1)])
        self.assertEqual(e['Gecikmiş']['flags'], [dict(code='review_by_passed', day='2026-12-01'), dict(code='stale', day='2026-12-10')])

    def test_chat_items_join_only_through_carrys_link(self):
        self.write('notes/Proje A.md', note('type: effort\nintensity: "on"\ncreated: 2026-11-01'))
        self.write('+/2026-12-16 — session claude 0a1b2c3d.md', recap('2026-12-16', [
            ('açık iş', 'Tabloyu gönder', 'Proje A', None),
            ('karar', 'Haftalık gönderilecek', 'Proje A', 'accepted'),
            ('açık iş', 'Reddedilen iş', 'Proje A', 'skipped'),
            ('açık iş', 'Proje A için benzer isim', None, None),
        ]))
        self.write('+/2026-09-01 — session claude 11111111.md', recap('2026-09-01', [('açık iş', 'Çok eski', 'Proje A', None)], name='claude 11111111'))
        e = self.by_title()['Proje A']
        self.assertEqual(sorted((c['text'], c['state']) for c in e['carry']), [('Haftalık gönderilecek', 'accepted'), ('Tabloyu gönder', 'waiting')])
        self.assertEqual(e['carry'][0]['recap'], '+/2026-12-16 — session claude 0a1b2c3d.md')
        self.assertEqual((e['activity'], e['activity_from']), ('2026-12-16', 'recap'))

    def test_an_edit_shows_on_the_next_build(self):
        path = self.write('notes/Canlı.md', note('type: effort\nintensity: "on"\nstage: active\ncreated: 2026-12-01', '- [ ] Bir\n'))
        self.assertEqual(self.by_title()['Canlı']['checks']['done'], 0)
        path.write_text(note('type: effort\nintensity: "on"\nstage: blocked\ncreated: 2026-12-01', '- [x] Bir\n- [ ] İki\n'), encoding='utf-8')
        os.utime(path, (1, 2))    # a different stamp even when the clock is coarse
        e = self.by_title()['Canlı']
        self.assertEqual((e['stage'], e['checks']['done'], e['checks']['open']), ('blocked', 1, 1))
        path.unlink()
        self.assertEqual(self.build()['efforts'], [])

    def test_tags_used_by_more_than_one_effort_are_offered_as_filters(self):
        self.write('notes/A.md', note('type: effort\ncreated: 2026-12-01\ntags: [effort, work, ölçüm]'))
        self.write('notes/B.md', note('type: effort\ncreated: 2026-12-01\ntags: [effort, work]'))
        self.assertEqual(self.build()['tags'], ['work'])

    def test_nothing_is_written(self):
        from _support import tree_digest
        self.write('notes/Rapor.md', note('type: effort\nintensity: "on"\ncreated: 2026-12-01', LOG))
        before = tree_digest(self.vault)
        self.build()
        self.assertEqual(tree_digest(self.vault), before)

    def test_the_app_asks_for_its_projects(self):
        self.write('notes/Rapor.md', note('type: effort\nintensity: "on"\ncreated: 2026-12-01'))
        result = Bridge().dispatch(dict(action='efforts', workspace=str(self.workspace.state_dir)))
        self.assertEqual([e['title'] for e in result['efforts']], ['Rapor'])
