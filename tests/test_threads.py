"""Tasks: a started suggestion with its talk and its drafts.

The owner asks the assistant about a draft, has it rewritten over several turns, goes back to an
earlier version and finds everything again after the app was closed. Nothing here reaches a real
assistant; a stand-in answers, and what it was given is read back."""
import datetime
import json
import sqlite3
import time
import uuid
from unittest.mock import patch

from test_discovery import DiscoveryCase, day, effort

from carry import agent_runner, index as index_module, jobs, suggestions, threads, work
from carry.desktop import Bridge
from carry.errors import CarryError

FIRST = 'Merhaba,\n\nAtlas için fiyat onayını bekliyoruz.\n\nİkinci paragraf.\n\nKaynaklar: [S1], [S2]'


class ThreadCase(DiscoveryCase):
    def setUp(self):
        super().setUp()
        self.env(STUB_DRAFT=json.dumps(dict(draft=FIRST, refs=['S1', 'S2']), ensure_ascii=False))

    def open(self, suggestion=None):
        """Start a suggestion (Atlas by default) and return its task once the first draft is in."""
        if suggestion is None:
            self.atlas()
            suggestion = self.shown()[0]
        run = self.start(suggestion)
        self.wait(run['id'])
        return run['thread']

    def get(self, thread, bridge=None, **fields):
        return self.call('thread_get', bridge=bridge, thread=thread, **fields)

    def post(self, thread, text, version=None, client_id=None, wait=True):
        out = self.call('thread_send', thread=thread, text=text, client_id=client_id or uuid.uuid4().hex, version=version)
        if wait:
            self.wait(out['run']['id'])
        return out

    def turn(self, **reply):
        self.env(STUB_TURN=json.dumps(reply, ensure_ascii=False))

    def last_turn(self):
        return json.loads(self.seen_text('turn.stdin'))


