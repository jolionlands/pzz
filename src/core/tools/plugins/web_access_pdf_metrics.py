"""Generate an offline static lookup for PDFjs's base-font metrics.

Copyright 2012/2015 Mozilla Foundation. Apache-2.0 licensed input data:
https://www.apache.org/licenses/LICENSE-2.0
Inputs are pinned to ada343803945d977b9a1be8e72184b0422f8e5d1.
The output contains glyph widths, encoding names, standard aliases and serif
names used by evaluator.getBaseFontMetrics/buildCharCodeToWidth. No JS runs.
"""
import argparse,hashlib,json,re,struct
from pathlib import Path
p=argparse.ArgumentParser(description=__doc__)
p.add_argument('--input-dir',type=Path,required=True)
p.add_argument('--output',type=Path,default=Path(__file__).with_suffix('.bin'))
args=p.parse_args()
expected={
 'core-metrics.js':'7958e89725c43a152222d5cb6b3b6fcaa6d7995bd9bd6fe18e26d726f56a2a0c',
 'core-standard_fonts.js':'ed5e43ab3c1b28dea88b48b4d005f16e10629a644ab6502f0b340cfd4484da68',
 'core-encodings.js':'eee7b0b49fbf0c27fd1765abeea43621c23da3d1a8a592ad0e5ddfe6743658e3',
}
src={}
for name,sha in expected.items():
    data=(args.input_dir/name).read_bytes()
    assert hashlib.sha256(data).hexdigest()==sha,name
    src[name]=data.decode()
entries={}
def put(key,value):
    assert key not in entries,key
    entries[key]=value
def utf(s):return s.encode('utf8')
prop=r't(?:\.(\w+)|\["([^"]+)"\])'
def pairs(body,values):
    return [(a or b,v) for a,b,v in re.findall(prop+r'\s*=\s*('+values+r');',body)]
metrics=src['core-metrics.js'].split('const getMetrics =',1)[1].split('const getFontBasicMetrics =',1)[0]
constants=pairs(metrics.split('getLookupTableFactory(function (t) {',2)[1],r'\d+')
fonts={}
for name,width in constants:
    fonts[name]={};put(b'D'+utf(name),struct.pack('<H',int(width)))
for a,b,body in re.findall(prop+r'\s*=\s*getLookupTableFactory\(function \(t\) \{(.*?)\n  \}\);',metrics,re.S):
    name=a or b
    assert name not in fonts,name
    glyphs=dict(pairs(body,r'\d+'));fonts[name]=glyphs
    put(b'D'+utf(name),struct.pack('<H',0))
    for glyph,width in glyphs.items():put(b'M'+utf(name)+b'\0'+utf(glyph),struct.pack('<H',int(width)))
assert len(fonts)==14,list(fonts)
for factory,prefix,values in [('getStdFontMap',b'S',r'"[^"]+"'),('getSerifFonts',b'R',r'true')]:
    body=src['core-standard_fonts.js'].split('const '+factory+' =',1)[1].split('\n});',1)[0]
    for name,value in pairs(body,values):
        put(prefix+utf(name),utf(json.loads(value)) if prefix==b'S' else b'1')
encodings={}
for name,body in re.findall(r'const (\w+Encoding) = \[([\s\S]*?)\];',src['core-encodings.js']):
    glyphs=json.loads('['+body.strip().rstrip(',')+']')
    assert len(glyphs)==256,name
    encodings[name]=glyphs
    for code,glyph in enumerate(glyphs):put(b'E'+utf(name)+b'\0'+bytes([code]),utf(glyph))
assert len(encodings)==7,list(encodings)
ordered=sorted(entries.items())
head=bytearray(b'PZPDFM1\0'+struct.pack('<I',len(ordered)))
offset=12+4*len(ordered);body=bytearray()
for key,value in ordered:
    head.extend(struct.pack('<I',offset))
    record=struct.pack('<HH',len(key),len(value))+key+value
    body.extend(record);offset+=len(record)
data=bytes(head+body);args.output.write_bytes(data)
manifest={'commit':'ada343803945d977b9a1be8e72184b0422f8e5d1','inputs':expected,'entries':len(ordered),
 'fonts':{name:len(glyphs) for name,glyphs in fonts.items()},'encodings':list(encodings),
 'max_key_bytes':max(map(len,entries)),'output_bytes':len(data),'sha256':hashlib.sha256(data).hexdigest()}
args.output.with_suffix('.manifest.json').write_text(json.dumps(manifest,indent=2)+'\n')
print(json.dumps(manifest))
