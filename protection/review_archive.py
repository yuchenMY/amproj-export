"""Encrypt CI review artifacts to a local-only maintainer private key."""
import base64
import io
import json
from pathlib import Path
import sys
import zipfile
from Crypto.Cipher import AES,PKCS1_OAEP
from Crypto.Hash import SHA256
from Crypto.PublicKey import RSA
from Crypto.Random import get_random_bytes

HERE=Path(__file__).resolve().parent

def encrypt(root,output):
    root=Path(root);payload=io.BytesIO()
    with zipfile.ZipFile(payload,'w',compression=zipfile.ZIP_DEFLATED) as archive:
        for path in sorted(root.rglob('*')):
            if path.is_file() and not path.name.endswith('.ast.json'):
                archive.write(path,path.relative_to(root).as_posix())
    public=RSA.import_key((HERE/'review-public.pem').read_bytes());assert not public.has_private()
    key=get_random_bytes(32);nonce=get_random_bytes(12)
    cipher=AES.new(key,AES.MODE_GCM,nonce=nonce);cipher.update(b'AMProtectedBuildReview-v1')
    ciphertext,tag=cipher.encrypt_and_digest(payload.getvalue())
    wrapped=PKCS1_OAEP.new(public,hashAlgo=SHA256).encrypt(key)
    encode=lambda value:base64.b64encode(value).decode('ascii')
    Path(output).write_text(json.dumps({'v':1,'key':encode(wrapped),'nonce':encode(nonce),
        'tag':encode(tag),'ciphertext':encode(ciphertext)}),encoding='utf-8')
    print('Review artifacts encrypted to maintainer public key')

def decrypt(archive,key_path,output):
    data=json.loads(Path(archive).read_text());assert data['v']==1
    decode=lambda key:base64.b64decode(data[key],validate=True)
    private=RSA.import_key(Path(key_path).read_bytes());assert private.has_private()
    key=PKCS1_OAEP.new(private,hashAlgo=SHA256).decrypt(decode('key'))
    cipher=AES.new(key,AES.MODE_GCM,nonce=decode('nonce'));cipher.update(b'AMProtectedBuildReview-v1')
    plaintext=cipher.decrypt_and_verify(decode('ciphertext'),decode('tag'))
    root=Path(output).resolve();root.mkdir(parents=True,exist_ok=True)
    with zipfile.ZipFile(io.BytesIO(plaintext)) as content:
        for info in content.infolist():
            destination=(root/info.filename).resolve()
            if not destination.is_relative_to(root):raise ValueError('Archive path escapes output')
            if destination.exists():raise FileExistsError(destination)
        content.extractall(root)
    print('Review artifacts authenticated and restored locally')

if __name__=='__main__':
    if sys.argv[1]=='encrypt':encrypt(*sys.argv[2:])
    elif sys.argv[1]=='decrypt':decrypt(*sys.argv[2:])
    else:raise ValueError('Expected encrypt or decrypt')
