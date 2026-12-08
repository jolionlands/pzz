"""Generate public two-page compressed CMap regressions, offline.

Page/content physical order differs from the page tree. Pages and Info live in
an ObjStm, and content, encoding/ToUnicode CMaps and xref streams use Flate.
PDFjs@bfe4cca47de4d6d3f506dfe244fbaf26c05f99ac sources: fonts.js3767-3790,
evaluator.js3930-3956/4008-4062, cmap.js301-322. No build/test/network is used.
"""
from pathlib import Path
import struct
import zlib

root = Path(__file__).resolve().parent


def stream(data, extra=b''):
    packed = zlib.compress(data)
    return (b'<< /Filter /FlateDecode /Length ' + str(len(packed)).encode()
            + b' ' + extra + b' >>\nstream\n' + packed + b'\nendstream')


def make(name, kind, cmap, shown, encoding=None):
    buf = bytearray(b'%PDF-1.7\n%\xe2\xe3\xcf\xd3\n')
    offsets = {}

    def add(number, data):
        offsets[number] = len(buf)
        buf.extend(f'{number} 0 obj\n'.encode() + data + b'\nendobj\n')

    add(1, b'<< /Type /Catalog /Pages 2 0 R >>')
    add(2, b'<< /Type /Pages /Count 2 /Kids [3 0 R 4 0 R] /MediaBox [0 0 600 800] /Resources << /Font << /F1 5 0 R /F2 10 0 R >> >> >>')
    if kind == 'simple':
        font = b'/Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding'
    else:
        font = b'/Subtype /Type0 /BaseFont /PublicCMap /DescendantFonts [14 0 R] /Encoding ' + (b'8 0 R' if encoding else b'/Identity-H')
        add(14, b'<< /Type /Font /Subtype /CIDFontType2 /BaseFont /PublicCMap /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /FontDescriptor 15 0 R /DW 500 >>')
        add(15, b'<< /Type /FontDescriptor /FontName /PublicCMap /Flags 4 /FontBBox [0 -200 1000 1000] /ItalicAngle 0 /Ascent 800 /Descent -200 /CapHeight 700 /StemV 80 >>')
    add(5, b'<< /Type /Font ' + font + b' /ToUnicode 7 0 R >>')
    add(10, b'<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>')
    add(11, stream(b'BT /F2 12 Tf (Second page) Tj ET'))
    add(6, stream(b'BT /F1 12 Tf ' + shown + b' Tj ET'))
    add(7, stream(b'begincmap\n/CMapType 2 def\n' + cmap + b'\nendcmap'))
    if encoding:
        add(8, stream(b'begincmap\n/CMapName /PublicCodes def\n/CMapType 1 def\n' + encoding + b'\nendcmap', b'/Type /CMap /CMapName /PublicCodes /WMode 0'))
    values = [(3, b'<< /Type /Page /Parent 2 0 R /Contents 6 0 R >>'),
              (4, b'<< /Type /Page /Parent 2 0 R /Contents 11 0 R >>'),
              (9, b'<< /Title (CMap research) /Author (Public CMap fixture) >>')]
    head = bytearray()
    body = bytearray()
    for number, data in values:
        head.extend(f'{number} {len(body)} '.encode())
        body.extend(data + b'\n')
    add(12, stream(bytes(head + body), f'/Type /ObjStm /N 3 /First {len(head)}'.encode()))
    offsets[16] = len(buf)
    entries = {n: (1, offset, 0) for n, offset in offsets.items()}
    entries.update({0: (0, 0, 65535), 3: (2, 12, 0), 4: (2, 12, 1), 9: (2, 12, 2)})
    raw_xref = b''.join(struct.pack('>BIH', *entries.get(n, (0, 0, 0))) for n in range(17))
    add(16, stream(raw_xref, b'/Type /XRef /W [1 4 2] /Size 17 /Root 1 0 R /Info 9 0 R'))
    buf.extend(f'startxref\n{offsets[16]}\n%%EOF\n'.encode())
    path = root / f'web_access_pdf_cmap_{name}_fixture.pdf'
    path.write_bytes(buf)
    print(path.name, len(buf))


make('identity', 'composite', b'1 begincodespacerange <0000> <ffff> endcodespacerange\n2 beginbfchar <41> <0041> <0042> <0042> endbfchar', b'<00410042>')
make('simple', 'simple', b'2 begincodespacerange <00> <ff> <0000> <ffff> endcodespacerange\n3 beginbfchar <4142> <0058> <41> <0041> <42> <0042> endbfchar', b'(AB)')
make('custom', 'composite', b'4 beginbfchar <4181> <0058> <8142> <03a9> <41> <0041> <42> <0042> endbfchar', b'<41814242>', b'2 begincodespacerange <00> <7f> <8100> <81ff> endcodespacerange\n3 begincidchar <41> 65 <8142> 66 <42> 67 endcidchar')
make('odd_cid', 'simple', b'1 beginbfchar <41> <a9> endbfchar\n1 begincidchar <42> 65 endcidchar', b'(AB)')
make('partial', 'simple', b'1 beginbfchar <41> <03a9> endbfchar', b'(AB)')
make('empty', 'simple', b'1 begincodespacerange <00> <ff> endcodespacerange', b'(AB)')
