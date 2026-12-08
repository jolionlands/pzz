"""Public deterministic incremental PDFs: xref-selected plain/compressed replacements.

PDF 1.7 xref stream entries use W=[1,4,2]. Both revisions remain physically in
one file; extraction must follow the latest startxref and Prev, not scan order.
This generator performs no build, test, external call, or credential access.
"""
from pathlib import Path
import struct,zlib
root=Path(__file__).parent

def stream(data, extra=b''):
    data=zlib.compress(data)
    return b'<< /Filter /FlateDecode /Length '+str(len(data)).encode()+b' '+extra+b' >>\nstream\n'+data+b'\nendstream'

def text(s):
    return stream(b'BT /F1 12 Tf 40 700 Td ('+s+b') Tj ET')

def add(buf, offsets, n, data):
    offsets[n]=len(buf)
    buf.extend(str(n).encode()+b' 0 obj\n'+data+b'\nendobj\n')

def members(values):
    header=bytearray(); body=bytearray()
    for n,v in values:
        header.extend(f'{n} {len(body)} '.encode()); body.extend(v+b'\n')
    return stream(bytes(header+body),f'/Type /ObjStm /N {len(values)} /First {len(header)}'.encode())

def xref_stream(buf, offsets, n, entries, size, prev=None):
    offsets[n]=len(buf)
    entries[n]=(1,offsets[n],0)
    # Recompute ranges after adding the cross-reference stream's own entry.
    keys=sorted(entries); groups=[]
    for key in keys:
        if groups and groups[-1][-1]+1==key: groups[-1].append(key)
        else: groups.append([key])
    index=' '.join(f'{g[0]} {len(g)}' for g in groups)
    data=b''.join(struct.pack('>BIH',*entries[key]) for key in keys)
    extra=f'/Type /XRef /W [1 4 2] /Index [{index}] /Size {size} /Root 1 0 R /Info 6 0 R'.encode()
    if prev is not None: extra+=f' /Prev {prev}'.encode()
    add(buf,offsets,n,stream(data,extra))
    buf.extend(f'startxref\n{offsets[n]}\n%%EOF\n'.encode())
    return offsets[n]

old_page=b'<< /Type /Page /Parent 2 0 R /Contents 5 0 R >>'
new_page=b'<< /Type /Page /Parent 2 0 R /Contents 8 0 R >>'
old_info=b'<< /Title (Old revision) /Author (Old public author) >>'
new_info=b'<< /Title (Current revision) /Author (Current public author) >>'

def common(buf, offsets):
    for n,data in [(1,b'<< /Type /Catalog /Pages 2 0 R >>'),(2,b'<< /Type /Pages /Count 1 /Kids [3 0 R] /MediaBox [0 0 600 800] /Resources << /Font << /F1 4 0 R >> >> >>'),(4,b'<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>'),(5,text(b'OLD STALE PDF TEXT'))]:
        add(buf,offsets,n,data)

buf=bytearray(b'%PDF-1.7\n%\xe2\xe3\xcf\xd3\n'); offsets={}; common(buf,offsets)
add(buf,offsets,3,old_page); add(buf,offsets,6,old_info)
prev=len(buf); buf.extend(b'xref\n0 7\n0000000000 65535 f \n')
for n in range(1,7): buf.extend(f'{offsets[n]:010d} 00000 n \n'.encode())
buf.extend(f'trailer\n<< /Size 7 /Root 1 0 R /Info 6 0 R >>\nstartxref\n{prev}\n%%EOF\n'.encode())
add(buf,offsets,7,members([(3,new_page),(6,new_info)])); add(buf,offsets,8,text(b'CURRENT UPDATED PDF TEXT'))
xref_stream(buf,offsets,9,{3:(2,7,0),6:(2,7,1),7:(1,offsets[7],0),8:(1,offsets[8],0)},10,prev)
(root/'web_access_pdf_incremental_compressed_fixture.pdf').write_bytes(buf)