class TaskTest(ThreadCase):
    def test_start_opens_a_task_whose_first_draft_is_v1_without_source_marks(self):
        self.atlas()
        s = self.shown()[0]
        run = self.start(s)
        self.assertTrue(run['thread'])
        self.assertEqual(self.start(s)['thread'], run['thread'])
        self.wait(run['id'])
        listed = self.call('thread_list')
        self.assertEqual([(t['id'], t['kind'], t['project'], t['state'], t['unread'], t['active_version']) for t in listed['threads']],
                         [(run['thread'], 'follow_up', 'Atlas', 'ready', True, 1)])
        task = self.get(run['thread'])
        self.assertEqual(task['versions'][0]['text'], 'Merhaba,\n\nAtlas için fiyat onayını bekliyoruz.\n\nİkinci paragraf.')
        self.assertEqual((task['versions'][0]['refs'], task['versions'][0]['origin']), (['S1', 'S2'], 'run'))
        self.assertEqual([(m['sender'], m['type'], m['version']) for m in task['messages']], [('assistant', 'revision', 1)])
        self.assertFalse(self.call('thread_list')['threads'][0]['unread'])
        # The passages the draft rests on open from the task, each under the ref it had.
        sources = {x['ref']: x for x in task['snapshots'][-1]['sources']}
        self.assertEqual([p['text'] for p in sources['S2']['passages']], ['Tedarikçiden fiyat onayı bekliyoruz'])
        self.assertEqual([(p['field'], p['text']) for p in sources['S1']['passages']], [('next_action', 'Teklif netleşince bütçeyi güncelle')])
        self.assertTrue(all(x['available'] for x in sources.values()))
        self.assertEqual([e['kind'] for e in task['timeline']], ['queued', 'running', 'assistant_started', 'version_run', 'ready'])
        # The card on Home leads to the task, and the old way to the draft still answers.
        self.assertEqual((self.shown()[0]['thread'], self.shown()[0]['drafted']), (run['thread'], True))
        self.assertIn('Kaynaklar', self.call('job_result', run=run['id'])['draft'])

    def test_a_question_is_answered_from_a_source_and_leaves_the_draft_alone(self):
        thread = self.open()
        self.post(thread, 'Fiyat onayının beklediğini hangi kaynaktan çıkardın?')
        task = self.get(thread)
        self.assertEqual([(m['sender'], m['type']) for m in task['messages']], [('assistant', 'revision'), ('owner', 'text'), ('assistant', 'answer')])
        self.assertEqual((task['messages'][-1]['refs'], task['messages'][-1]['version']), (['S2'], None))
        self.assertEqual(([v['number'] for v in task['versions']], task['active_version'], task['state']), ([1], 1, 'ready'))
        sent = self.last_turn()
        self.assertEqual((sent['message'], sent['document']['version'], sent['task']['kind']),
                         ('Fiyat onayının beklediğini hangi kaynaktan çıkardın?', 1, 'follow_up'))
        self.assertEqual([e['text'] for e in sent['evidence']], ['Tedarikçiden fiyat onayı bekliyoruz'])
        self.assertNotIn('deliverable', sent)

    def test_a_change_makes_a_new_version_the_old_one_stays_and_the_two_compare(self):
        thread = self.open()
        self.post(thread, 'Daha kısa ve samimi yaz, teslim tarihi ekleme')
        task = self.get(thread)
        self.assertEqual(([v['number'] for v in task['versions']], task['active_version']), ([1, 2], 2))
        self.assertEqual((task['versions'][1]['parent'], task['versions'][1]['text']), (1, 'Düzenlendi (Daha kısa ve samimi yaz, teslim tarihi ekleme)'))
        self.assertIn('Atlas için fiyat onayını', self.call('version_get', thread=thread, version=1)['text'])
        diff = self.call('version_compare', thread=thread, older=1, newer=2)
        self.assertLessEqual({'removed', 'added'}, {p['op'] for p in diff['parts']})
        self.assertEqual(''.join(p['text'] for p in diff['parts'] if p['op'] != 'added'), task['versions'][0]['text'])
        self.assertEqual(''.join(p['text'] for p in diff['parts'] if p['op'] != 'removed'), task['versions'][1]['text'])
        # The next message is about the version the owner picked, and says so to the assistant.
        self.post(thread, 'İkinci paragrafı çıkar', version=1)
        self.assertEqual(self.last_turn()['document'], dict(version=1, text=task['versions'][0]['text']))
        task = self.get(thread)
        self.assertEqual([(v['number'], v['parent']) for v in task['versions']], [(1, None), (2, 1), (3, 1)])
        self.assertEqual((task['active_version'], task['messages'][-2]['version']), (3, 1))

    def test_asking_about_an_older_draft_or_a_run_that_fails_leaves_the_current_one_current(self):
        thread = self.open()
        self.post(thread, 'Daha kısa yaz')
        self.post(thread, 'Bu sürüm hangi kaynağa dayanıyor?', version=1)
        self.assertEqual((self.last_turn()['document']['version'], self.get(thread)['active_version']), (1, 2))
        self.turn(type='tool_call', message='x')
        self.post(thread, 'İkinci paragrafı çıkar', version=1)
        task = self.get(thread)
        self.assertEqual((task['state'], task['active_version'], [v['number'] for v in task['versions']]), ('failed', 2, [1, 2]))
        self.env(STUB_MODE='sleep', STUB_TURN='')
        out = self.post(thread, 'İkinci paragrafı çıkar', version=1, wait=False)
        self.call('job_cancel', run=out['run']['id'])
        self.assertEqual(self.get(thread)['active_version'], 2)
        # The card on Home still leads to the task and its drafts, however the last run ended.
        card = self.shown()[0]
        self.assertEqual((card['thread'], card['drafted'], card['run']['status']), (thread, True, 'stopped'))

    def test_restoring_keeps_every_version_and_all_of_it_is_there_after_a_restart(self):
        thread = self.open()
        self.post(thread, 'Daha kısa yaz')
        self.post(thread, 'Hangi kaynak?')
        before = self.get(thread)
        after = self.call('version_restore', thread=thread, version=1)
        self.assertEqual([(v['number'], v['parent'], v['origin']) for v in after['versions']], [(1, None, 'run'), (2, 1, 'run'), (3, 1, 'restore')])
        self.assertEqual((after['active_version'], after['versions'][2]['text']), (3, before['versions'][0]['text']))
        self.assertEqual((after['messages'][-1]['sender'], after['messages'][-1]['type'], after['messages'][-1]['version']), ('carry', 'restored', 3))
        with self.assertRaisesRegex(CarryError, 'version_not_found'):
            self.call('version_restore', thread=thread, version=9)
        threads._migrated.clear()   # as after the app was closed and opened again
        again = self.get(thread, bridge=Bridge())
        self.assertEqual((again['versions'], again['messages'], again['snapshots'], again['state']),
                         (after['versions'], after['messages'], after['snapshots'], 'ready'))
        self.assertEqual(self.call('thread_list', bridge=Bridge())['threads'][0]['id'], thread)
        index_module.build(self.workspace)
        self.workspace.db_path.unlink()
        index_module.build(self.workspace)
        self.assertEqual(len(self.get(thread, bridge=Bridge())['versions']), 3)

    def test_the_owners_own_edit_is_a_version_too(self):
        thread = self.open()
        task = self.call('version_save', thread=thread, text='Merhaba, onay bekliyoruz.', version=1)
        self.assertEqual([(v['number'], v['origin'], v['by'], v['refs']) for v in task['versions']][1], (2, 'owner', 'owner', ['S1', 'S2']))
        self.assertEqual(len(self.call('version_save', thread=thread, text='Merhaba, onay bekliyoruz.', version=2)['versions']), 2)
        with self.assertRaisesRegex(CarryError, 'invalid_document'):
            self.call('version_save', thread=thread, text='  ', version=2)

    def test_asking_to_send_is_answered_in_the_task_and_the_rules_say_nothing_is_sent(self):
        thread = self.open()
        self.turn(type='answer', message='Hiçbir şey gönderilmedi; Carry yalnızca taslağı burada hazırlar.', refs=[])
        self.post(thread, 'Bunu gönder')
        task = self.get(thread)
        self.assertEqual((task['messages'][-1]['type'], len(task['versions'])), ('answer', 1))
        argv = self.seen_text('turn.argv')
        self.assertIn('nothing was sent', argv)
        self.assertEqual(argv.split('\n')[argv.split('\n').index('--tools') + 1], '')
        for flag in ('--strict-mcp-config', '--no-session-persistence', '--disable-slash-commands'):
            self.assertIn(flag, argv)
        self.assertFalse((self.state / work.DONE).exists())


