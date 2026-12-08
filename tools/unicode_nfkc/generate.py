#!/usr/bin/env python3
"""Generate pure-Zig NFKC tables from pinned Unicode 17.0 UCD files.

No Python unicodedata or platform normalization is used. The optional Node check
only calls String.prototype.normalize on the module's chosen fixture strings.
"""
import argparse
import hashlib
import json
import pathlib
import re
import struct
import subprocess
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parents[2]
HERE = pathlib.Path(__file__).resolve().parent
URL = "https://www.unicode.org/Public/17.0.0/ucd/"
FILES = ("UnicodeData.txt", "DerivedNormalizationProps.txt", "NormalizationTest.txt")


def require(condition, message):
    if not condition:
        raise ValueError(message)


def u24(value):
    require(0 <= value < 0x110000 and not 0xD800 <= value <= 0xDFFF,
            "invalid Unicode scalar")
    return value.to_bytes(3, "little")


def fetch(cache, name, pins):
    path = cache / name
    if not path.exists():
        path.write_bytes(urllib.request.urlopen(URL + name).read())
    data = path.read_bytes()
    digest = hashlib.sha256(data).hexdigest()
    if name in pins and pins[name] != digest:
        raise ValueError(f"SHA256 mismatch: {name}: {digest}")
    return data.decode("utf-8"), digest


