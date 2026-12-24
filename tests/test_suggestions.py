"""Suggestions and jobs: Home offers work Carry can prepare, one Start runs the owner's assistant.

A card due tomorrow with accepted meeting items that point at it makes one suggestion. Start
records the run, returns at once and runs the assistant apart from the app; the draft shows only
after it was checked. Nothing here reaches a real assistant: a stand-in `claude` on PATH records
what it was given."""
import datetime
import json
import os
import stat
import sys
import time
import unittest
from unittest.mock import patch

from _support import HASHING, SRC, WorkspaceCase

from carry import index as index_module
from carry import jobs, suggestions, trello, work
from carry.config import RetrievalConfig, SourceConfig, Workspace
from carry.desktop import Bridge
from carry.errors import CarryError

SECRET = 'Kart #213 için gizli bütçe tablosu müşteriye gidecek'
STUB = r'''#!{python}
import json, os, sys, time
out = os.environ['STUB_DIR']
with open(os.path.join(out, 'calls'), 'a') as f:
    f.write('call\n')
with open(os.path.join(out, 'argv'), 'w') as f:
    f.write('\n'.join(sys.argv[1:]))
with open(os.path.join(out, 'pid'), 'w') as f:
    f.write(str(os.getpid()))
body = sys.stdin.read()
with open(os.path.join(out, 'stdin'), 'w') as f:
    f.write(body)
with open(os.path.join(out, 'cwd'), 'w') as f:
    f.write(os.getcwd() + '\n' + '\n'.join(os.listdir('.')))
mode = os.environ.get('STUB_MODE', 'ok')
if mode == 'sleep':
    time.sleep(60)
if mode == 'garbage':
    print('not json at all')
elif mode == 'is_error':
    print(json.dumps(dict(is_error=True, result='Not logged in')))
elif mode == 'unknown_ref':
    print(json.dumps(dict(result=json.dumps(dict(draft='Bitti [S9]', refs=['S9'])))))
elif mode == 'no_refs':
    print(json.dumps(dict(result=json.dumps(dict(draft='Her şey tamam', refs=[])))))
else:
    print(json.dumps(dict(result='```json\n' + json.dumps(dict(
        draft='Teslim yarın [S1]. Bir madde bitti, biri için tamamlandığı doğrulanamadı [S2].', refs=['S1', 'S2'])) + '\n```')))
'''


