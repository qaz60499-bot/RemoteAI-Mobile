"""Receipt regressions use isolated SQLite/transcripts, never a running CLI."""
import json
from pathlib import Path
import sqlite3
import tempfile
import unittest
import uuid
import cli_native_receipts as r


class ReceiptTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.home = self.root / 'home'
        (self.home / 'sessions').mkdir(parents=True)
        self.path = self.home / 'sessions' / 'rollout.jsonl'
        self.thread, self.client, self.qid, self.cid, self.mid = [str(uuid.uuid4()) for _ in range(5)]
        self.path.write_text(r.canonical({'type':'session_meta','payload':{'id':self.thread}})+'\n', encoding='utf-8')
        with r.write_connection(self.root / 'remoteai.sqlite') as db:
            db.execute('CREATE TABLE commands(command_id TEXT PRIMARY KEY,status TEXT,result_json TEXT)')
            db.execute('INSERT INTO commands VALUES(?,?,?)',(self.cid,'RUNNING',None))
        self.payload = {'UserInput':{'content':[{'type':'text','text':'same text','text_elements':[]}],'client_id':self.client}}
        with r.write_connection(self.home / 'queue_1.sqlite') as db:
            db.execute('CREATE TABLE queued_items(id TEXT, thread_id TEXT, payload_json TEXT, created_at_ms INTEGER)')
            db.execute('INSERT INTO queued_items VALUES(?,?,?,?)',(self.qid,self.thread,r.canonical(self.payload),1000))
        self.capture = r.begin_capture({'path':str(self.path),'configHome':str(self.home),'threadId':self.thread}, self.root)
        r.finish_capture(self.capture, {'ok':True,'nativeQueueItemId':self.qid,'providerSessionId':self.thread},self.root)
        self.receipt_path = self.root / 'native-queue-receipts' / (self.qid+'.json')
        self.original_outcome = {'ok':True,'result':{'commandId':self.cid,'nativeQueueItemId':self.qid,'providerSessionId':self.thread,'delivery':'native-queue-accepted','accepted':True,'untouched':'original'}}
        self.set_outcome(self.original_outcome)

    def set_outcome(self, value, status='COMPLETED'):
        with r.write_connection(self.root / 'remoteai.sqlite') as db:
            db.execute('UPDATE commands SET status=?,result_json=? WHERE command_id=?',(status,r.canonical(value),self.cid))

    def record(self): return json.loads(self.receipt_path.read_text(encoding='utf-8'))

    def event(self, client=None, thread=None, timestamp='1970-01-01T00:00:02.000Z'):
        return {'timestamp':timestamp,'type':'event_msg','payload':{'type':'item_completed','thread_id':thread or self.thread,'item':{'type':'UserMessage','id':self.mid,'client_id':client or self.client,'content':self.payload['UserInput']['content']}}}

    def append(self, event):
        with self.path.open('ab') as f: f.write((r.canonical(event)+'\n').encode())

    def outcome(self):
        with r.read_connection(self.root / 'remoteai.sqlite') as db:
            return json.loads(db.execute('SELECT result_json FROM commands').fetchone()[0])

    def test_exact_consumption_persists_and_queries_are_idempotent(self):
        self.append(self.event())
        self.assertEqual(r.reconcile(self.root)['updated'],1)
        value = self.outcome()['result']
        self.assertEqual(value['conversationDelivery'],'conversation-consumed')
        self.assertEqual(value['nativeReceipt']['nativeMessageId'],self.mid)
        self.assertEqual(value['nativeReceipt']['queueId'],self.qid)
        self.assertEqual(value['untouched'],'original')
        self.assertEqual(value['delivery'],'native-queue-accepted')
        self.assertEqual(r.reconcile(self.root)['updated'],0)

    def test_equal_text_different_client_and_thread_do_not_consume(self):
        self.append(self.event(client=str(uuid.uuid4())))
        self.append(self.event(thread=str(uuid.uuid4())))
        r.reconcile(self.root)
        self.assertEqual(self.record()['state'],'queued')
        self.append(self.event())
        r.reconcile(self.root)
        self.assertEqual(self.record()['state'],'consumed')

    def test_empty_native_queue_and_missing_capture_stay_unconfirmed(self):
        with r.write_connection(self.home / 'queue_1.sqlite') as db: db.execute('DELETE FROM queued_items')
        r.finish_capture(self.capture,{'ok':True,'nativeQueueItemId':self.qid,'providerSessionId':self.thread},self.root)
        self.append(self.event())
        r.reconcile(self.root)
        self.assertEqual(self.record()['state'],'unconfirmed')

    def test_partial_event_survives_restart_without_advancing_cursor(self):
        line=(r.canonical(self.event())+'\n').encode()
        with self.path.open('ab') as f: f.write(line[:30])
        r.reconcile(self.root)
        self.assertEqual(self.record()['scanCursor'],self.capture['deliveryCursor'])
        with self.path.open('ab') as f: f.write(line[30:])
        r.reconcile(self.root)
        self.assertEqual(self.record()['state'],'consumed')

    def test_pre_delivery_event_wrong_payload_and_old_timestamp_rejected(self):
        rec=self.record()
        self.assertIsNone(r.consumption_event(rec,r.canonical(self.event()).encode(),rec['deliveryCursor']-1))
        self.append(self.event(timestamp='1970-01-01T00:00:00Z'))
        altered=self.event(); altered['payload']['item']['content']=[]
        self.append(altered)
        r.reconcile(self.root)
        self.assertEqual(self.record()['state'],'queued')

    def test_changed_source_and_failed_outcome_cannot_publish(self):
        self.append(self.event())
        self.set_outcome(self.original_outcome,'FAILED')
        r.reconcile(self.root)
        self.assertNotIn('nativeReceipt',self.outcome()['result'])
        self.path.write_bytes(b'changed\n')
        rec=self.record(); rec['state']='queued'
        with self.assertRaises(ValueError): r.scan_consumption(rec)

    def test_completed_records_do_not_starve_later_receipts(self):
        for _ in range(40):
            done=dict(self.record(),queueId=str(uuid.uuid4()),publishedConsumed=True)
            r.atomic_save(self.receipt_path.parent/(done['queueId']+'.json'),done)
        self.append(self.event())
        self.assertEqual(r.reconcile(self.root,max_records=1)['updated'],1)

    def test_oversize_tool_output_and_malformed_rows_cannot_block_receipt(self):
        with self.path.open('ab') as f:
            f.write(b'x' * (3 * 1024 * 1024) + b'\n[]\n{"payload":null}\n')
        self.append(self.event())
        r.reconcile(self.root)
        self.assertNotEqual(self.record()['state'],'consumed')
        r.reconcile(self.root)
        self.assertEqual(self.record()['state'],'consumed')

    def test_changed_command_binding_cannot_enrich_or_overwrite(self):
        changed=json.loads(r.canonical(self.original_outcome))
        changed['result']['nativeQueueItemId']=str(uuid.uuid4())
        self.set_outcome(changed)
        self.append(self.event())
        r.reconcile(self.root)
        self.assertEqual(self.outcome(),changed)

    def test_two_identical_inputs_have_independent_consumption(self):
        second_client, second_qid, second_cid = [str(uuid.uuid4()) for _ in range(3)]
        second=dict(self.record(),queueId=second_qid,nativeClientId=second_client,candidateCommands=[second_cid])
        payload=json.loads(r.canonical(self.payload)); payload['UserInput']['client_id']=second_client
        second['queuedPayloadSHA256']=r.digest(r.canonical(payload).encode())
        second_outcome=json.loads(r.canonical(self.original_outcome))
        second_outcome['result'].update(commandId=second_cid,nativeQueueItemId=second_qid)
        with r.write_connection(self.root/'remoteai.sqlite') as db:
            db.execute('INSERT INTO commands VALUES(?,?,?)',(second_cid,'COMPLETED',r.canonical(second_outcome)))
        second_path=self.receipt_path.parent/(second_qid+'.json')
        r.atomic_save(second_path,second)
        self.append(self.event())
        r.reconcile(self.root)
        self.assertEqual(self.record()['state'],'consumed')
        self.assertEqual(json.loads(second_path.read_text())['state'],'queued')

    def test_archived_queue_hash_binds_one_event_without_text_inference(self):
        from import_captured_receipt import build
        proof={'readOnly':True,'command':{'status':'COMPLETED','command_id':self.cid,'result':self.original_outcome},
               'queue':{'id':self.qid,'thread_id':self.thread,'created_at_ms':1000,'payloadSHA256':self.record()['queuedPayloadSHA256']}}
        proof_path=self.root/'proof.json'; r.atomic_save(proof_path,proof)
        self.append(self.event(client=str(uuid.uuid4())))
        self.append(self.event())
        restored=build(proof_path,self.path,self.home)
        self.assertEqual(restored['nativeMessageId'],self.mid)
        self.assertEqual(restored['nativeClientId'],self.client)
        self.assertEqual(restored['deliveryCursorKind'],'reconstructed-prefix-before-queue')
        proof['queue']['payloadSHA256']='0'*64; r.atomic_save(proof_path,proof)
        with self.assertRaises(ValueError): build(proof_path,self.path,self.home)


if __name__ == '__main__': unittest.main()