class ReliabilityTest(ThreadCase):
    def test_the_same_message_sent_again_runs_once_and_a_second_one_waits_its_turn(self):
        thread = self.open()
        self.env(STUB_MODE='sleep')
        first = self.post(thread, 'Daha kısa yaz', client_id='c' * 16, wait=False)
        again = self.post(thread, 'Daha kısa yaz', client_id='c' * 16, wait=False)
        self.assertEqual((again['created'], again['run']['id'], again['message']['seq']), (False, first['run']['id'], first['message']['seq']))
        with self.assertRaisesRegex(CarryError, 'job_another_running'):
            self.post(thread, 'Bir de imza ekle', wait=False)
        task = self.get(thread)
        self.assertEqual([m['text'] for m in task['messages'] if m['sender'] == 'owner'], ['Daha kısa yaz'])
        self.assertIn(task['state'], jobs.ACTIVE)
        self.seen_text('turn.stdin')
        self.assertEqual(self.calls('turn'), 1)
        for bad, error in (('', 'message_empty'), ('   ', 'message_empty'), ('x' * 4001, 'message_too_long')):
            with self.assertRaisesRegex(CarryError, error):
                self.post(thread, bad, wait=False)
        with self.assertRaisesRegex(CarryError, 'message_id_required'):
            self.call('thread_send', thread=thread, text='Merhaba', client_id='')

    def test_a_stopped_follow_up_changes_nothing_and_is_not_started_again(self):
        thread = self.open()
        self.env(STUB_MODE='sleep')
        out = self.post(thread, 'Daha kısa yaz', wait=False)
        self.wait(out['run']['id'], until=('running',))
        self.seen_text('turn.stdin')
        self.assertEqual(self.call('job_cancel', run=out['run']['id'])['status'], 'stopped')
        # An answer that comes after the stop is not kept.
        self.assertFalse(threads.complete(self.state, out['run']['id'], dict(type='revision', message='geç', document='Geç gelen', refs=['S1'])))
        task = self.get(thread, bridge=Bridge())
        self.assertEqual((task['state'], [v['number'] for v in task['versions']], task['active_version']), ('stopped', [1], 1))
        self.assertEqual(self.calls('turn'), 1)

    def test_an_answer_that_does_not_hold_fails_the_run_and_v1_stays(self):
        thread = self.open()
        cases = dict(
            reply_unparseable='yanıt değil',
            reply_unknown_type=dict(type='tool_call', message='x'),
            reply_cites_unknown_source=dict(type='answer', message='Şuradan [S9].', refs=['S9']),
            reply_wrong_version=dict(type='revision', message='x', base_version=7, document='Yeni metin', refs=['S1']),
            reply_has_unknown_figure=dict(type='revision', message='x', base_version=1, document='Teklif 45000 TL', refs=['S1']),
            reply_without_sources=dict(type='revision', message='x', base_version=1, document='Yeni metin', refs=[]),
            reply_without_draft=dict(type='revision', message='x', base_version=1, document='', refs=['S1']),
            reply_without_message=dict(type='answer', message='', refs=[]))
        for error, reply in cases.items():
            with self.subTest(error):
                self.env(STUB_TURN=reply if isinstance(reply, str) else json.dumps(reply, ensure_ascii=False))
                out = self.post(thread, 'Daha kısa yaz')
                state = self.call('job_status', run=out['run']['id'])
                self.assertEqual((state['status'], state['error']), ('failed', error))
                task = self.get(thread)
                self.assertEqual((task['state'], [v['number'] for v in task['versions']], task['active_version']), ('failed', [1], 1))
        # A figure the owner gave in the talk may be used; it is theirs, not a note's.
        self.turn(type='revision', message='Ekledim.', base_version=1, document='Teklif 45000 TL', refs=['S1'])
        self.post(thread, 'Teklifin 45000 TL olduğunu ekle')
        self.assertEqual(self.get(thread)['active_version'], 2)

    def test_a_timeout_and_a_run_cut_off_show_as_they_are(self):
        thread = self.open()
        self.env(STUB_MODE='sleep')
        with patch.object(suggestions, 'TIMEOUT', 1):
            out = self.post(thread, 'Daha kısa yaz')
        self.assertEqual(self.call('job_status', run=out['run']['id'])['error'], 'assistant_timeout')
        self.env(STUB_MODE='ok')
        sent = threads.send(self.state, thread, 'Yine dene', uuid.uuid4().hex, None, 'claude:sonnet', 'Turkish', 30, None)
        jobs.move(self.state, sent['run']['id'], 'running', ('queued',), pid=2 ** 22 + 4321)
        task = self.get(thread, bridge=Bridge())
        self.assertEqual((task['state'], task['run']['error'], task['active_version']), ('interrupted', 'process_gone', 1))
        self.assertEqual(self.calls('turn'), 1)   # the one that timed out; nothing started by itself

    def test_a_rewrite_of_a_draft_that_is_no_longer_current_does_not_replace_it(self):
        thread = self.open()
        sent = threads.send(self.state, thread, 'Daha kısa yaz', uuid.uuid4().hex, None, 'claude:sonnet', 'Turkish', 30, None)
        jobs.move(self.state, sent['run']['id'], 'running', ('queued',), pid=1)
        threads.save(self.state, thread, 'Benim düzenlediğim metin', 1)   # while the assistant works
        self.assertTrue(threads.complete(self.state, sent['run']['id'], dict(type='revision', message='Kısalttım.', document='Kısa metin', refs=['S1'])))
        task = self.get(thread)
        self.assertEqual([(v['number'], v['parent'], v['text']) for v in task['versions']],
                         [(1, None, task['versions'][0]['text']), (2, 1, 'Benim düzenlediğim metin'), (3, 1, 'Kısa metin')])
        self.assertEqual(task['active_version'], 2)

    def test_a_question_of_the_assistants_waits_for_the_owner_without_holding_the_slot(self):
        thread = self.open()
        self.turn(type='question', message='Resmi mi samimi mi olsun?', options=['Resmi', 'Samimi'])
        self.post(thread, 'Tonu düzelt')
        listed = self.call('thread_list')
        self.assertEqual((listed['waiting'], listed['threads'][0]['state']), (1, 'needs_reply'))
        task = self.get(thread)
        self.assertEqual((task['messages'][-1]['type'], task['messages'][-1]['options'], len(task['versions'])), ('question', ['Resmi', 'Samimi'], 1))
        self.assertEqual([t['id'] for t in self.call('thread_list', show='needs_reply')['threads']], [thread])
        # The assistant is free meanwhile: another task starts.
        self.write('notes/Borealis.md', effort('waiting_on: "Ajansın görselleri"'))
        self.env(STUB_DRAFT='')
        other = self.open(next(s for s in self.shown() if s['project'] == 'Borealis'))
        self.assertEqual([t['id'] for t in self.call('thread_list')['threads']], [thread, other])
        self.turn(type='revision', message='Samimi yaptım.', base_version=1, document='Selam, onay bekliyoruz.', refs=['S1'])
        self.post(thread, 'Samimi')
        self.assertEqual((self.get(thread)['state'], self.call('thread_list')['waiting']), ('ready', 0))


