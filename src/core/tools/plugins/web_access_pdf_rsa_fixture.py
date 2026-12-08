"""Reproduce the public ADC JWT oracle with OpenSSL, without machine paths.

The adjacent PEM is an intentionally public, disposable RSA fixture, originally
created with `openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048`.
Its committed bytes are the input, not a reproducible random key-generation step.
No account credentials or network are used. This script accepts only that exact
public key. The claims/header follow pi-web-access@0.33.0 gemini-adc.ts:216-237;
the fixed time makes OpenSSL's PKCS#1 v1.5 SHA-256 signature deterministic.

Run `python3 web_access_pdf_rsa_fixture.py --check` to compare the generated JWT
with the committed oracle, or `--output PATH` to write the reproduced bytes.
"""
import argparse
import base64
import hashlib
import json
from pathlib import Path
import subprocess


def main():
    root = Path(__file__).resolve().parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--input-dir', type=Path, default=root)
    parser.add_argument('--output', type=Path)
    parser.add_argument('--check', action='store_true')
    args = parser.parse_args()
    key = args.input_dir / 'web_access_pdf_public_rsa_fixture.pem'
    expected_key = 'b611e24155ee3907b22da650ceacbfcdc3e899098faf7070e15a44422fff6045'
    if hashlib.sha256(key.read_bytes()).hexdigest() != expected_key:
        raise ValueError('input is not the pinned public RSA fixture')

    def b64(value):
        return base64.urlsafe_b64encode(value).rstrip(b'=')

    header = {'alg': 'RS256', 'typ': 'JWT'}
    claims = {'iss': 'public-fixture@example.invalid',
              'scope': 'https://www.googleapis.com/auth/cloud-platform',
              'aud': 'https://oauth2.googleapis.com/token',
              'iat': 1700000000, 'exp': 1700003600}
    unsigned = b'.'.join(b64(json.dumps(x, separators=(',', ':')).encode('utf-8'))
                         for x in (header, claims))
    signature = subprocess.run(
        ['openssl', 'dgst', '-sha256', '-sign', str(key)], input=unsigned,
        check=True, stdout=subprocess.PIPE).stdout
    jwt = unsigned + b'.' + b64(signature)
    expected = 'b4fd206eda0b4f5aa1b12eb513b1c3bfe47f26d4cae7f717023df706c6c30c1a'
    if hashlib.sha256(jwt).hexdigest() != expected:
        raise ValueError('OpenSSL output differs from the pinned public JWT oracle')
    if args.check:
        oracle = args.input_dir / 'web_access_pdf_public_rsa_fixture.jwt'
        if oracle.read_bytes() != jwt:
            raise ValueError('committed JWT oracle differs from reproduced bytes')
    if args.output:
        args.output.write_bytes(jwt)
    if not args.check and not args.output:
        parser.error('select --check or --output PATH')
    print('public RSA JWT SHA-256 ' + expected)


if __name__ == '__main__':
    main()