def due(days, hour=12):
    """A Trello due time `days` from today, at local `hour`, as Trello writes it (UTC)."""
    local = datetime.datetime.combine(datetime.date.today() + datetime.timedelta(days=days), datetime.time(hour)).astimezone()
    return local.astimezone(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%S.000Z')


def cards(days=1):
    return [
        dict(name='Rapor teslimi', board_id='b1', board='Müşteri A', list='Doing', due=due(days),
             url='https://trello.com/c/AbC123', touched='2026-10-18T10:00:00.000Z', number=213),
        dict(name='Rapor teslimi', board_id='b2', board='Müşteri B', list='Doing', due=due(days),
             url='https://trello.com/c/QqQ111', touched='2026-10-01T10:00:00.000Z', number=90),
        dict(name='Fikir', board_id='b1', board='Müşteri A', list='PARK', due=None,
             url='https://trello.com/c/ZzZ999', touched='2026-10-19T10:00:00.000Z', number=90),
    ]


def recap(day, items, kind='meeting'):
    run = dict(extractor='claude:sonnet', trigger='end', **(dict(kind='meeting') if kind == 'meeting' else {}))
    lines = ['---', 'type: output', f'created: {day}', 'status: draft', 'session: ' + json.dumps(run),
             'sources:', f'  - {{"resource": "/sources/carry/meet/{day} — toplanti.md", "title": "{day} — toplanti"}}',
             '---', '', '# Meeting', '', '## New', '']
    for tag, text, decision in items:
        mark = f' <!-- carry: {decision} {day} -->' if decision else ''
        lines += [f'- **{tag}:** {text}{mark}', f'  > {text[:20]} *(segment 1, owner, {day})*']
    return '\n'.join(lines) + '\n'


@unittest.skipIf(sys.platform == 'win32', 'the stand-in assistant is a script with a shebang')
class SuggestionCase(WorkspaceCase):
    def setUp(self):
        super().setUp()
        self.vault = self.base / 'vault'
        (self.vault / '+').mkdir(parents=True)
        (self.vault / '.carry').mkdir()
        (self.vault / '.carry' / 'vault.json').write_text('{"language": "Turkish"}', encoding='utf-8')
        (self.vault / '.mcp.json').write_text('{"mcpServers": {"carry": {}}}', encoding='utf-8')
        self.team = self.base / 'team'
        self.team.mkdir()
        self.workspace = Workspace.create(
            self.base / 'state2', sources=[SourceConfig('notes', self.vault, writable=True), SourceConfig('team', self.team, scope='team')],
            embedding=HASHING, retrieval=RetrievalConfig(top_k=6, auto_refresh=False))
        self.state = self.workspace.state_dir
        # The stand-in assistant, first on PATH, and where it leaves what it was given.
        self.bin, self.seen = self.base / 'bin', self.base / 'seen'
        self.bin.mkdir()
        self.seen.mkdir()
        stub = self.bin / 'claude'
        stub.write_text(STUB.format(python=sys.executable), encoding='utf-8')
        stub.chmod(stub.stat().st_mode | stat.S_IXUSR)
        self.mode('ok')
        self.board = dict(connected=True, error=None, cards=cards())
        for name in ('view', 'refresh'):
            patcher = patch.object(trello, name, side_effect=lambda *a, **k: dict(self.board))
            patcher.start()
            self.addCleanup(patcher.stop)
        self.bridge = Bridge()
        self.addCleanup(self.stop_everything)
        self.rel = self.meeting([('open item', SECRET, 'accepted'),
                                 ('open item', 'Kart #213 için ölçüm planı onaylanacak', 'accepted')])
        work.mark_done(self.workspace, [dict(digest=self.rel, item=work.digest.item_id('Kart #213 için ölçüm planı onaylanacak'))])

    def mode(self, mode):
        # The runner is another process: it gets this checkout's code and the stand-in's settings.
        env = patch.dict(os.environ, dict(PATH=str(self.bin) + os.pathsep + os.environ.get('PATH', ''),
                                          PYTHONPATH=str(SRC), STUB_DIR=str(self.seen), STUB_MODE=mode))
        env.start()
        self.addCleanup(env.stop)

    def stop_everything(self):
        for run_id, proc in list(self.bridge.jobs.items()):
            jobs.cancel(self.state, run_id, self.bridge.jobs)
            proc.wait(timeout=10)

    def meeting(self, items, day='2026-10-19', name='toplanti', kind='meeting'):
        path = self.vault / '+' / f'{day} — {name}.md'
        path.write_text(recap(day, items, kind), encoding='utf-8')
        return f'+/{path.name}'

    def call(self, action, bridge=None, **fields):
        return (bridge or self.bridge).dispatch(dict(action=action, workspace=str(self.state), **fields))

    def shown(self, **fields):
        return self.call('suggestions', **fields)['items']

    def start(self, suggestion=None):
        suggestion = suggestion or self.shown()[0]
        return self.call('job_start', suggestion=suggestion['id'], version=suggestion['version'])

    def wait(self, run_id, until=jobs.ENDED, seconds=20):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            state = self.call('job_status', run=run_id)
            if state['status'] in until:
                return state
            time.sleep(0.05)
        self.fail(f'run still {state["status"]}')

    def seen_text(self, name):
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline and not (self.seen / name).exists():
            time.sleep(0.05)
        return (self.seen / name).read_text(encoding='utf-8')


class SuggestionTest(SuggestionCase):
    def test_a_card_due_tomorrow_with_linked_meeting_items_makes_one_suggestion_with_its_reasons(self):
        shown = self.shown()
        self.assertEqual(len(shown), 1)
        s = shown[0]
        self.assertEqual((s['kind'], s['title'], s['due_in'], s['open'], s['done']), ('status_summary', 'Rapor teslimi', 1, 1, 1))
        self.assertEqual([(x['ref'], x['kind']) for x in s['sources']], [('S1', 'trello'), ('S2', 'meeting')])
        self.assertEqual(s['sources'][0]['url'], 'https://trello.com/c/AbC123')
        self.assertEqual(s['sources'][1]['path'], self.rel)
        self.assertIsNone(s['run'])
        self.assertNotIn('items', s)
        self.assertTrue(self.call('suggestions')['assistant']['available'])

    def test_nothing_is_suggested_without_a_near_due_date_or_a_linked_accepted_item(self):
        self.board = dict(connected=True, error=None, cards=cards(3))
        self.assertEqual(self.shown(), [])
        # A card already overdue gets no summary; its open item makes it a risk to look at instead.
        self.board = dict(connected=True, error=None, cards=cards(-1))
        self.assertEqual([(s['kind'], s['due_in']) for s in self.shown()], [('risk_review', -1)])
        self.board = dict(connected=True, error=None, cards=cards())
        self.meeting([('open item', 'Kart #213 için bekleyen madde', None), ('decision', 'Kart #213 kararı', 'accepted'),
                      ('open item', 'Karta bağlanmayan iş', 'accepted')])
        self.assertEqual(self.shown(), [])
        self.board = dict(connected=False)
        self.assertEqual(self.shown(), [])

    def test_an_item_counts_as_done_only_when_the_owner_marked_it(self):
        # The second item is not on Home any more; without the owner's mark it would not be "done".
        (self.state / work.DONE).unlink()
        s = suggestions.candidates(self.workspace)[0]
        self.assertEqual((s['open'], s['done']), (2, 0))
        self.assertEqual({it['state'] for it in s['items']}, {'open'})

    def test_cards_with_the_same_name_or_number_never_share_sources(self):
        # #90 is on two boards: the item names no single card, so it joins neither.
        self.meeting([('open item', 'Card #90 için sunum hazırlanacak', 'accepted'),
                      ('open item', 'https://trello.com/c/QqQ111 için teklif gidecek', 'accepted')], name='ikinci')
        by_url = {s['sources'][0]['url']: s for s in suggestions.candidates(self.workspace)}
        self.assertEqual(set(by_url), {'https://trello.com/c/AbC123', 'https://trello.com/c/QqQ111'})
        other = by_url['https://trello.com/c/QqQ111']
        self.assertEqual([it['statement'] for it in other['items']], ['https://trello.com/c/QqQ111 için teklif gidecek'])
        self.assertEqual(len(by_url['https://trello.com/c/AbC123']['items']), 2)
        self.assertNotEqual(other['id'], by_url['https://trello.com/c/AbC123']['id'])

    def test_a_team_note_about_the_card_is_not_a_source_and_the_owners_items_stay_out_of_it(self):
        (self.team / 'Ölçüm planı.md').write_text('---\ntype: note\nowner: İsmail\nstatus: to-review\n---\n# Ölçüm planı\nKart: https://trello.com/c/AbC123\n', encoding='utf-8')
        s = suggestions.candidates(self.workspace)[0]
        self.assertEqual({x['kind'] for x in s['sources']}, {'trello', 'meeting'})
        self.assertEqual({x.get('source_id') for x in s['sources'][1:]}, {'notes'})

    def test_at_most_three_are_shown_the_nearest_first(self):
        many = []
        for n in range(5):
            many.append(dict(name=f'İş {n}', board_id='b1', board='Müşteri A', list='Doing', due=due(n % 3, hour=10 + n),
                             url=f'https://trello.com/c/Card{n}', touched='', number=300 + n))
        self.board = dict(connected=True, error=None, cards=many)
        self.meeting([('open item', f'Kart #{300 + n} için madde', 'accepted') for n in range(5)], name='cok')
        shown = self.shown()
        self.assertEqual(len(shown), 3)
        self.assertEqual([s['due_in'] for s in shown], sorted(s['due_in'] for s in shown))
        self.assertEqual(shown[0]['due_in'], 0)

    def test_hidden_stays_away_across_restarts_until_the_sources_say_something_new(self):
        s = self.shown()[0]
        self.call('suggestion_hide', suggestion=s['id'], version=s['version'])
        self.assertEqual(self.shown(bridge=Bridge()), [])
        self.meeting([('open item', 'Kart #213 için yeni madde', 'accepted')], name='yeni', day='2026-10-20')
        again = self.shown(bridge=Bridge())
        self.assertEqual([x['id'] for x in again], [s['id']])
        self.assertNotEqual(again[0]['version'], s['version'])

    def test_snoozed_comes_back_the_next_day_and_not_before(self):
        s = self.shown()[0]
        self.assertEqual(self.call('suggestion_snooze', suggestion=s['id'])['items'], [])
        self.assertEqual(self.shown(bridge=Bridge()), [])
        tomorrow = datetime.date.today() + datetime.timedelta(days=1)
        self.board = dict(connected=True, error=None, cards=cards(2))  # still due within two days tomorrow
        self.assertEqual(len(suggestions.build(self.workspace, today=tomorrow)['items']), 1)


class KeptTest(SuggestionCase):
    def test_a_status_summary_keeps_the_id_and_version_it_had_before_other_kinds_existed(self):
        # Taken from the first version: what the owner hid or drafted then must still match.
        self.board = dict(connected=True, error=None, cards=[dict(
            name='Rapor teslimi', board_id='b1', board='Müşteri A', list='Doing', due='2026-10-21T09:00:00.000Z',
            url='https://trello.com/c/AbC123', touched='x', number=213)])
        s = suggestions.candidates(self.workspace, today=datetime.date(2026, 10, 20))[0]
        self.assertEqual((s['kind'], s['id'], s['version']), ('status_summary', 'b2750aab69864d42', 'b51ede45ca1d9d0c'))

    def test_a_run_kept_before_kinds_existed_runs_as_a_status_summary_and_an_unknown_kind_is_refused(self):
        s = suggestions.candidates(self.workspace)[0]
        old = dict(title=s['title'], language='Turkish', timeout=30, suggestion={}, sources=s['sources'],
                   prompt=suggestions._prompt(s, datetime.date.today(), suggestions._options(s, None)))
        run, _ = jobs.start(self.state, s, 'claude:sonnet', old)
        self.bridge.jobs[run['id']] = suggestions.spawn(self.workspace, run['id'])
        self.assertEqual(self.wait(run['id'])['status'], 'ready')
        self.assertIn('status summary', self.seen_text('argv'))
        self.assertNotIn('deliverable', json.loads(self.seen_text('stdin')))
        (self.seen / 'calls').unlink()
        run, _ = jobs.start(self.state, s, 'claude:sonnet', dict(old, kind='send_mail'))
        self.bridge.jobs[run['id']] = suggestions.spawn(self.workspace, run['id'])
        state = self.wait(run['id'])
        self.assertEqual((state['status'], state['error']), ('failed', 'job_kind_unknown'))
        self.assertFalse((self.seen / 'calls').exists())


    def test_a_status_summary_shaped_in_edit_is_asked_for_that_way(self):
        s = self.shown()[0]
        self.call('suggestion_edit', suggestion=s['id'], options=dict(format='bullets', length='medium', note='Müşteri diliyle', exclude=[]))
        self.wait(self.start(s)['id'])
        argv, body = self.seen_text('argv'), json.loads(self.seen_text('stdin'))
        self.assertIn('Follow "deliverable"', argv)
        self.assertNotIn('Müşteri diliyle', argv)
        self.assertEqual((body['deliverable'], body['owner_note']), (dict(format='bullets', length='medium'), 'Müşteri diliyle'))

    def test_a_due_time_is_read_in_this_macs_day(self):
        local = lambda days, hour, minute: datetime.datetime.combine(
            datetime.date.today() + datetime.timedelta(days=days), datetime.time(hour, minute)).astimezone().astimezone(
            datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%S.000Z')
        today = datetime.date.today()
        # Half past midnight tomorrow is tomorrow here, whatever day it still is in UTC.
        self.assertEqual([suggestions._due_in(local(1, 0, 30), today), suggestions._due_in(local(0, 23, 30), today),
                          suggestions._due_in(local(-1, 23, 59), today)], [1, 0, -1])


class JobTest(SuggestionCase):
    def test_one_click_runs_the_assistant_and_the_checked_draft_opens_from_the_card(self):
        s = self.shown()[0]
        run = self.start(s)
        self.assertTrue(run['created'])
        self.assertIn(run['status'], jobs.ACTIVE)
        state = self.wait(run['id'])
        self.assertEqual(state['status'], 'ready', state)
        self.assertEqual([e['kind'] for e in state['events']], ['queued', 'running', 'assistant_started', 'ready'])
        result = self.call('job_result', run=run['id'])
        self.assertIn('tamamlandığı doğrulanamadı', result['draft'])
        self.assertEqual([x['ref'] for x in result['sources']], ['S1', 'S2'])
        self.assertEqual(result['sources'][1]['path'], self.rel)
        card = self.shown()[0]
        self.assertEqual((card['id'], card['run']['status']), (s['id'], 'ready'))
        # The draft is ready; the work itself is still open, and nothing was written to the notes.
        with patch.object(work.profile, 'load', return_value=None):
            row = next(r for r in work.build(self.workspace)['items'] if r['title'] == 'Rapor teslimi')
        self.assertEqual(len(row['done']), 1)
        self.assertEqual(sorted(p.name for p in (self.vault / '+').iterdir()), [self.rel.split('/')[1]])

    def test_the_passages_go_through_standard_input_never_the_command_line_or_the_log(self):
        run = self.start()
        self.wait(run['id'])
        argv, body = self.seen_text('argv'), json.loads(self.seen_text('stdin'))
        self.assertNotIn('gizli', argv)
        self.assertNotIn('Rapor teslimi', argv)
        self.assertIn('--no-session-persistence', argv)
        self.assertIn('--strict-mcp-config', argv)
        self.assertEqual(argv.split('\n')[argv.split('\n').index('--tools') + 1], '')
        self.assertIn('Turkish', argv)
        self.assertEqual([it['state'] for it in body['items']], ['open', 'done'])
        self.assertEqual(body['items'][0]['statement'], SECRET)
        self.assertEqual(body['card']['name'], 'Rapor teslimi')
        self.assertNotIn('gizli', (self.state / suggestions.LOG).read_text(encoding='utf-8'))
        # An empty folder of its own, outside the notes.
        cwd = self.seen_text('cwd').split('\n')
        self.assertEqual(cwd[1:], [''] if len(cwd) > 1 else [])
        self.assertNotIn(str(self.vault.resolve()), os.path.realpath(cwd[0]))

    def test_a_second_click_opens_the_same_run_and_another_suggestion_waits(self):
        self.mode('sleep')
        self.meeting([('open item', 'https://trello.com/c/QqQ111 için teklif gidecek', 'accepted')], name='ikinci')
        first, second = self.shown()
        run = self.start(first)
        again = self.start(first)
        self.assertEqual((again['id'], again['created']), (run['id'], False))
        with self.assertRaisesRegex(CarryError, 'job_another_running'):
            self.start(second)
        self.seen_text('pid')
        self.assertEqual(self.seen_text('calls').count('call'), 1)
        # The rest of the app answers while the assistant works.
        with patch.object(work.profile, 'load', return_value=None):
            self.assertTrue(self.call('work')['items'])

    def test_stop_ends_the_assistant_too_and_the_run_stays_stopped(self):
        self.mode('sleep')
        run = self.start()
        pid = int(self.seen_text('pid'))
        self.wait(run['id'], until=('running',))
        state = self.call('job_cancel', run=run['id'])
        self.assertEqual(state['status'], 'stopped')
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                break
            time.sleep(0.05)
        else:
            self.fail('the assistant outlived the stop')
        time.sleep(0.3)
        self.assertEqual(self.call('job_status', run=run['id'])['status'], 'stopped')
        with self.assertRaisesRegex(CarryError, 'job_no_result'):
            self.call('job_result', run=run['id'])
        # Stopped is not started again by itself; the card offers Start again.
        self.assertEqual(self.shown()[0]['run']['status'], 'stopped')

    def test_a_bad_answer_a_failing_assistant_or_a_timeout_never_shows_as_a_result(self):
        for mode, error in (('garbage', 'reply_unparseable'), ('is_error', 'assistant_error: Not logged in'),
                            ('unknown_ref', 'reply_cites_unknown_source'), ('no_refs', 'reply_without_sources')):
            with self.subTest(mode=mode):
                self.mode(mode)
                state = self.wait(self.start()['id'])
                self.assertEqual((state['status'], state['error']), ('failed', error))
                with self.assertRaisesRegex(CarryError, 'job_no_result'):
                    self.call('job_result', run=state['id'])
        self.mode('sleep')
        with patch.object(suggestions, 'TIMEOUT', 1):
            state = self.wait(self.start()['id'])
        self.assertEqual((state['status'], state['error']), ('failed', 'assistant_timeout'))

    def test_a_run_cut_off_is_reported_and_never_started_again(self):
        s = suggestions.candidates(self.workspace)[0]
        run, _ = jobs.start(self.state, s, 'claude:sonnet', dict(title=s['title'], suggestion={}, sources=[]))
        jobs.move(self.state, run['id'], 'running', ('queued',), pid=2 ** 22 + 12345)
        state = self.call('job_status', run=run['id'], bridge=Bridge())
        self.assertEqual((state['status'], state['error']), ('interrupted', 'process_gone'))
        self.assertFalse((self.seen / 'calls').exists())
        self.assertEqual(self.shown()[0]['run']['status'], 'interrupted')

    def test_start_reads_the_sources_again_and_refuses_what_changed_or_is_gone(self):
        s = self.shown()[0]
        self.meeting([('open item', 'Kart #213 için yeni madde', 'accepted')], name='yeni', day='2026-10-20')
        with self.assertRaisesRegex(CarryError, 'suggestion_changed'):
            self.start(s)
        self.board = dict(connected=True, error='trello_unreachable', cards=cards())
        with self.assertRaisesRegex(CarryError, 'suggestion_source_unreachable'):
            self.start(self.shown()[0])
        self.board = dict(connected=True, error=None, cards=cards()[1:])
        with self.assertRaisesRegex(CarryError, 'suggestion_gone'):
            self.start(s)
        self.assertFalse((self.seen / 'calls').exists())
        self.assertEqual(jobs.latest(self.state), {})

    def test_without_a_connected_assistant_the_card_says_so_and_nothing_starts(self):
        (self.vault / '.mcp.json').unlink()
        self.assertEqual(self.call('suggestions')['assistant'], dict(available=False, reason='not_connected'))
        with self.assertRaisesRegex(CarryError, 'job_no_assistant'):
            self.start()
        self.assertEqual(jobs.latest(self.state), {})

    def test_closing_a_result_keeps_the_history_and_the_work(self):
        s = self.shown()[0]
        run = self.start(s)
        self.wait(run['id'])
        self.assertEqual(self.call('suggestion_hide', suggestion=s['id'], version=s['version'])['items'], [])
        self.assertEqual(self.call('job_status', run=run['id'], bridge=Bridge())['status'], 'ready')
        self.assertIn('doğrulanamadı', self.call('job_result', run=run['id'])['draft'])

    def test_a_draft_made_before_the_sources_changed_says_so_and_a_new_one_can_be_started(self):
        s = self.shown()[0]
        first = self.start(s)
        self.wait(first['id'])
        self.assertFalse(self.shown()[0]['outdated'])
        self.meeting([('open item', 'Kart #213 için yeni madde', 'accepted')], name='yeni', day='2026-10-20')
        card = self.shown()[0]
        self.assertEqual((card['run']['id'], card['run']['status'], card['outdated']), (first['id'], 'ready', True))
        again = self.start(card)
        self.assertNotEqual(again['id'], first['id'])
        self.wait(again['id'])
        card = self.shown()[0]
        self.assertEqual((card['run']['id'], card['outdated']), (again['id'], False))
        self.assertEqual(len(json.loads(self.seen_text('stdin'))['items']), 3)

    def test_the_job_history_is_not_in_the_search_index_and_survives_its_rebuild(self):
        run = self.start()
        self.wait(run['id'])
        self.assertNotEqual((self.state / jobs.DB).resolve(), self.workspace.db_path.resolve())
        index_module.build(self.workspace)
        self.workspace.db_path.unlink()
        index_module.build(self.workspace)
        self.assertEqual(self.call('job_status', run=run['id'], bridge=Bridge())['status'], 'ready')

    def test_a_run_whose_card_left_the_list_is_still_shown_with_its_draft(self):
        s = self.shown()[0]
        run = self.start(s)
        self.wait(run['id'])
        self.board = dict(connected=True, error=None, cards=[])
        shown = self.shown()
        self.assertEqual([(x['id'], x['gone'], x['run']['status']) for x in shown], [(s['id'], True, 'ready')])


if __name__ == '__main__':
    unittest.main()
