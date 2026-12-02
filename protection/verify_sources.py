"""Verify protected source edits are exclusively the recorded literal ranges."""
import hashlib
import json
from pathlib import Path
import sys
from Crypto.Cipher import ChaCha20

def verify(root):
    total=0;files=0
    for manifest in Path(root).rglob('source-manifests.json'):
        for unit in json.loads(manifest.read_text()):
            original=Path(unit['source']).read_bytes();protected=Path(unit['output']).read_bytes()
            assert hashlib.sha256(original).hexdigest()==unit['sourceSha256']
            assert hashlib.sha256(protected).hexdigest()==unit['protectedSha256']
            expected=original
            for item in reversed(unit['replacements']):
                expected=expected[:item['start']]+item['expression'].encode()+expected[item['end']:]
            assert protected[unit['bodyOffset']:]==expected
            seen=set()
            for item in unit['literals']:
                nonce=bytes.fromhex(item['nonce']);assert nonce not in seen;seen.add(nonce)
                cipher=ChaCha20.new(key=bytes.fromhex(unit['key']),nonce=nonce);cipher.seek(64)
                assert cipher.decrypt(bytes.fromhex(item['cipher']))==bytes.fromhex(item['plain'])
            files+=1;total+=unit['replacementCount']
    assert files>0 and total>0
    print('PASS: source round-trip and encrypted literal records:',files,'files,',total,'expressions')

if __name__=='__main__':verify(sys.argv[1])