buf=bytearray(b'%PDF-1.7\n%\xe2\xe3\xcf\xd3\n'); offsets={}; common(buf,offsets)
add(buf,offsets,7,members([(3,old_page),(6,old_info)]))
entries={n:(1,off,0) for n,off in offsets.items()}; entries.update({0:(0,0,65535),3:(2,7,0),6:(2,7,1),8:(0,0,0)})
prev=xref_stream(buf,offsets,9,entries,10)
add(buf,offsets,3,new_page); add(buf,offsets,6,new_info); add(buf,offsets,8,text(b'CURRENT UPDATED PDF TEXT'))
entries={n:(1,offsets[n],0) for n in (3,6,8)}
xref_stream(buf,offsets,10,entries,11,prev)
(root/'web_access_pdf_incremental_plain_fixture.pdf').write_bytes(buf)

# An unindexed later physical definition must not displace the xref-selected one.
# This is still part of the same increment: final xref points at the first 3 obj.
buf=bytearray(b'%PDF-1.7\n%\xe2\xe3\xcf\xd3\n'); offsets={}; common(buf,offsets)
add(buf,offsets,3,new_page); add(buf,offsets,6,new_info); add(buf,offsets,8,text(b'CURRENT UPDATED PDF TEXT'))
chosen=offsets[3]; add(buf,offsets,3,old_page); offsets[3]=chosen
entries={n:(1,off,0) for n,off in offsets.items()}; entries[0]=(0,0,65535)
xref_stream(buf,offsets,9,entries,10)
(root/'web_access_pdf_xref_selected_fixture.pdf').write_bytes(buf)

# Graphics text state survives nested q/Q and boundaries between Contents.
buf=bytearray(b'%PDF-1.7\n%\xe2\xe3\xcf\xd3\n'); offsets={}
for n,data in [
    (1,b'<< /Type /Catalog /Pages 2 0 R >>'),
    (2,b'<< /Type /Pages /Count 1 /Kids [3 0 R] /MediaBox [0 0 600 800] /Resources << /Font << /F1 4 0 R /F2 6 0 R /F3 7 0 R >> >> >>'),
    (3,b'<< /Type /Page /Parent 2 0 R /Contents [5 0 R 8 0 R 9 0 R] >>'),
    (4,b'<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>'),
    (6,b'<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding << /BaseEncoding /WinAnsiEncoding /Differences [65 /B] >> >>'),
    (7,b'<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding << /BaseEncoding /WinAnsiEncoding /Differences [65 /C] >> >>'),
    (5,stream(b'BT /F1 12 Tf (A) Tj ET q BT /F2 12 Tf (A) Tj ET q BT /F3 12 Tf (A) Tj ET')),
    (8,stream(b'Q BT (A) Tj ET Q')),
    (9,stream(b'BT (A) Tj ET')),
]: add(buf,offsets,n,data)
entries={n:(1,off,0) for n,off in offsets.items()}; entries[0]=(0,0,65535)
# This fixture has no Info: its font object 6 must not be treated as metadata.
offsets[10]=len(buf)
data=b''.join(struct.pack('>BIH',*(entries[n] if n in entries else (1,offsets[10],0))) for n in range(11))
add(buf,offsets,10,stream(data,b'/Type /XRef /W [1 4 2] /Size 11 /Root 1 0 R'))
buf.extend(f'startxref\n{offsets[10]}\n%%EOF\n'.encode())
(root/'web_access_pdf_saved_font_fixture.pdf').write_bytes(buf)

# The pinned wrapper intentionally writes metadata for a real all-empty page.
buf=bytearray(b'%PDF-1.7\n%\xe2\xe3\xcf\xd3\n'); offsets={}
for n,data in [
    (1,b'<< /Type /Catalog /Pages 2 0 R >>'),
    (2,b'<< /Type /Pages /Count 1 /Kids [3 0 R] /MediaBox [0 0 600 800] >>'),
    (3,b'<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>'),
    (4,stream(b'q 0 0 20 20 re f Q')),
    (6,b'<< /Title (Scanned public) /Author (Public fixture) >>'),
]: add(buf,offsets,n,data)
entries={n:(1,off,0) for n,off in offsets.items()}; entries[0]=(0,0,65535)
xref_stream(buf,offsets,7,entries,8)
(root/'web_access_pdf_empty_fixture.pdf').write_bytes(buf)
for p in sorted(root.glob('web_access_pdf_*fixture.pdf')): print(p.name,p.stat().st_size)

