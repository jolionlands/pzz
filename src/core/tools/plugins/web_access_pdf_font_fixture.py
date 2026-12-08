"""Public offline fixtures for unpdf1.6.2/PDFjs5.6.205 font fallback behavior.

The generator creates compressed two-page documents with page/Info ObjStm,
Flate content/xref/CMap streams, and physical content order unlike page order.
No test, build, network, installed font, or account data is used.
"""
from pathlib import Path
import struct
import zlib
root=Path(__file__).resolve().parent

def stream(data, extra=b''):
    packed=zlib.compress(data)
    return b'<< /Length '+str(len(packed)).encode()+b' /Filter /FlateDecode '+extra+b' >>\nstream\n'+packed+b'\nendstream'

def make(name,font,shown,to_unicode=None,encoding_map=None,descendant=False,collection=b'/Registry (Adobe) /Ordering (Japan1) /Supplement 6'):
    buf=bytearray(b'%PDF-1.7\n%\xe2\xe3\xcf\xd3\n');offsets={}
    def add(n,data):
        offsets[n]=len(buf);buf.extend(f'{n} 0 obj\n'.encode()+data+b'\nendobj\n')
    add(1,b'<< /Type /Catalog /Pages 2 0 R >>')
    add(2,b'<< /Type /Pages /Count 2 /Kids [3 0 R 4 0 R] /MediaBox [0 0 600 800] /Resources << /Font << /F1 5 0 R /F2 10 0 R >> >> >>')
    if descendant:
        add(14,b'<< /Type /Font /Subtype /CIDFontType2 /BaseFont /PublicJapanese /CIDSystemInfo << '+collection+b' >> /FontDescriptor 15 0 R /DW 500 >>')
        add(15,b'<< /Type /FontDescriptor /FontName /PublicJapanese /Flags 4 /FontBBox [0 -200 1000 1000] /ItalicAngle 0 /Ascent 800 /Descent -200 /CapHeight 700 /StemV 80 >>')
    add(5,b'<< /Type /Font '+font+(b' /ToUnicode 7 0 R' if to_unicode is not None else b'')+b' >>')
    add(10,b'<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>')
    add(11,stream(b'BT /F2 12 Tf (Second page) Tj ET'))
    add(6,stream(b'BT /F1 12 Tf '+shown+b' Tj ET'))
    if to_unicode is not None:add(7,stream(b'begincmap\n/CMapType 2 def\n'+to_unicode+b'\nendcmap'))
    if encoding_map is not None:add(8,stream(b'begincmap\n/CMapType 1 def\n'+encoding_map+b'\nendcmap',b'/Type /CMap /CMapName /PublicCodeMap'))
    values=[(3,b'<< /Type /Page /Parent 2 0 R /Contents 6 0 R >>'),(4,b'<< /Type /Page /Parent 2 0 R /Contents 11 0 R >>'),(9,b'<< /Title (Font fallback research) /Author (Public font fixture) >>')]
    head=bytearray();body=bytearray()
    for n,data in values:head.extend(f'{n} {len(body)} '.encode());body.extend(data+b'\n')
    add(12,stream(bytes(head+body),f'/Type /ObjStm /N 3 /First {len(head)}'.encode()))
    offsets[16]=len(buf);entries={n:(1,off,0) for n,off in offsets.items()};entries.update({0:(0,0,65535),3:(2,12,0),4:(2,12,1),9:(2,12,2)})
    xref=b''.join(struct.pack('>BIH',*entries.get(n,(0,0,0))) for n in range(17))
    add(16,stream(xref,b'/Type /XRef /W [1 4 2] /Size 17 /Root 1 0 R /Info 9 0 R'))
    buf.extend(f'startxref\n{offsets[16]}\n%%EOF\n'.encode())
    path=root/f'web_access_pdf_font_{name}_fixture.pdf';path.write_bytes(buf);print(path.name,len(buf))

simple=b'/Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding'
identity=b'/Subtype /Type0 /BaseFont /PublicJapanese /DescendantFonts [14 0 R] /Encoding /Identity-H'
japanese=b'1 begincodespacerange <0000> <ffff> endcodespacerange\n2 beginbfchar <3042> <3042> <3044> <3044> endbfchar'
make('controls',simple,b'<004101421f438144>')
make('notdef',b'/Subtype /Type1 /BaseFont /Helvetica /Encoding << /BaseEncoding /WinAnsiEncoding /Differences [0 /.notdef 65 /.notdef 128 /.notdef] >>',b'<004180>')
make('named_encoding',b'/Subtype /Type0 /BaseFont /PublicJapanese /DescendantFonts [14 0 R] /Encoding /UniJIS-UCS2-H',b'<30423044>',japanese,descendant=True)
make('builtin_usecmap',b'/Subtype /Type0 /BaseFont /PublicJapanese /DescendantFonts [14 0 R] /Encoding 8 0 R',b'<30423044>',japanese,b'/UniJIS-UCS2-H usecmap',True)
make('named_tounicode',identity+b' /ToUnicode /Adobe-Japan1-UCS2',b'<30423044>',descendant=True)
make('collection',identity,b'<30423044>',descendant=True)
make('explicit_japanese',identity,b'<30423044>',japanese,descendant=True)
make('surrogates',simple,b'(ABCD)',b'4 beginbfchar <41> <d800> <42> <dc00> <43> <d800> <44> <0041> endbfchar')
make('lone_surrogates',simple,b'<414342>',b'3 begincidchar <41> 55296 <42> 56320 <43> 65 endcidchar')
make('custom_identity',b'/Subtype /Type0 /BaseFont /PublicJapanese /DescendantFonts [14 0 R] /Encoding 8 0 R',b'<00410042>',encoding_map=b'1 begincodespacerange <0000> <ffff> endcodespacerange\n2 begincidchar <0041> 17 <0042> 18 endcidchar',descendant=True,collection=b'/Registry (Public) /Ordering (Identity) /Supplement 0')
