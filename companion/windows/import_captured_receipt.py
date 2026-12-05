"""Import an archived, pre-consumption queue payload hash; never infer by text.

For old commands no delivery cursor was recorded. We explicitly mark the cursor
as a reconstructed prefix boundary before queuedAt, not as a captured send cursor.
The immutable queue payload hash binds client_id/content to the exact queue UUID.
"""
import argparse
from datetime import datetime
import json
from pathlib import Path
import cli_native_receipts as r


def build(proof_path, source, home):
    evidence = json.loads(proof_path.read_text(encoding='utf-8-sig'))
    queue = evidence['queue']; command = evidence['command']
    outcome = command['result']['result']
    assert evidence['readOnly'] is True and command['status'] == 'COMPLETED'
    assert outcome['nativeQueueItemId'] == queue['id'] and outcome['providerSessionId'] == queue['thread_id']
    assert outcome['commandId'] == command['command_id'] and outcome['delivery'] == 'native-queue-accepted'
    assert source.resolve().is_relative_to(home.resolve() / 'sessions')
    record = dict(version=1, queueId=queue['id'], commandId=command['command_id'],
                  nativeThreadId=queue['thread_id'], sourcePath=str(source.resolve()), configHome=str(home.resolve()),
                  queuedAtMs=queue['created_at_ms'], queuedPayloadSHA256=queue['payloadSHA256'],
                  deliveryCursorKind='reconstructed-prefix-before-queue',
                  capturedEvidenceSHA256=r.digest(proof_path.read_bytes()), state='queued')
    matches=[]
    with source.open('rb') as stream:
        header=stream.readline()
        assert json.loads(header)['payload']['id'] == record['nativeThreadId']
        record['sourceHeaderSHA256']=r.digest(header)
        cursor=stream.tell()
        while True:
            offset=stream.tell(); line=stream.readline()
            if not line: break
            if not line.endswith(b'\n'): break
            try:
                row=json.loads(line)
                at=datetime.fromisoformat(row['timestamp'].replace('Z','+00:00')).timestamp()*1000
                if at < record['queuedAtMs']: cursor=stream.tell()
                item=row.get('payload',{}).get('item',{})
                client=item.get('client_id')
                if not r.valid_uuid(client): continue
                candidate=dict(record,nativeClientId=client,deliveryCursor=cursor,scanCursor=cursor)
                receipt=r.consumption_event(candidate,line,offset)
                if receipt: matches.append(dict(candidate,**receipt,state='consumed'))
            except (KeyError,ValueError,TypeError): continue
    if len(matches) != 1: raise ValueError('Archived queue hash must bind exactly one native user-message event')
    return matches[0]


if __name__ == '__main__':
    parser=argparse.ArgumentParser()
    for key in ('proof','source','home','data-root'): parser.add_argument('--'+key,required=True,type=Path)
    parser.add_argument('--apply',action='store_true')
    args=parser.parse_args()
    record=build(args.proof,args.source,args.home)
    if args.apply:
        # enrich_outcome verifies the exact live command result again with CAS.
        if not r.enrich_outcome(args.data_root,record): raise ValueError('Exact completed command not found')
        record['publishedConsumed']=True
        r.atomic_save(args.data_root/'native-queue-receipts'/(record['queueId']+'.json'),record)
    print(json.dumps({'applied':args.apply,'queueId':record['queueId'],'commandId':record['commandId'],
                      'nativeMessageId':record['nativeMessageId'],'consumedAt':record['consumedAt'],
                      'deliveryCursorKind':record['deliveryCursorKind'],'evidenceSHA256':record['capturedEvidenceSHA256']}))