# Repair regressions. A valid xref selects current compressed members. A full
# PDFjs indexObjects rebuild instead indexes physical objects before xref streams.
def repair_current(name, edit=None, prev_ref=False, encrypted=False, bad_start=False, bad_width=False, self_contained=False, plain_page=False, prev_kind=None):
    buf=bytearray(b'%PDF-1.7\n%\xe2\xe3\xcf\xd3\n'); offsets={}; common(buf,offsets)
    add(buf,offsets,3,old_page); add(buf,offsets,6,old_info)
    prev=len(buf); buf.extend(b'xref\n0 7\n0000000000 65535 f \n')
    for n in range(1,7): buf.extend(f'{offsets[n]:010d} 00000 n \n'.encode())
    encrypt=b' /Encrypt << /Filter /Standard /V 1 /R 2 >>' if encrypted else b''
    buf.extend(b'trailer\n<< /Size 7 /Root 1 0 R /Info 6 0 R'+encrypt+b' >>\n'+f'startxref\n{prev}\n%%EOF\n'.encode())
    values=[(3,new_page),(6,new_info)]
    if prev_kind=='compressed': values.append((12,str(prev).encode()))
    add(buf,offsets,7,members(values)); add(buf,offsets,8,text(b'CURRENT UPDATED PDF TEXT'))
    entries={3:(2,7,0),6:(2,7,1),7:(1,offsets[7],0),8:(1,offsets[8],0)}
    if prev_kind:
        if prev_kind=='compressed': entries[12]=(2,7,2)
        else:
            add(buf,offsets,12,str(prev).encode()+(b' 0 R' if prev_kind=='nested' else b''))
            entries[12]=(1,offsets[12],0)
    if plain_page:
        add(buf,offsets,3,new_page); add(buf,offsets,6,new_info)
        entries.update({n:(1,offsets[n],0) for n in (3,6)})
    if self_contained: entries.update({n:(1,offsets[n],0) for n in (1,2,4,5)})
    if edit: edit(entries)
    last=xref_stream(buf,offsets,9,entries,13 if prev_kind else 10,'12 0 R' if prev_kind else f'{prev} 0 R' if prev_ref else prev)
    if bad_start:
        needle=f'startxref\n{last}\n'.encode(); at=buf.rfind(needle)
        buf[at:at+len(needle)]=f'startxref\n{last+3}\n'.encode()
    if bad_width:
        at=buf.find(b'/W [1 4 2]',last); assert at!=-1
        buf[at:at+10]=b'/W [1 4 3]'
    (root/name).write_bytes(buf)
repair_current('web_access_pdf_repair_offset_fixture.pdf',lambda e:e.update({8:(1,e[8][1]+3,0)}))
repair_current('web_access_pdf_repair_generation_fixture.pdf',lambda e:e.update({8:(1,e[8][1],17)}))
repair_current('web_access_pdf_repair_index_fixture.pdf',lambda e:e.update({3:(2,7,1)}))
repair_current('web_access_pdf_repair_owner_fixture.pdf',lambda e:e.update({3:(2,99,0)}))
repair_current('web_access_pdf_repair_start_fixture.pdf',bad_start=True)
repair_current('web_access_pdf_repair_width_fixture.pdf',bad_width=True)
repair_current('web_access_pdf_prev_reference_fixture.pdf',prev_ref=True)
repair_current('web_access_pdf_older_encryption_fixture.pdf',encrypted=True)