class BoundaryTest(ThreadCase):
    def test_two_tasks_with_the_same_name_keep_their_talk_and_sources_apart(self):
        self.write('notes/musteri-a/Rapor.md', effort('waiting_on: "A müşterisinin onayı"'))
        self.write('notes/musteri-b/Rapor.md', effort('waiting_on: "B müşterisinin bütçesi"'))
        self.env(STUB_DRAFT='')
        first, second = sorted(self.shown(), key=lambda s: s['sources'][0]['path'])
        self.assertEqual((first['project'], second['project']), ('Rapor', 'Rapor'))
        a, b = self.open(first), self.open(second)
        self.assertNotEqual(a, b)
        self.post(a, 'A için yalnız bunu sor: onay ne zaman gelir?')
        sent = self.seen_text('turn.stdin')
        self.assertIn('A müşterisinin onayı', sent)
        self.assertNotIn('B müşterisinin', sent)
        self.assertEqual(len(self.get(b)['messages']), 1)
        self.post(b, 'Daha kısa yaz')
        self.assertNotIn('A için yalnız', self.seen_text('turn.stdin'))
        self.assertEqual([t['title'] for t in self.call('thread_list', query='rapor')['threads']], ['Rapor', 'Rapor'])

    def test_what_the_owner_writes_stays_out_of_the_command_line_the_log_and_the_events(self):
        thread = self.open()
        self.post(thread, 'Gizli not: bütçe tavanını yazma?')
        self.assertNotIn('Gizli', self.seen_text('turn.argv'))
        self.assertNotIn('Gizli', (self.state / suggestions.LOG).read_text(encoding='utf-8'))
        with jobs.closing(sqlite3.connect(self.state / jobs.DB)) as db:
            kept = ' '.join(str(v) for row in db.execute('SELECT kind, detail FROM events') for v in row)
            requests = ' '.join(r[0] for r in db.execute("SELECT request FROM runs WHERE request LIKE '%turn%'"))
        self.assertNotIn('Gizli', kept + requests)
        self.assertEqual(self.last_turn()['message'], 'Gizli not: bütçe tavanını yazma?')

    def test_older_talk_is_left_out_first_and_the_message_the_draft_and_the_passages_never_are(self):
        thread = self.open()
        with jobs.closing(threads._db(self.state)) as db:
            for n in range(40):
                threads._say(db, thread, 'owner' if n % 2 else 'assistant', 'text', f'Eski mesaj {n} ' + 'x' * 400, time.time())
        self.post(thread, 'Son isteğim: daha kısa yaz')
        sent = self.last_turn()
        self.assertLessEqual(len(sent['conversation']), threads.TALK)
        self.assertLessEqual(sum(len(m['text']) for m in sent['conversation']), threads.TALK_CHARS)
        self.assertEqual(sent['conversation'][-1]['text'][:13], 'Eski mesaj 39')
        self.assertEqual((sent['message'], sent['document']['version'], len(sent['evidence'])), ('Son isteğim: daha kısa yaz', 1, 1))
        with patch.object(threads, 'BUDGET', 200):
            with self.assertRaisesRegex(CarryError, 'turn_too_large'):
                threads.turn(self.state, self.get(thread)['run']['id'])

    def test_a_source_taken_away_is_not_carried_into_the_next_turn(self):
        thread = self.open()
        rel = self.get(thread)['snapshots'][-1]['sources'][1]['path']
        (self.vault / rel).unlink()
        task = self.get(thread)
        self.assertEqual([(s['ref'], s['available']) for s in task['snapshots'][-1]['sources']], [('S1', True), ('S2', False)])
        self.post(thread, 'Hangi kaynak?')
        sent = self.last_turn()
        self.assertEqual(([s['ref'] for s in sent['sources']], sent['evidence']), (['S1'], []))
        (self.vault / 'notes/Atlas.md').unlink()
        with self.assertRaisesRegex(CarryError, 'thread_no_sources'):
            self.post(thread, 'Daha kısa yaz', wait=False)
        self.assertEqual(len([m for m in self.get(thread)['messages'] if m['sender'] == 'owner']), 1)

    def test_sources_that_changed_are_shown_and_taken_only_when_the_owner_asks(self):
        thread = self.open()
        self.post(thread, 'Hangi kaynak?')
        self.assertFalse(self.get(thread)['sources_changed'])
        self.meeting('Atlas ek', [('açık iş', 'Tedarikçiden revize teklif de bekleniyor', 'Atlas', 'Ben', 'accepted')], when=day(0))
        task = self.get(thread)
        self.assertEqual((task['sources_changed'], len(task['snapshots'])), (True, 1))
        task = self.call('thread_recheck', thread=thread)
        self.assertEqual((task['sources_changed'], len(task['snapshots']), task['messages'][-1]['type']), (False, 2, 'sources_updated'))
        self.assertEqual([s['ref'] for s in task['snapshots'][1]['sources']], ['S1', 'S2', 'S3'])
        # What was answered before keeps pointing at the sources it was answered from.
        answer = next(m for m in task['messages'] if m['type'] == 'answer')
        self.assertEqual((answer['snapshot'], answer['refs']), (task['snapshots'][0]['id'], ['S2']))
        self.post(thread, 'Yeni maddeyi de ekle')
        self.assertEqual(len(self.last_turn()['evidence']), 2)
        # When nothing asks for the task any more it says so, and its drafts stay.
        self.meeting('Atlas onay', [('olgu', 'Fiyat onayı ve revize teklif geldi', 'Atlas', 'Ben', 'accepted')], when=day(0))
        task = self.get(thread)
        self.assertEqual((task['sources_gone'], len(task['versions'])), (True, 2))
        with self.assertRaisesRegex(CarryError, 'suggestion_gone'):
            self.call('thread_recheck', thread=thread)

    def test_archive_hides_the_task_only_and_comes_back(self):
        thread = self.open()
        self.env(STUB_MODE='sleep')
        out = self.post(thread, 'Daha kısa yaz', wait=False)
        with self.assertRaisesRegex(CarryError, 'thread_running'):
            self.call('thread_archive', thread=thread, archived=True)
        self.call('job_cancel', run=out['run']['id'])
        self.assertTrue(self.call('thread_archive', thread=thread, archived=True)['archived'])
        self.assertEqual(self.call('thread_list')['threads'], [])
        self.assertEqual([t['id'] for t in self.call('thread_list', show='archived')['threads']], [thread])
        # The work it was for is not closed, and Home does not offer it again as if it were new.
        self.assertFalse((self.state / work.DONE).exists())
        self.assertEqual(self.shown(), [])
        self.assertFalse(self.call('thread_archive', thread=thread, archived=False)['archived'])
        self.assertEqual(len(self.call('thread_list')['threads']), 1)
        with self.assertRaisesRegex(CarryError, 'invalid_thread_filter'):
            self.call('thread_list', show='everything')
        with self.assertRaisesRegex(CarryError, 'thread_not_found'):
            self.get('nope')

    def test_lists_and_talk_come_a_page_at_a_time(self):
        thread = self.open()
        for text in ('Bir?', 'İki?', 'Üç?'):
            self.post(thread, text)
        page = self.get(thread, limit=2)
        self.assertEqual(([m['seq'] for m in page['messages']], page['more']), ([6, 7], True))
        older = self.get(thread, limit=4, before=6)
        self.assertEqual(([m['seq'] for m in older['messages']], older['more']), ([2, 3, 4, 5], True))
        self.write('notes/Borealis.md', effort('waiting_on: "Ajansın görselleri"'))
        self.env(STUB_DRAFT='')
        self.open(next(s for s in self.shown() if s['project'] == 'Borealis'))
        first = self.call('thread_list', limit=1)
        self.assertEqual((len(first['threads']), first['total'], first['next']), (1, 2, 1))
        self.assertEqual(self.call('thread_list', limit=1, offset=1)['next'], None)
        self.assertEqual([t['project'] for t in self.call('thread_list', query='bore')['threads']], ['Borealis'])
        self.assertEqual(len(self.call('thread_list', show='ready')['threads']), 2)
        self.assertEqual(self.call('thread_list', show='running')['threads'], [])


