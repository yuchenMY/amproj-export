"""Build-only Objective-C literal protection; never modify original sources."""
import ast
import hashlib
import json
from pathlib import Path
import re
import secrets
from Crypto.Cipher import ChaCha20

SINGLE=re.compile(rb'@?"(?:\\.|[^"\\])*"',re.S)
FORMAT_CALLS={'NSLog','NSLogv','printf','fprintf','sprintf','snprintf','vprintf','vfprintf','vsprintf','vsnprintf','os_log','_os_log_impl'}
UNSAFE={'GCCAsmStmt','MSAsmStmt','UnaryExprOrTypeTraitExpr','GenericSelectionExpr','StaticAssertDecl'}

def json_objects(text):
    decoder=json.JSONDecoder();offset=0
    while offset<len(text):
        while offset<len(text) and text[offset].isspace():offset+=1
        if offset==len(text):break
        value,end=decoder.raw_decode(text,offset);yield value;offset=end

def call_name(node):
    if node.get('kind')=='DeclRefExpr':return node.get('referencedDecl',{}).get('name','')
    children=node.get('inner',[])
    return call_name(children[0]) if children else ''

def literal_edits(source,roots):
    edits={}
    def visit(node,body=False,parent_kind=''):
        kind=node.get('kind','')
        if kind in UNSAFE:return
        if kind=='BinaryOperator' and node.get('opcode') in ('==','!='):return
        if kind=='VarDecl':
            declared=node.get('type',{}).get('qualType','')
            if node.get('storageClass')=='static' or re.search(r'\bchar\s*\[',declared):return
        if kind=='CallExpr':
            name=call_name(node)
            if name in FORMAT_CALLS or name.startswith('__builtin_'):return
        if kind=='ObjCMessageExpr' and 'format' in node.get('selector','').lower():return
        if kind=='CompoundStmt' and parent_kind in ('FunctionDecl','ObjCMethodDecl','BlockDecl'):body=True
        if body and kind in ('StringLiteral','ObjCStringLiteral'):
            span=node.get('range',{});begin=span.get('begin',{});end=span.get('end',{})
            if 'offset' not in begin or 'offset' not in end:return
            if begin.get('includedFrom') or end.get('includedFrom'):return
            start=begin['offset'];finish=end['offset']+end.get('tokLen',0)
            raw=source[start:finish]
            if not SINGLE.fullmatch(raw) or re.search(rb'\\(?:x|[0-7])',raw):return
            try:plain=ast.literal_eval(raw.lstrip(b'@').decode('utf-8')).encode('utf-8')
            except (ValueError,SyntaxError,UnicodeError):return
            if b'\0' in plain:return
            edits[(start,finish)]=(kind=='ObjCStringLiteral',plain+b'\0')
            return
        for child in node.get('inner',[]):visit(child,body,kind)
    for root in roots:
        loc=root.get('loc',{})
        if loc.get('includedFrom') or 'spellingLoc' in loc:continue
        name=root.get('name','').split(':')[0];offset=loc.get('offset')
        if not name or offset is None or source[offset:offset+len(name.encode())]!=name.encode():continue
        visit(root)
    last=0
    for start,end in sorted(edits):
        if start<last:raise ValueError('Overlapping literal expressions')
        last=end
    return edits

def array(value):return '{'+','.join(str(byte) for byte in value)+'}'

def pool_source(records,key):
    total=0;entries=[];cipher=bytearray()
    for item in records:
        raw=bytes.fromhex(item['cipher']);nonce=bytes.fromhex(item['nonce'])
        entries.append('{'+f'{total},{len(raw)},{array(nonce)}'+'}')
        cipher.extend(raw);total+=len(raw)
    count=len(records)
    return f'''#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#include "LiteralCipher.h"
static const uint8_t amp_key[32]={array(key)};
static const uint8_t amp_cipher[{total}]={array(cipher)};
static char amp_plain[{total}];
static uint32_t amp_ready[{count}];
static const struct {{unsigned offset,size;uint8_t nonce[12];}} amp_entries[]={{{','.join(entries)}}};
static const char *amp_c(unsigned index) {{
    if(index>={count})return (const char *)0;
    if(__atomic_load_n(&amp_ready[index],__ATOMIC_ACQUIRE)!=2) {{
        uint32_t expected=0;
        if(__atomic_compare_exchange_n(&amp_ready[index],&expected,1,0,__ATOMIC_ACQ_REL,__ATOMIC_ACQUIRE)) {{
            unsigned offset=amp_entries[index].offset,size=amp_entries[index].size;
            uint8_t stream[64];
            for(unsigned start=0;start<size;start+=64) {{
                am_lit_block(stream,amp_key,1+start/64,amp_entries[index].nonce);
                unsigned n=size-start;if(n>64)n=64;
                for(unsigned i=0;i<n;i++)amp_plain[offset+start+i]=(char)(amp_cipher[offset+start+i]^stream[i]);
            }}
            __atomic_store_n(&amp_ready[index],2,__ATOMIC_RELEASE);
        }} else while(__atomic_load_n(&amp_ready[index],__ATOMIC_ACQUIRE)!=2) {{}}
    }}
    return amp_plain+amp_entries[index].offset;
}}
__attribute__((unused)) static NSString *amp_ns(unsigned index) {{
    static NSString *cache[{count}];static dispatch_once_t once[{count}];
    if(index>={count})return nil;
    dispatch_once(&once[index],^{{cache[index]=[[NSString alloc]initWithUTF8String:amp_c(index)];}});
    return cache[index];
}}
'''

def protect(source_path,ast_paths,output):
    source_path=Path(source_path);source=source_path.read_bytes()
    roots=[]
    for path in ast_paths:roots.extend(json_objects(Path(path).read_text()))
    edits=literal_edits(source,roots)
    records=[];ids={};nonces=set();key=secrets.token_bytes(32)
    replacements=[]
    for (start,end),(objc,plain) in sorted(edits.items()):
        if plain not in ids:
            nonce=secrets.token_bytes(12)
            while nonce in nonces:nonce=secrets.token_bytes(12)
            nonces.add(nonce);encoder=ChaCha20.new(key=key,nonce=nonce);encoder.seek(64)
            ids[plain]=len(records)
            records.append({'id':len(records),'plain':plain.hex(),'nonce':nonce.hex(),'cipher':encoder.encrypt(plain).hex()})
        replacements.append((start,end,('amp_ns' if objc else 'amp_c')+'('+str(ids[plain])+')'))
    body=source
    for start,end,replacement in reversed(replacements):body=body[:start]+replacement.encode()+body[end:]
    prelude=pool_source(records,key).encode() if records else b''
    output=Path(output);output.parent.mkdir(parents=True,exist_ok=True)
    output.write_bytes(prelude+body)
    report={'source':str(source_path),'sourceSha256':hashlib.sha256(source).hexdigest(),
        'output':str(output),'protectedSha256':hashlib.sha256(prelude+body).hexdigest(),
        'bodyOffset':len(prelude),'replacementCount':len(replacements),'literalCount':len(records),
        'key':key.hex(),'literals':records,
        'replacements':[{'start':s,'end':e,'expression':r} for s,e,r in replacements]}
    output.with_suffix('.manifest.json').write_text(json.dumps(report,indent=2),encoding='utf-8')
    return report
