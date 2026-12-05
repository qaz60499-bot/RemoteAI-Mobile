"""Apply only hash-checked helper hunks; preserve the existing dirty worktree."""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import cli_native_receipts as r


def deploy(root, backup, apply=False):
    source = Path(__file__).parent
    manifest = json.loads((source / 'integration.json').read_text(encoding='utf-8'))
    changes=[]
    for entry in manifest:
        path=(root/entry['path']).resolve()
        if not path.is_relative_to(root.resolve()/ 'tools'): raise ValueError('Invalid deployment scope')
        original=path.read_bytes()
        digest=hashlib.sha256(original).hexdigest()
        if digest == entry['afterSHA256']: continue
        if digest != entry['beforeSHA256']: raise ValueError('Helper changed since review: '+entry['path'])
        updated=original.decode('utf-8')
        for replacement in entry['replacements']:
            if updated.count(replacement['old']) != 1: raise ValueError('Non-unique integration hunk')
            updated=updated.replace(replacement['old'],replacement['new'])
        updated=updated.encode('utf-8')
        if r.digest(updated) != entry['afterSHA256']: raise ValueError('Unexpected integration result')
        changes.append((path,original,updated))
    module=root/'tools/cli_native_receipts.py'
    expected=(source/'cli_native_receipts.py').read_bytes()
    if module.exists() and module.read_bytes() != expected: raise ValueError('Existing receipt helper differs')
    if apply:
        backup.mkdir(parents=True,exist_ok=True)
        # Module first: a concurrently launched old helper is unaffected, while
        # each changed entry point can always import its complete dependency.
        temporary=module.with_suffix('.py.receipt-tmp')
        temporary.write_bytes(expected); temporary.replace(module)
        for path,original,updated in changes:
            archived=backup/path.name
            if archived.exists() and archived.read_bytes()!=original: raise ValueError('Backup conflict')
            archived.write_bytes(original)
            temporary=path.with_suffix('.py.receipt-tmp')
            temporary.write_bytes(updated); temporary.replace(path)
    return {'applied':apply,'changed':[p.name for p,_,_ in changes], 'moduleSHA256':r.digest(expected)}


if __name__ == '__main__':
    parser=argparse.ArgumentParser()
    parser.add_argument('--root',type=Path,required=True)
    parser.add_argument('--backup',type=Path,required=True)
    parser.add_argument('--apply',action='store_true')
    args=parser.parse_args()
    print(json.dumps(deploy(args.root,args.backup,args.apply)))