# A Form XObject inherits the caller's selected font. Its nested q/Q restores
# that inherited decoder, while changes inside either form do not escape Do.
buf=bytearray(b'%PDF-1.7\n%\xe2\xe3\xcf\xd3\n'); offsets={}
for n,data in [
 (1,b'<< /Type /Catalog /Pages 2 0 R >>'),
 (2,b'<< /Type /Pages /Count 1 /Kids [3 0 R] /MediaBox [0 0 600 800] /Resources << /Font << /F1 4 0 R >> /XObject << /Outer 7 0 R >> >> >>'),
 (3,b'<< /Type /Page /Parent 2 0 R /Contents 5 0 R >>'),
 (4,b'<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding << /BaseEncoding /WinAnsiEncoding /Differences [65 /B] >> >>'),
 (6,b'<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding << /BaseEncoding /WinAnsiEncoding /Differences [65 /C] >> >>'),
 (5,stream(b'BT /F1 12 Tf (A) Tj ET /Outer Do BT (A) Tj ET')),
 (7,stream(b'BT (A) Tj ET q BT /F2 12 Tf (A) Tj ET Q /Inner Do BT (A) Tj ET',b'/Type /XObject /Subtype /Form /BBox [0 0 600 800] /Resources << /Font << /F2 6 0 R >> /XObject << /Inner 8 0 R >> >>')),
 (8,stream(b'BT (A) Tj ET',b'/Type /XObject /Subtype /Form /BBox [0 0 600 800]')),
]:add(buf,offsets,n,data)
entries={n:(1,off,0) for n,off in offsets.items()}; entries[0]=(0,0,65535)
xref_stream(buf,offsets,9,entries,10)
# Object 6 is a font, not an Info dictionary; remove the unused Info reference.
buf=buf.replace(b'/Info 6 0 R ',b'')
(root/'web_access_pdf_inherited_form_fixture.pdf').write_bytes(buf)

repair_current('web_access_pdf_missing_xref_fixture.pdf')
p=root/'web_access_pdf_missing_xref_fixture.pdf'
p.write_bytes(p.read_bytes().replace(b'startxref',b'damagedxr'))
repair_current('web_access_pdf_free_entry_fixture.pdf',lambda e:e.update({3:(0,0,0)}))

# Genuine generation 1 remains authoritative while another entry is repaired.
buf=bytearray(b'%PDF-1.7\n%\xe2\xe3\xcf\xd3\n'); offsets={}; common(buf,offsets)
add(buf,offsets,3,old_page); add(buf,offsets,6,old_info)
prev=len(buf);buf.extend(b'xref\n0 7\n0000000000 65535 f \n')
for n in range(1,7):buf.extend(f'{offsets[n]:010d} 00000 n \n'.encode())
buf.extend(f'trailer\n<< /Size 7 /Root 1 0 R /Info 6 0 R >>\nstartxref\n{prev}\n%%EOF\n'.encode())
add(buf,offsets,2,b'<< /Type /Pages /Count 1 /Kids [3 1 R] /MediaBox [0 0 600 800] /Resources << /Font << /F1 4 0 R >> >> >>')
offsets[3]=len(buf);buf.extend(b'3 1 obj\n'+new_page+b'\nendobj\n')
add(buf,offsets,6,new_info);add(buf,offsets,8,text(b'CURRENT UPDATED PDF TEXT'))
xref_stream(buf,offsets,10,{2:(1,offsets[2],0),3:(1,offsets[3],1),6:(1,offsets[6],0),8:(1,offsets[8]+3,0)},11,prev)
(root/'web_access_pdf_selected_generation_fixture.pdf').write_bytes(buf)

# Full-recovery cases, source: PDFjs xref.js indexObjects at immutable
# bfe4cca47de4d6d3f506dfe244fbaf26c05f99ac. No startxref intentionally.
def recovery_base():
    b=bytearray(b'%PDF-1.7\n%\xe2\xe3\xcf\xd3\n'); o={}; common(b,o)
    add(b,o,3,old_page); add(b,o,6,old_info)
    return b,o

