"""Original inbox identity, no-replay and exact consumption tests; no live writes."""
from datetime import datetime, timezone
import copy
import hashlib
import json
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest
import uuid
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'tools'))
import cli_native_inbox as inbox
import cli_native_receipts as receipts


class InboxTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.home = self.root / 'home'
        (self.home / 'sessions').mkdir(parents=True)
        (self.home / 'projects').mkdir()
        self.thread, self.command = str(uuid.uuid4()), str(uuid.uuid4())
        self.path = self.home / 'projects' / (self.thread + '.jsonl')
        self.path.write_text(json.dumps(dict(type='system', sessionId=self.thread, cwd=str(self.root))) + '\n', encoding='utf-8')
        self.proc = Mock()
        self.proc.pid = 123
        self.proc.name.return_value = 'claude.exe'
        self.proc.create_time.return_value = 1000
        self.proc.exe.return_value = str(self.root / 'claude.exe')
        self.proc.environ.return_value = {'CLAUDE_CONFIG_DIR': str(self.home)}
        self.proc.cwd.return_value = str(self.root)
        self.row = dict(pid=123, procStart='1234567890', sessionId=self.thread, cwd=str(self.root), peerProtocol=1,
                        kind='interactive', entrypoint='cli', messagingSocketPath='\\\\.\\pipe\\LOCAL\\cc-msg-' + 'a' * 32)
        self.registry = self.home / 'sessions/123.json'
        self.registry.write_text(json.dumps(self.row), encoding='utf-8')
        key = '123.' + hashlib.sha256(self.row['messagingSocketPath'].lower().encode()).hexdigest() + '.key'
        (self.home / 'sessions' / key).write_text(json.dumps(dict(procStart='1234567890', peerToken='fixture-only')), encoding='utf-8')
        self.target = dict(pid=123, processStartedAt='1970-01-01T00:16:40.000Z', executable=self.proc.exe(), configHome=str(self.home),
                           threadId=self.thread, cwd=str(self.root), processCwd=str(self.root), path=str(self.path), commandId=self.command)
        with receipts.write_connection(self.root / 'remoteai.sqlite') as db:
            db.execute('CREATE TABLE commands(command_id TEXT PRIMARY KEY,status TEXT,result_json TEXT)')
        self.addCleanup(patch.stopall)
        patch.object(inbox.psutil, 'Process', return_value=self.proc).start()
        self.start = patch.object(inbox, 'process_start', return_value='1234567890').start()
        patch.object(receipts, 'data_root', return_value=self.root).start()
        self.k = Mock()
        self.k.CreateFileW.return_value = 456
        def owner(handle, pointer):
            pointer._obj.value = 123
            return True
        self.k.GetNamedPipeServerProcessId.side_effect = owner
        def write(handle, raw, size, pointer, _):
            pointer._obj.value = size
            return True
        self.k.WriteFile.side_effect = write
        patch.object(inbox, 'kernel', return_value=self.k).start()

    def test_exact_original_one_write_preserves_native_gate_and_durable_no_replay(self):
        result = inbox.send(self.target, 'follow up')
        self.assertEqual(result['delivery'], 'native-inbox-dispatched')
        self.assertEqual(result['nativeQueueItemId'], self.command)
        self.assertNotEqual(result['nativeReceipt']['delivery'], 'conversation-consumed')
        wire = self.k.WriteFile.call_args.args[1].splitlines()
        frame = json.loads(wire[1])
        self.assertEqual(frame['session_id'], self.thread)
        self.assertEqual(frame['msg_id'], self.command)
        self.assertIn('from-mode="prompting"', frame['message']['content'])
        self.assertNotIn('bypass', frame['message']['content'])
        with self.assertRaises(FileExistsError): inbox.send(self.target, 'follow up')
        self.assertEqual(self.k.WriteFile.call_count, 1)
        self.assertEqual(self.k.CloseHandle.call_count, 2)

    def test_reused_pid_uuid_home_and_cwd_fail_before_connect(self):
        for key, value in [('threadId', str(uuid.uuid4())), ('configHome', str(self.root / 'wrong')),
                           ('cwd', str(self.root / 'wrong')), ('processStartedAt', '1970-01-01T00:16:41.000Z')]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                inbox.send({**self.target, key:value}, 'no send')
        self.start.return_value = 'reused'
        with self.assertRaises(ValueError): inbox.send(self.target, 'no send')
        self.k.CreateFileW.assert_not_called()

    def test_pipe_wrong_owner_and_changed_identity_never_write(self):
        self.k.GetNamedPipeServerProcessId.side_effect = None
        self.k.GetNamedPipeServerProcessId.return_value = False
        with self.assertRaises(ValueError): inbox.send(self.target, 'no send')
        self.k.WriteFile.assert_not_called()
        self.k.CloseHandle.assert_called_once()

    def test_recheck_catches_switch_after_connection(self):
        def connect(*args):
            self.registry.write_text(json.dumps({**self.row, 'sessionId':str(uuid.uuid4())}), encoding='utf-8')
            return 456
        self.k.CreateFileW.side_effect = connect
        with self.assertRaises(ValueError): inbox.send(self.target, 'no send')
        self.k.WriteFile.assert_not_called()

    def test_partial_write_stays_unknown_and_cannot_replay(self):
        self.k.WriteFile.side_effect = lambda *args: False
        self.assertEqual(inbox.send(self.target, 'uncertain')['code'], 'CLI_SEND_DELIVERY_UNKNOWN')
        with self.assertRaises(FileExistsError): inbox.send(self.target, 'uncertain')
        self.assertEqual(self.k.WriteFile.call_count, 1)

    def test_pending_and_same_text_separate_commands_require_exact_native_origin(self):
        first = inbox.send(self.target, 'same text')
        other = str(uuid.uuid4())
        second = inbox.send({**self.target, 'commandId':other}, 'same text')
        for result in (first, second):
            cid = result['nativeQueueItemId']
            with receipts.write_connection(self.root / 'remoteai.sqlite') as db:
                outcome = dict(ok=True, result=dict(result, commandId=cid, sessionId='observed'))
                db.execute('INSERT INTO commands VALUES(?,?,?)', (cid, 'COMPLETED', receipts.canonical(outcome)))
        def event(cid):
            return dict(type='user', sessionId=self.thread, uuid=str(uuid.uuid4()), timestamp=datetime.now(timezone.utc).isoformat(),
                        origin=dict(kind='peer', **{'from':'remoteai:paired-user'}, fromMode='prompting', msg_id=cid, body='same text'))
        event1 = event(self.command)
        bad = copy.deepcopy(event1); bad['origin']['msg_id'] = str(uuid.uuid4())
        with self.path.open('a', encoding='utf-8') as stream:
            stream.write(receipts.canonical(bad) + '\n' + receipts.canonical(event1) + '\n')
        receipts.reconcile(self.root)
        a = json.loads((self.root / 'native-queue-receipts' / (self.command + '.json')).read_text())
        b = json.loads((self.root / 'native-queue-receipts' / (other + '.json')).read_text())
        self.assertEqual(a['state'], 'consumed')
        self.assertEqual(a['nativeMessageId'], event1['uuid'])
        self.assertEqual(b['state'], 'dispatched')
        self.assertEqual(a['proofKind'], 'native-peer-message-id-v1')
        event2 = event(other)
        with self.path.open('a', encoding='utf-8') as stream: stream.write(receipts.canonical(event2) + '\n')
        receipts.reconcile(self.root)
        b = json.loads((self.root / 'native-queue-receipts' / (other + '.json')).read_text())
        self.assertEqual(b['nativeMessageId'], event2['uuid'])
        self.assertNotEqual(a['nativeMessageId'], b['nativeMessageId'])


if __name__ == '__main__':
    unittest.main()
