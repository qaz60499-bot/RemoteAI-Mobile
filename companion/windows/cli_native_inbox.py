"""One-shot input to an existing Claude inbox; never starts or restarts a CLI.

Keep the receiver's native permission gate. RemoteAI is a prompting peer, never
an asserted bypass peer. A completed pipe write is not an admission receipt.
"""
import ctypes
from ctypes import wintypes
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import sys
import time

import psutil
import cli_native_receipts as receipts

PIPE = re.compile(r'\\\\\.\\pipe\\LOCAL\\cc-msg-[0-9a-f]{32}', re.I)


def same_path(left, right):
    return bool(left and right) and os.path.normcase(str(Path(left).resolve())) == os.path.normcase(str(Path(right).resolve()))


def kernel():
    k = ctypes.WinDLL('kernel32', use_last_error=True)
    k.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
    k.OpenProcess.restype = wintypes.HANDLE
    k.GetProcessTimes.argtypes = [wintypes.HANDLE] + [ctypes.POINTER(wintypes.FILETIME)] * 4
    k.CreateFileW.argtypes = [wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD, ctypes.c_void_p, wintypes.DWORD, wintypes.DWORD, wintypes.HANDLE]
    k.CreateFileW.restype = wintypes.HANDLE
    k.GetNamedPipeServerProcessId.argtypes = [wintypes.HANDLE, ctypes.POINTER(wintypes.ULONG)]
    k.WriteFile.argtypes = [wintypes.HANDLE, ctypes.c_void_p, wintypes.DWORD, ctypes.POINTER(wintypes.DWORD), ctypes.c_void_p]
    k.CloseHandle.argtypes = [wintypes.HANDLE]
    return k


def process_start(pid):
    k = kernel()
    handle = k.OpenProcess(0x1000, False, pid)
    if not handle:
        raise OSError('Cannot verify original process start')
    try:
        times = [wintypes.FILETIME() for _ in range(4)]
        if not k.GetProcessTimes(handle, *[ctypes.byref(t) for t in times]):
            raise OSError('Cannot verify original process start')
        return str((times[0].dwHighDateTime << 32) | times[0].dwLowDateTime)
    finally:
        k.CloseHandle(handle)


def read_record(path):
    with Path(path).open('rb') as stream:
        data = stream.read(64 * 1024 + 1)
    if len(data) > 64 * 1024:
        raise ValueError('Oversize native registry record')
    value = json.loads(data)
    if not isinstance(value, dict):
        raise ValueError('Invalid native registry record')
    return value


def registry_identity(proc):
    if proc.name().lower() != 'claude.exe':
        raise ValueError('Not a Claude CLI process')
    home = Path(proc.environ().get('CLAUDE_CONFIG_DIR') or str(Path.home() / '.claude')).resolve()
    row = read_record(home / 'sessions' / f'{proc.pid}.json')
    start = process_start(proc.pid)
    if (row.get('pid') != proc.pid or row.get('procStartFt', row.get('procStart')) != start
            or not receipts.valid_uuid(row.get('sessionId')) or row.get('peerProtocol') != 1
            or row.get('kind') != 'interactive' or row.get('entrypoint') != 'cli'
            or row.get('spare') or row.get('parkedJobId')
            or not same_path(row.get('cwd'), proc.cwd()) or not PIPE.fullmatch(row.get('messagingSocketPath', ''))):
        raise ValueError('Native registry does not identify this original interactive CLI')
    return home, row


def transcript_identity(path, home, session_id, cwd):
    path = Path(path).resolve()
    if not path.is_relative_to(home / 'projects') or path.name.lower() != session_id.lower() + '.jsonl':
        raise ValueError('Transcript is outside the original Claude home')
    with path.open('rb') as stream:
        preamble = stream.read(256 * 1024)
    rows = [json.loads(line) for line in preamble[:preamble.rfind(b'\n') + 1].splitlines()[:64]]
    identified = [r for r in rows if r.get('sessionId')]
    if (not identified or any(r['sessionId'] != session_id for r in identified)
            or not any(same_path(r.get('cwd'), cwd) for r in identified)):
        raise ValueError('Transcript identity is not exact')
    return path


def discover(proc):
    home, row = registry_identity(proc)
    path = home / 'projects' / re.sub(r'[^A-Za-z0-9]', '-', row['cwd']) / (row['sessionId'] + '.jsonl')
    transcript_identity(path, home, row['sessionId'], row['cwd'])
    return dict(configHome=str(home), path=str(path), nativeSessionId=row['sessionId'], nativeInboxCandidate=True)