class KindsAndHistoryTest(ThreadCase):
    def test_every_kind_gets_a_first_draft_and_a_follow_up(self):
        self.env(STUB_DRAFT='')
        self.write('notes/Atlas.md', effort('next_action: "Bütçeyi güncelle"'))
        self.write('notes/Borealis.md', effort(f'review_by: {day(-2)}', '- [ ] Sözleşme imzası\n'))
        self.write('notes/Ceres.md', effort(''))
        self.write('notes/Delta.md', effort(''))
        self.meeting('hepsi', [('açık iş', 'Tedarikçiden fiyat onayı bekliyoruz', 'Atlas', 'Ben', 'accepted'),
                               ('karar', "Lansman 12 Ocak'ta yapılacak", 'Ceres', 'Ben', 'accepted'),
                               ('açık iş', 'Sunumu cuma günü ben hazırlayacağım', 'Delta', 'Ben', 'accepted'),
                               ('açık iş', 'Kart #213 için ölçüm tablosu hazırlanacak', None, 'Ben', 'accepted')], when=day(-3))
        self.meeting('sonra', [('karar', "Lansman 19 Ocak'ta yapılacak", 'Ceres', 'Karşı taraf', 'accepted')])
        due = datetime.datetime.combine(datetime.date.today() + datetime.timedelta(days=1), datetime.time(12)).astimezone().astimezone(datetime.timezone.utc)
        self.board = dict(connected=True, error=None, cards=[dict(name='Rapor teslimi', board_id='b1', board='Müşteri A', list='Doing',
                          due=due.strftime('%Y-%m-%dT%H:%M:%S.000Z'), url='https://trello.com/c/AbC123', touched='x', number=213)])
        made = {s['kind']: s for s in suggestions.candidates(self.workspace)}
        self.assertEqual(set(made), {'status_summary', 'follow_up', 'commitment', 'decision_compare', 'risk_review'})
        for kind, s in made.items():
            with self.subTest(kind):
                run = self.start(s)
                self.assertEqual(self.wait(run['id'])['status'], 'ready')
                self.post(run['thread'], 'Daha kısa yaz')
                task = self.get(run['thread'])
                self.assertEqual((task['kind'], [v['number'] for v in task['versions']], task['state']), (kind, [1, 2], 'ready'))
                self.assertEqual(self.last_turn()['task']['kind'], kind)
                # A message to send carries no source marks; every other kind keeps its own.
                self.assertEqual('[S1]' in task['versions'][0]['text'], kind != 'follow_up')
                self.assertIn('put no source ref' if kind == 'follow_up' else 'Keep a source ref', self.seen_text('turn.argv'))

    def test_runs_kept_before_tasks_existed_become_tasks_once_and_a_removed_one_stays_archived(self):
        self.atlas()
        self.write('notes/Borealis.md', effort('waiting_on: "Ajansın görselleri"'))
        old = {}
        for s in suggestions.candidates(self.workspace):
            options = suggestions._options(s, None)
            request = dict(kind=s['kind'], title=s['project'], language='Turkish', timeout=30, suggestion=suggestions._card(s),
                           sources=s['sources'], options=options, prompt=suggestions._prompt(s, datetime.date.today(), options))
            run, _ = jobs.start(self.state, s, 'claude:sonnet', request)   # as the earlier version recorded a run
            jobs.move(self.state, run['id'], 'running', ('queued',), pid=1)
            jobs.finish(self.state, run['id'], f'{s["project"]} taslağı\n\nKaynaklar: [S1]', ['S1'])
            old[s['project']] = (s, run)
        jobs.hide(self.state, old['Borealis'][0]['id'], old['Borealis'][0]['version'])   # removed from Home back then
        with jobs.closing(sqlite3.connect(self.state / jobs.DB)) as db:
            self.assertEqual(db.execute("SELECT name FROM sqlite_master WHERE name = 'threads'").fetchall(), [])
        threads._migrated.clear()
        listed = self.call('thread_list')
        self.assertEqual([(t['project'], t['state'], t['active_version'], t['unread']) for t in listed['threads']], [('Atlas', 'ready', 1, False)])
        self.assertEqual([t['project'] for t in self.call('thread_list', show='archived')['threads']], ['Borealis'])
        task = self.get(listed['threads'][0]['id'])
        self.assertEqual((task['versions'][0]['text'], task['versions'][0]['refs'], len(task['snapshots'][0]['sources'])), ('Atlas taslağı', ['S1'], 2))
        self.assertEqual(self.call('job_result', run=old['Atlas'][1]['id'])['draft'], 'Atlas taslağı\n\nKaynaklar: [S1]')
        self.assertEqual(self.shown(), [dict(self.shown()[0])])
        self.assertEqual([s['project'] for s in self.shown()], ['Atlas'])   # the removed one is not brought back
        threads._migrated.clear()
        self.assertEqual(self.call('thread_list')['total'], 1)   # running the move again adds nothing
        self.post(task['id'], 'Daha kısa yaz')
        self.assertEqual(self.get(task['id'])['active_version'], 2)

    def test_the_checks_on_a_follow_up_answer(self):
        ok = agent_runner.check_turn
        self.assertEqual(ok('{"type": "answer", "message": "Evet [S1].", "refs": []}', ['S1'], 'follow_up', 1, '')[0],
                         dict(type='answer', message='Evet [S1].', refs=['S1']))
        # A message draft loses the source marks the assistant left in it; they stay known as refs.
        reply, _ = ok(json.dumps(dict(type='revision', message='ok', base_version=1, document='Merhaba [S1].\n\nKaynaklar: [S1]')), ['S1'], 'follow_up', 1, '')
        self.assertEqual((reply['document'], reply['refs']), ('Merhaba.', ['S1']))
        reply, _ = ok(json.dumps(dict(type='revision', message='ok', document='Durum açık [S1].', refs=['S1'])), ['S1'], 'risk_review', 1, '')
        self.assertEqual(reply['document'], 'Durum açık [S1].')
        # A "rewrite" that changes nothing is an answer, not a version.
        self.assertEqual(ok(json.dumps(dict(type='revision', message='Aynı.', document='Aynı metin', refs=['S1'])), ['S1'], 'follow_up', 1, '', 'Aynı metin')[0]['type'], 'answer')
        # A note on what was changed may count words; the draft itself may hold no figure of its own.
        self.assertEqual(ok(json.dumps(dict(type='revision', message='Metni 40 kelimeye indirdim.', document='Kısa metin', refs=['S1'])), ['S1'], 'follow_up', 1, '')[0]['type'], 'revision')
        self.assertEqual(ok(json.dumps(dict(type='revision', message='ok', document='Teslim 40 gün sonra', refs=['S1'])), ['S1'], 'follow_up', 1, ''), (None, 'reply_has_unknown_figure'))
        self.assertEqual(ok('{"type": "question", "message": "Hangisi?", "options": ["A", 3, "B", "C", "D", "E"]}', [], 'follow_up', 1, '')[0]['options'], ['A', 'B', 'C', 'D'])
