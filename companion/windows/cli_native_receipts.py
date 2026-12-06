"""Exact native-queue receipts for the existing short-lived Windows helpers.

Never writes a native Codex database, transcript or process. The only writes are
RemoteAI-owned receipt files and a CAS enrichment of its completed command result.
The packaged Agent already reads that result for getCommandOutcome, so no Agent
restart, second service, new port or speculative message replay is needed.
"""
from datetime import datetime, timezone
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import time
import uuid

SCHEMA = 1
MAX_SCAN = 2 * 1024 * 1024


def canonical(value):
    return json.dumps(value, ensure_ascii=False, separators=(',', ':'))


def digest(value):
    return hashlib.sha256(value).hexdigest()


def valid_uuid(value):
    try:
        return str(uuid.UUID(value)) == value.lower()
    except (ValueError, TypeError, AttributeError):
        return False


def data_root():
    value = os.environ.get('REMOTEAI_DATA_DIR')
    if not value:
        return None
    root = Path(value).resolve()
    return root if (root / 'remoteai.sqlite').is_file() else None


def atomic_save(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(path.name + '.' + str(uuid.uuid4()) + '.tmp')
    try:
        with temporary.open('x', encoding='utf-8', newline='\n') as stream:
            stream.write(canonical(value)); stream.flush(); os.fsync(stream.fileno())
        os.replace(temporary, path)
    finally:
        temporary.unlink(missing_ok=True)


@contextmanager
def read_connection(path):
    connection = sqlite3.connect(Path(path).resolve().as_uri() + '?mode=ro', uri=True, timeout=.25)
    connection.execute('PRAGMA query_only=ON')
    try:
        yield connection
    finally:
        connection.close()


@contextmanager
def write_connection(path):
    connection = sqlite3.connect(str(path), timeout=.25)
    try:
        with connection:
            yield connection
    finally:
        connection.close()


def begin_capture(target, root=None):
    root = root or data_root()
    if root is None:
        return None
    transcript = Path(target['path']).resolve()
    home = Path(target['configHome']).resolve()
    if not transcript.is_relative_to(home / 'sessions') or not valid_uuid(target['threadId']):
        raise ValueError('Invalid receipt source identity')
    with transcript.open('rb') as stream:
        first = stream.readline(256 * 1024)
    row = json.loads(first)
    if row.get('type') != 'session_meta' or row.get('payload', {}).get('id') != target['threadId']:
        raise ValueError('Receipt source thread changed')
    # beginCommand precedes helper dispatch. Read only a small indexed rowid
    # window; later bind by the returned queue UUID, never by text or timestamps.
    with read_connection(root / 'remoteai.sqlite') as db:
        candidates = [r[0] for r in db.execute("SELECT command_id FROM (SELECT command_id,status FROM commands ORDER BY rowid DESC LIMIT 64) WHERE status='RUNNING'")]
    cursor = transcript.stat().st_size
    return {'version': SCHEMA, 'nativeThreadId': target['threadId'],
            'sourcePath': str(transcript), 'configHome': str(home),
            'sourceHeaderSHA256': digest(first), 'deliveryCursor': cursor,
            'scanCursor': cursor, 'candidateCommands': candidates,
            'capturedAt': datetime.now(timezone.utc).isoformat(), 'createdMonotonicHint': time.time()}


def finish_capture(capture, receipt, root=None):
    root = root or data_root()
    if not capture or root is None or receipt.get('ok') is not True:
        return
    qid = receipt.get('nativeQueueItemId')
    if not valid_uuid(qid) or receipt.get('providerSessionId') != capture['nativeThreadId']:
        raise ValueError('Queue receipt identity mismatch')
    record = dict(capture, queueId=qid, state='unconfirmed')
    with read_connection(Path(capture['configHome']) / 'queue_1.sqlite') as db:
        row = db.execute('SELECT thread_id,payload_json,created_at_ms FROM queued_items WHERE id=?', (qid,)).fetchone()
    # Immediate consumption can beat this read. Do not infer an identity from an
    # empty queue; such a record remains unconfirmed and can never self-certify.
    if row and row[0] == record['nativeThreadId']:
        payload = json.loads(row[1]).get('UserInput', {})
        client_id = payload.get('client_id')
        if valid_uuid(client_id):
            record.update(nativeClientId=client_id, queuedAtMs=row[2],
                          queuedPayloadSHA256=digest(row[1].encode('utf-8')), state='queued')
    atomic_save(root / 'native-queue-receipts' / (qid + '.json'), record)


def begin_inbox_capture(target, command_id, text, root=None):
    root = root or data_root()
    if root is None:
        raise ValueError('Durable RemoteAI receipt storage is unavailable')
    source = Path(target['path']).resolve()
    with source.open('rb') as stream:
        header = stream.readline(256 * 1024)
    cursor = source.stat().st_size
    record = dict(version=SCHEMA, transport='claude-inbox', queueId=command_id,
                  commandId=target['commandId'], nativeThreadId=target['threadId'],
                  nativeClientId=command_id, sourcePath=str(source), configHome=target['configHome'],
                  sourceHeaderSHA256=digest(header), deliveryCursor=cursor, scanCursor=cursor,
                  queuedAtMs=int(time.time() * 1000), inputSHA256=digest(text.encode('utf-8')),
                  state='dispatched', dispatchDelivery='native-inbox-dispatched')
    # Exclusive durable intent: a crash or uncertain write never permits replay.
    path = root / 'native-queue-receipts' / (command_id + '.json')
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open('x', encoding='utf-8') as stream:
        stream.write(canonical(record)); stream.flush(); os.fsync(stream.fileno())
    return record


def consumption_event(record, line, offset):
    row = json.loads(line)
    if not isinstance(row, dict): return None
    if record.get('transport') == 'claude-inbox':
        origin = row.get('origin', {})
        if (row.get('type') != 'user' or row.get('sessionId') != record['nativeThreadId']
                or not isinstance(origin, dict) or origin.get('kind') != 'peer'
                or origin.get('from') != 'remoteai:paired-user' or origin.get('fromMode') != 'prompting'
                or origin.get('msg_id') != record.get('nativeClientId')
                or not valid_uuid(row.get('uuid')) or offset < record['deliveryCursor']
                or not isinstance(origin.get('body'), str)
                or digest(origin['body'].encode('utf-8')) != record['inputSHA256']):
            return None
        at = datetime.fromisoformat(row['timestamp'].replace('Z', '+00:00'))
        if at.tzinfo is None or at.timestamp() * 1000 < record['queuedAtMs']:
            return None
        return dict(consumedAt=row['timestamp'], nativeMessageId=row['uuid'], consumptionEventOffset=offset,
                    consumptionEventSHA256=digest(line), proofKind='native-peer-message-id-v1')
    p = row.get('payload', {})
    if not isinstance(p, dict): return None
    item = p.get('item', {})
    if not isinstance(item, dict): return None
    if (row.get('type') != 'event_msg' or p.get('type') != 'item_completed'
            or p.get('thread_id') != record['nativeThreadId']
            or item.get('type') != 'UserMessage'
            or item.get('client_id') != record.get('nativeClientId')
            or not valid_uuid(record.get('nativeClientId'))
            or not valid_uuid(item.get('id')) or offset < record['deliveryCursor']):
        return None
    at = datetime.fromisoformat(row['timestamp'].replace('Z', '+00:00'))
    if at.tzinfo is None or at.timestamp() * 1000 < record['queuedAtMs']:
        return None
    # client_id is the binding; the immutable captured queue payload additionally
    # rejects ID reuse with altered input, including two equal-text submissions.
    queued = {'UserInput': {'content': item.get('content'), 'client_id': item['client_id']}}
    if digest(canonical(queued).encode('utf-8')) != record['queuedPayloadSHA256']:
        return None
    return {'consumedAt': row['timestamp'], 'nativeMessageId': item['id'],
            'consumptionEventOffset': offset, 'consumptionEventSHA256': digest(line),
            'proofKind': 'native-user-message-client-id-v1'}


def scan_consumption(record):
    if record.get('state') == 'consumed' or not record.get('nativeClientId'):
        return record
    source = Path(record['sourcePath']).resolve()
    native_directory = 'projects' if record.get('transport') == 'claude-inbox' else 'sessions'
    if not source.is_relative_to(Path(record['configHome']).resolve() / native_directory):
        raise ValueError('Receipt source moved outside native home')
    with source.open('rb') as stream:
        header = stream.readline(256 * 1024)
        if digest(header) != record['sourceHeaderSHA256']:
            raise ValueError('Native transcript identity changed')
        if source.stat().st_size < record['scanCursor']:
            raise ValueError('Native transcript was truncated')
        stream.seek(record['scanCursor'])
        remaining = MAX_SCAN
        while remaining > 0:
            offset = stream.tell()
            line = stream.readline(min(remaining, 1024 * 1024))
            if not line: break
            if record.get('skippingOversizeEvent'):
                remaining -= len(line)
                record['scanCursor'] = stream.tell()
                record['skippingOversizeEvent'] = not line.endswith(b'\n')
                continue
            if len(line) == 1024 * 1024 and not line.endswith(b'\n'):
                # A submitted user input is bounded to 12 KiB. Oversized tool
                # output cannot certify that input; skip it in bounded chunks.
                record['skippingOversizeEvent'] = True
                record['scanCursor'] = stream.tell()
                remaining -= len(line)
                continue
            if not line.endswith(b'\n'):
                break  # Never skip a partially written native event.
            remaining -= len(line)
            try:
                proof = consumption_event(record, line, offset)
            except (ValueError, TypeError, KeyError):
                proof = None
            record['scanCursor'] = stream.tell()
            if proof:
                record.update(proof, state='consumed')
                break
    return record


def public_receipt(record, command_id):
    result = {k:record[k] for k in ('version','queueId','nativeThreadId','deliveryCursor')}
    result['commandId'] = command_id
    result['delivery'] = 'conversation-consumed' if record['state'] == 'consumed' else record.get('dispatchDelivery', 'native-queue-accepted')
    for key in ('nativeClientId','queuedAtMs','consumedAt','nativeMessageId','consumptionEventOffset','proofKind'):
        if key in record: result[key] = record[key]
    result['deliveryCursorKind'] = record.get('deliveryCursorKind', 'captured-before-submission')
    return result


def enrich_outcome(root, record):
    # Existing Agent command reads have no in-memory result cache. Enrich exactly
    # one COMPLETED receipt using CAS; preserve its original accepted/delivery,
    # timestamps and all unrelated fields. Never change RUNNING/FAILED outcomes.
    candidates = [record['commandId']] if record.get('commandId') else record.get('candidateCommands', [])
    with write_connection(root / 'remoteai.sqlite') as db:
        matches=[]
        for cid in candidates:
            row = db.execute('SELECT status,result_json FROM commands WHERE command_id=?', (cid,)).fetchone()
            if not row or row[0] != 'COMPLETED': continue
            outcome = json.loads(row[1] or '{}'); value = outcome.get('result', {})
            if (outcome.get('ok') is True and value.get('nativeQueueItemId') == record['queueId']
                    and value.get('providerSessionId') == record['nativeThreadId']
                    and value.get('commandId') == cid and value.get('delivery') == record.get('dispatchDelivery', 'native-queue-accepted')):
                matches.append((cid,row[1],outcome))
        if len(matches) != 1:
            return False
        cid,original,outcome = matches[0]
        receipt = public_receipt(record,cid)
        previous = outcome['result'].get('nativeReceipt')
        if previous and previous.get('delivery') == 'conversation-consumed' and previous != receipt:
            raise ValueError('A verified consumption receipt cannot regress or change')
        record['commandId'] = cid
        if previous == receipt: return True
        outcome['result']['nativeReceipt'] = receipt
        outcome['result']['conversationDelivery'] = receipt['delivery']
        changed = db.execute("UPDATE commands SET result_json=? WHERE command_id=? AND status='COMPLETED' AND result_json=?",
                             (canonical(outcome),cid,original)).rowcount
        return changed == 1


def reconcile(root=None, max_records=32):
    root = root or data_root()
    if root is None: return {'checked':0,'updated':0,'errors':0}
    directory = root / 'native-queue-receipts'
    stats = {'checked':0,'updated':0,'errors':0}
    deadline = time.monotonic() + 1.5
    for path in sorted(directory.glob('*.json'), key=lambda p:p.stat().st_mtime):
        if time.monotonic() > deadline or stats['checked'] >= max_records: break
        try:
            record=json.loads(path.read_text(encoding='utf-8'))
            if record.get('version') != SCHEMA or path.stem != record.get('queueId'): continue
            if record.get('publishedConsumed') is True: continue
            stats['checked'] += 1
            record=scan_consumption(record)
            if enrich_outcome(root,record):
                stats['updated'] += 1
                record['publishedConsumed'] = record['state']=='consumed'
            atomic_save(path,record)
        except (OSError,ValueError,TypeError,KeyError,sqlite3.Error):
            stats['errors'] += 1
    return stats