def verify_target(target):
    if not isinstance(target, dict) or not receipts.valid_uuid(target.get('threadId')):
        raise ValueError('Invalid original session identity')
    proc = psutil.Process(int(target['pid']))
    started = datetime.fromisoformat(target['processStartedAt'].replace('Z', '+00:00')).timestamp()
    if abs(proc.create_time() - started) > .01 or not same_path(proc.exe(), target['executable']):
        raise ValueError('Original process identity changed')
    home, row = registry_identity(proc)
    if (not same_path(home, target['configHome']) or row['sessionId'] != target['threadId']
            or not same_path(row['cwd'], target['cwd']) or not same_path(proc.cwd(), target['processCwd'])):
        raise ValueError('Original session binding changed')
    transcript_identity(target['path'], home, row['sessionId'], row['cwd'])
    return proc, home, row


def send(target, text):
    if not isinstance(text, str) or not text.strip() or len(text.encode('utf-8')) > 12288:
        raise ValueError('Native inbox accepts 1 to 12288 UTF-8 bytes')
    command_id = target.get('commandId', '').lower()
    if not receipts.valid_uuid(command_id):
        raise ValueError('An exact command UUID is required')
    proc, home, row = verify_target(target)
    address = row['messagingSocketPath']
    key_name = f'{proc.pid}.{hashlib.sha256(address.lower().encode()).hexdigest()}.key'
    credential = read_record(home / 'sessions' / key_name)
    if (credential.get('procStartFt', credential.get('procStart')) != row.get('procStartFt', row.get('procStart'))
            or not isinstance(credential.get('peerToken'), str) or not credential['peerToken']):
        raise ValueError('Original inbox authentication identity changed')
    # The stable peer identity preserves the receiver's dedup/rate/permission
    # protections. No sender-mode or child-identity escalation is used.
    envelope = '<cross-session-message from="remoteai:paired-user" from-name="RemoteAI" from-mode="prompting">\n' + text + '\n</cross-session-message>'
    frame = dict(type='user', session_id=row['sessionId'], msg_id=command_id,
                 **{'from': 'remoteai:paired-user'}, priority='next',
                 message=dict(role='user', content=envelope))
    raw = (receipts.canonical(dict(type='auth', token=credential['peerToken'])) + '\n' + receipts.canonical(frame) + '\n').encode()
    k = kernel()
    handle = k.CreateFileW(address, 0x40000000, 0, None, 3, 0, None)
    if handle in (None, ctypes.c_void_p(-1).value):
        raise OSError('Original inbox is unavailable; nothing was submitted')
    try:
        owner = wintypes.ULONG()
        if not k.GetNamedPipeServerProcessId(handle, ctypes.byref(owner)) or owner.value != proc.pid:
            raise ValueError('Connected inbox belongs to a different process')
        _, _, fresh = verify_target(target)
        if fresh['messagingSocketPath'] != address or process_start(proc.pid) != row.get('procStartFt', row.get('procStart')):
            raise ValueError('Original inbox changed before dispatch')
        capture = receipts.begin_inbox_capture(target, command_id, text)
        written = wintypes.DWORD()
        # Exactly one write. Any failure after the durable intent is unknown.
        try:
            ok = k.WriteFile(handle, raw, len(raw), ctypes.byref(written), None)
        except OSError:
            return dict(ok=False, code='CLI_SEND_DELIVERY_UNKNOWN', message='Native inbox delivery is unknown; do not resend automatically')
        if not ok or written.value != len(raw):
            return dict(ok=False, code='CLI_SEND_DELIVERY_UNKNOWN', message='Native inbox delivery is unknown; do not resend automatically')
        return dict(ok=True, accepted=True, delivery='native-inbox-dispatched',
                    nativeQueueItemId=command_id, providerSessionId=row['sessionId'], originalProcessId=proc.pid,
                    nativeReceipt=receipts.public_receipt(capture, target['commandId']))
    finally:
        k.CloseHandle(handle)


def main():
    try:
        request = json.loads(sys.stdin.buffer.read(32 * 1024 + 1))
        result = send(request['target'], request['text'])
    except FileExistsError:
        result = dict(ok=False, code='CLI_SEND_DELIVERY_UNKNOWN', message='This command already has a dispatch intent; it was not replayed')
    except (ValueError, KeyError, TypeError, OSError, psutil.Error):
        result = dict(ok=False, code='CAPABILITY_DENIED', message='Original CLI identity or inbox capability could not be verified; nothing was submitted')
    print(json.dumps(result, ensure_ascii=True))


if __name__ == '__main__':
    main()