def trailer(b, extra=b''):
    b.extend(b'trailer\n<< /Root 1 0 R /Info 6 0 R '+extra+b' >>\nstartxref\n0\n%%EOF\n')

buf,offsets=recovery_base()
add(buf,offsets,3,new_page); add(buf,offsets,6,new_info); add(buf,offsets,8,text(b'CURRENT UPDATED PDF TEXT'))
trailer(buf)
(root/'web_access_pdf_recovery_same_generation_fixture.pdf').write_bytes(buf)

buf,offsets=recovery_base()
buf.extend(b'3 1 obj\n'+new_page+b'\nendobj\n')
add(buf,offsets,8,text(b'CURRENT UPDATED PDF TEXT')); trailer(buf)
(root/'web_access_pdf_recovery_other_generation_fixture.pdf').write_bytes(buf)

buf=bytearray(b'%PDF-1.7\n%\xe2\xe3\xcf\xd3\n'); offsets={}; common(buf,offsets)
add(buf,offsets,7,members([(3,old_page),(6,old_info)]))
entries={n:(1,off,0) for n,off in offsets.items()}; entries.update({0:(0,0,65535),3:(2,7,0),6:(2,7,1)})
prev=xref_stream(buf,offsets,9,entries,10)
add(buf,offsets,10,members([(3,new_page),(6,new_info)])); add(buf,offsets,8,text(b'CURRENT UPDATED PDF TEXT'))
xref_stream(buf,offsets,11,{3:(2,10,0),6:(2,10,1),10:(1,offsets[10],0),8:(1,offsets[8],0)},12,prev)
buf=buf.replace(b'startxref',b'damagedxr')
(root/'web_access_pdf_recovery_stream_order_fixture.pdf').write_bytes(buf)

buf,offsets=recovery_base(); add(buf,offsets,12,new_info)
trailer(buf,b'/ID [(first) (first)]')
buf.extend(b'trailer\n<< /Root 1 0 R /Info 12 0 R >>\nstartxref\n0\n%%EOF\n')
(root/'web_access_pdf_recovery_first_id_fixture.pdf').write_bytes(buf)

buf,offsets=recovery_base(); add(buf,offsets,12,new_info)
trailer(buf)
buf.extend(b'trailer\n<< /Root 1 0 R /Info 12 0 R >>\nstartxref\n0\n%%EOF\n')
buf.extend(b'trailer\n<< /Root 99 0 R /Info 6 0 R /ID [(bad)] >>\nstartxref\n0\n%%EOF\n')
(root/'web_access_pdf_recovery_last_valid_fixture.pdf').write_bytes(buf)

buf,offsets=recovery_base(); add(buf,offsets,12,new_info)
add(buf,offsets,20,b'<< /Type /Catalog /Pages 21 0 R >>')
add(buf,offsets,21,b'<< /Type /Pages /Count 1 /Kids [3 0 R] /Resources << /Font << /F1 4 0 R >> >> >>')
add(buf,offsets,2,b'<< /Type /Pages /Count /unknown /Kids [3 0 R] /Resources << /Font << /F1 4 0 R >> >> >>')
trailer(buf,b'/ID [(bad-count)]')
buf.extend(b'trailer\n<< /Root 20 0 R /Info 12 0 R /ID [(good-count)] >>\nstartxref\n0\n%%EOF\n')
(root/'web_access_pdf_recovery_count_fixture.pdf').write_bytes(buf)

buf,offsets=recovery_base()
buf.extend(b'trailer\n<< /Root 1 1 R /Info 6 0 R /ID [(fallback)] >>\n')
(root/'web_access_pdf_recovery_generation_fallback_fixture.pdf').write_bytes(buf)

buf,offsets=recovery_base(); add(buf,offsets,12,new_info)
add(buf,offsets,9,b'<< /Root 1 0 R /Info 6 0 R >>')
add(buf,offsets,15,b'<< /Root 1 0 R /Info 12 0 R >>')
(root/'web_access_pdf_recovery_root_dictionary_fixture.pdf').write_bytes(buf)