def generate(unicode_data, derived):
    mappings, canonical, classes = {}, {}, {}
    for line in unicode_data.splitlines():
        fields = line.split(";")
        cp, ccc = int(fields[0], 16), int(fields[3])
        if ccc:
            # All nonzero CCC records are individual code points in this UCD.
            require(not fields[1].endswith(", First>"), "unexpected combining-class range")
            classes[cp] = ccc
        mapping = fields[5].split()
        if mapping:
            compatibility = mapping[0].startswith("<")
            if compatibility:
                mapping = mapping[1:]
            values = tuple(int(v, 16) for v in mapping)
            mappings[cp] = values
            if not compatibility:
                canonical[cp] = values
    excluded = set()
    for line in derived.splitlines():
        parts = line.split("#")[0].strip().split(";")
        if len(parts) < 2 or parts[1].strip() != "Full_Composition_Exclusion":
            continue
        bounds = parts[0].strip().split("..")
        first, last = int(bounds[0], 16), int(bounds[-1], 16)
        excluded.update(range(first, last + 1))

    def expand(cp, ancestors=()):
        require(cp not in ancestors, "decomposition cycle")
        if 0xAC00 <= cp < 0xD7A4:
            s = cp - 0xAC00
            return (0x1100 + s // 588, 0x1161 + s % 588 // 28) + ((0x11A7 + s % 28,) if s % 28 else ())
        if cp not in mappings:
            return (cp,)
        return sum((expand(v, ancestors + (cp,)) for v in mappings[cp]), ())

    pool, decomps = [], bytearray()
    for cp in sorted(mappings):
        values = expand(cp)
        require(len(pool) < 65536 and len(values) < 256, "decomposition table field overflow")
        decomps += u24(cp) + struct.pack("<HB", len(pool), len(values))
        pool.extend(values)
    compositions = sorted((values[0], values[1], cp)
                          for cp, values in canonical.items()
                          if len(values) == 2 and cp not in excluded)
    require(len({(a, b) for a, b, _ in compositions}) == len(compositions),
            "duplicate composition pair")
    require(all(classes.get(a, 0) == 0 for a, _, _ in compositions),
            "composition pair has nonstarter first scalar")
    header = b"NFKC170\0" + struct.pack("<IIII", len(classes), len(mappings), len(pool), len(compositions))
    return (header + b"".join(u24(cp) + bytes([ccc]) for cp, ccc in sorted(classes.items()))
            + decomps + b"".join(u24(cp) for cp in pool)
            + b"".join(u24(a) + u24(b) + u24(cp) for a, b, cp in compositions)), {
                "classes": len(classes), "decompositions": len(mappings),
                "decomposition_scalars": len(pool), "compositions": len(compositions)}


def conformance(text, output):
    # Tiny temporary Zig root plus a binary fixture keeps compiler memory bounded.
    binary = bytearray()
    count = 0
    part = None
    part1 = []
    for line in text.splitlines():
        body = line.split("#")[0].strip()
        if body.startswith("@"):
            part = body
            continue
        if not body:
            continue
        fields = body.split(";")[:5]
        values = [tuple(int(v, 16) for v in field.split()) for field in fields]
        if part == "@Part1":
            require(len(values[0]) == 1, "invalid Part1 scalar fixture")
            part1.append(values[0][0])
        for scalars in values:
            utf8 = "".join(chr(cp) for cp in scalars).encode("utf-8")
            binary += struct.pack("<H", len(utf8)) + utf8
        count += 1
    listed_at = len(binary)
    require(len(set(part1)) == len(part1), "duplicate Part1 scalar fixture")
    binary += b"".join(u24(cp) for cp in sorted(part1))
    fixture = output.with_suffix(".bin")
    template = (HERE / "conformance.zig.in").read_text(encoding="utf-8")
    for key, value in {"FILE": fixture.name, "ROWS": count,
                       "LISTED_AT": listed_at, "LISTED_COUNT": len(part1)}.items():
        template = template.replace("@" + key + "@", str(value))
    with fixture.open("xb") as file:
        file.write(binary)
    try:
        with output.open("x", encoding="utf-8", newline="\n") as file:
            file.write(template)
    except BaseException:
        fixture.unlink()
        raise
    print(json.dumps({"conformance_fixture_sha256": hashlib.sha256(binary).hexdigest(),
                      "conformance_fixture_bytes": len(binary), "part1_scalars": len(part1)}))
    return count


def check_node(executable):
    source = (ROOT / "src/core/unicode_nfkc.zig").read_text(encoding="utf-8")
    body = source.split("const fixture_inputs =", 1)[1].split("};", 1)[0]
    inputs = []
    for quoted in re.findall(r'"((?:[^"\\]|\\.)*)"', body):
        quoted = re.sub(r"\\u\{([0-9a-f]+)\}", lambda m: chr(int(m[1], 16)), quoted)
        inputs.append(re.sub(r"\\(r|n|x[0-9a-f]{2})", lambda m: {"r": "\r", "n": "\n"}.get(m[1], chr(int(m[1][1:], 16)) if m[1].startswith("x") else ""), quoted))
    script = ('const fs=require("node:fs"); const xs=JSON.parse(fs.readFileSync(0,"utf8")); '
              'if(process.versions.unicode!=="17.0") throw Error("wrong Unicode version"); '
              'console.log(JSON.stringify({versions:process.versions,inputs:xs,'
              'hex:xs.map(x=>Buffer.from(x.normalize("NFKC")).toString("hex")).join(";")+";"},null,2));')
    result = subprocess.run([executable, "-e", script], input=json.dumps(inputs),
                            text=True, encoding="utf-8", capture_output=True, check=True,
                            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
    parsed = json.loads(result.stdout)
    expected = re.search(r'\\\\  "([;0-9a-f]+)"', source)[1]
    require(parsed["hex"] == expected, "Node normalization fixture mismatch")
    return parsed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache", type=pathlib.Path, default=ROOT / ".superpowers/sdd/unicode17")
    parser.add_argument("--conformance-root", type=pathlib.Path)
    parser.add_argument("--node", help="Optional Node executable; Unicode 17.0 required")
    parser.add_argument("--bootstrap-pins", action="store_true", help="Explicitly initialize SHA pins on first import")
    args = parser.parse_args()
    args.cache.mkdir(parents=True, exist_ok=True)
    pin_path = HERE / "sources.json"
    pins = json.loads(pin_path.read_text())["sha256"] if pin_path.exists() else {}
    if not pins and not args.bootstrap_pins:
        parser.error("sources.json required; initialize deliberately with --bootstrap-pins")
    if pins and set(pins) != set(FILES):
        parser.error("sources.json must pin every required UCD file")
    sources, digests = {}, {}
    for name in FILES:
        sources[name], digests[name] = fetch(args.cache, name, pins)
    binary, counts = generate(sources[FILES[0]], sources[FILES[1]])
    (ROOT / "src/core/unicode_nfkc_data.bin").write_bytes(binary)
    rows = sum(1 for line in sources[FILES[2]].splitlines() if line.split("#")[0].strip() and not line.startswith("@"))
    provenance = {"unicode": "17.0.0", "ucd_url": URL, "sha256": digests,
                  "table_sha256": hashlib.sha256(binary).hexdigest(),
                  "table_bytes": len(binary), "counts": counts, "normalization_test_rows": rows}
    pin_path.write_text(json.dumps(provenance, indent=2) + "\n", encoding="utf-8", newline="\n")
    if args.conformance_root:
        written_rows = conformance(sources[FILES[2]], args.conformance_root)
        require(written_rows == rows, "conformance fixture row count mismatch")
    if args.node:
        (args.cache / "node-fixtures.json").write_text(json.dumps(check_node(args.node), indent=2) + "\n", encoding="utf-8")
    print(json.dumps(provenance, indent=2))


if __name__ == "__main__":
    main()
