"""Deterministic compressed controls for PDFjs's descriptor-absent font branch.

Public two-page documents, xref/object/CMap/content Flate streams, inherited
resources and Info metadata. No accounts, external fonts or network are used.
"""
from pathlib import Path
import struct,zlib
root=Path(__file__).resolve().parent
def stream(data,extra=b''):
    packed=zlib.compress(data)
    return b'<< /Length '+str(len(packed)).encode()+b' /Filter /FlateDecode '+extra+b' >>\nstream\n'+packed+b'\nendstream'
def make(name,descriptor=False,widths=b'',subtype=b'CIDFontType2',base=b'PublicDescriptor'):
    buf=bytearray(b'%PDF-1.7\n%\xe2\xe3\xcf\xd3\n');offsets={}
    def add(n,data):
        offsets[n]=len(buf);buf.extend(f'{n} 0 obj\n'.encode()+data+b'\nendobj\n')
    add(1,b'<< /Type /Catalog /Pages 2 0 R >>')
    add(2,b'<< /Type /Pages /Count 2 /Kids [3 0 R 4 0 R] /MediaBox [0 0 600 800] /Resources << /Font << /F1 5 0 R /F2 10 0 R >> >> >>')
    add(5,b'<< /Type /Font /Subtype /Type0 /BaseFont /'+base+b' /DescendantFonts [14 0 R] /Encoding /Identity-H /ToUnicode 7 0 R >>')
    add(14,b'<< /Type /Font /Subtype /'+subtype+b' /BaseFont /'+base+b' /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /DW 500'+(b' /FontDescriptor 15 0 R' if descriptor else b'')+widths+b' >>')
    add(15,b'<< /Type /FontDescriptor /FontName /'+base+b' /Flags 4 /FontBBox [0 -200 1000 1000] /ItalicAngle 0 /Ascent 800 /Descent -200 /CapHeight 700 /StemV 80 >>')
    add(10,b'<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>')
    add(11,stream(b'BT /F2 12 Tf (Second page) Tj ET'))
    add(6,stream(b'BT /F1 12 Tf 50 700 Td <0001> Tj ET\nBT /F1 12 Tf 50 680 Td <0002> Tj ET'))
    add(7,stream(b'begincmap\n/CMapType 2 def\n1 begincodespacerange <0000> <ffff> endcodespacerange\n2 beginbfchar <0001> <00460069007200730074> <0002> <0063006f006e00740069006e007500650073> endbfchar\nendcmap'))
    values=[(3,b'<< /Type /Page /Parent 2 0 R /Contents 6 0 R >>'),(4,b'<< /Type /Page /Parent 2 0 R /Contents 11 0 R >>'),(9,b'<< /Title (Descriptor research) /Author (Public descriptor fixture) >>')]
    head=bytearray();body=bytearray()
    for n,data in values:head.extend(f'{n} {len(body)} '.encode());body.extend(data+b'\n')
    add(12,stream(bytes(head+body),f'/Type /ObjStm /N 3 /First {len(head)}'.encode()))
    offsets[16]=len(buf);entries={n:(1,off,0) for n,off in offsets.items()};entries.update({0:(0,0,65535),3:(2,12,0),4:(2,12,1),9:(2,12,2)})
    xref=b''.join(struct.pack('>BIH',*entries.get(n,(0,0,0))) for n in range(17))
    add(16,stream(xref,b'/Type /XRef /W [1 4 2] /Size 17 /Root 1 0 R /Info 9 0 R'))
    buf.extend(f'startxref\n{offsets[16]}\n%%EOF\n'.encode())
    path=root/f'web_access_pdf_descriptor_{name}_fixture.pdf';path.write_bytes(buf);print(path.name,len(buf))
make('missing')
make('positive',descriptor=True)
make('widths',widths=b' /FirstChar 0 /Widths [0 600 600]')
make('mono',subtype=b'CIDFontType0',base=b'CourierNewPSMT')