# A malformed older stream must not force indexObjects once a newer topDict is
# valid: readXRef catches that older section's error and returns its topDict.
repair_current('web_access_pdf_recovery_older_bad_fixture.pdf',self_contained=True)
p=root/'web_access_pdf_recovery_older_bad_fixture.pdf'; buf=bytearray(p.read_bytes())
# Corrupt the old table while retaining its offset and the latest valid stream.
at=buf.index(b'xref\n0 7\n'); buf[at:at+4]=b'bad!'
p.write_bytes(buf)

repair_current('web_access_pdf_recovery_page_offset_fixture.pdf',lambda e:e.update({3:(1,e[3][1]+3,0)}),plain_page=True)
repair_current('web_access_pdf_recovery_page_generation_fixture.pdf',lambda e:e.update({3:(1,e[3][1],17)}),plain_page=True)

# Genuine generation 1 with valid content; the old selected_generation fixture
# deliberately retains its damaged content-stream offset as a failure case.
p=root/'web_access_pdf_selected_generation_fixture.pdf'; buf=p.read_bytes()
# Rebuild from its public structure rather than editing compressed binary data.
buf=bytearray(b'%PDF-1.7\n%\xe2\xe3\xcf\xd3\n'); offsets={}; common(buf,offsets)
add(buf,offsets,2,b'<< /Type /Pages /Count 1 /Kids [3 1 R] /MediaBox [0 0 600 800] /Resources << /Font << /F1 4 0 R >> >> >>')
offsets[3]=len(buf);buf.extend(b'3 1 obj\n'+new_page+b'\nendobj\n')
add(buf,offsets,6,new_info);add(buf,offsets,8,text(b'CURRENT UPDATED PDF TEXT'))
entries={n:(1,off,1 if n==3 else 0) for n,off in offsets.items()};entries[0]=(0,0,65535)
xref_stream(buf,offsets,10,entries,11)
(root/'web_access_pdf_recovery_selected_generation_fixture.pdf').write_bytes(buf)

repair_current('web_access_pdf_recovery_prev_indirect_fixture.pdf',prev_kind='plain')
repair_current('web_access_pdf_recovery_prev_compressed_fixture.pdf',prev_kind='compressed')
repair_current('web_access_pdf_recovery_prev_nested_fixture.pdf',prev_kind='nested')

# The first normal read decodes ObjStm7 before discovering bad Root99. Recovery
# selects that same compressed stream through xref9: its buffer must be reused.
buf=bytearray(b'%PDF-1.7\n%\xe2\xe3\xcf\xd3\n');offsets={};common(buf,offsets)
prev=len(buf);buf.extend(b'xref\n0 7\n0000000000 65535 f \n')
for n in range(1,7):buf.extend(f'{offsets[n]:010d} 00000 n \n'.encode() if n in offsets else b'0000000000 00000 f \n')
buf.extend(f'trailer\n<< /Size 7 /Root 1 0 R /Info 6 0 R >>\nstartxref\n{prev}\n%%EOF\n'.encode())
add(buf,offsets,7,members([(3,new_page),(6,new_info)]));add(buf,offsets,8,text(b'CURRENT UPDATED PDF TEXT'))
last=xref_stream(buf,offsets,9,{3:(2,7,0),6:(2,7,1),7:(1,offsets[7],0),8:(1,offsets[8],0)},10,prev)
buf[last:]=buf[last:].replace(b'/Root 1 0 R',b'/Root 99 0 R')
(root/'web_access_pdf_recovery_replay_stream_fixture.pdf').write_bytes(buf)

repair_current('web_access_pdf_recovery_missing_root_fixture.pdf')
p=root/'web_access_pdf_recovery_missing_root_fixture.pdf'; buf=bytearray(p.read_bytes())
at=buf.index(b'xref\n0 7\n'); buf[at:at+4]=b'bad!'
p.write_bytes(buf)
