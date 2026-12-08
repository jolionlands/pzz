"""Exercise generator validation with Python optimization enabled."""
import pathlib
import subprocess
import sys
import unittest

HERE = pathlib.Path(__file__).resolve().parent


class OptimizedValidation(unittest.TestCase):
    def run_optimized(self, body):
        prefix = "import runpy, pathlib, tempfile, types\ng = runpy.run_path(" + repr(str(HERE / "generate.py")) + ")\n"
        result = subprocess.run([sys.executable, "-O", "-c", prefix + body],
                                capture_output=True, text=True,
                                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_scalar_validation_survives_optimization(self):
        self.run_optimized("""
for cp in (-1, 0xD800, 0x110000):
    try:
        g['u24'](cp)
    except ValueError:
        continue
    raise RuntimeError('invalid scalar accepted')
""")

    def test_node_oracle_mismatch_survives_optimization(self):
        self.run_optimized("""
g['check_node'].__globals__['subprocess'].run = lambda *a, **k: types.SimpleNamespace(stdout='{"hex":"wrong"}')
try:
    g['check_node']('unused')
except ValueError:
    pass
else:
    raise RuntimeError('mismatched oracle accepted')
""")

    def test_pinned_digest_failure_survives_optimization(self):
        self.run_optimized("""
with tempfile.TemporaryDirectory() as tmp:
    cache = pathlib.Path(tmp)
    (cache / 'UnicodeData.txt').write_text('corrupted', encoding='utf-8')
    try:
        g['fetch'](cache, 'UnicodeData.txt', {'UnicodeData.txt': '0' * 64})
    except ValueError:
        pass
    else:
        raise RuntimeError('corrupt pinned data accepted')
""")

    def test_conformance_outputs_are_exclusive(self):
        self.run_optimized("""
with tempfile.TemporaryDirectory() as tmp:
    output = pathlib.Path(tmp) / 'check.zig'
    data = '@Part1\\n0041;0041;0041;0041;0041;\\n'
    if g['conformance'](data, output) != 1:
        raise RuntimeError('wrong fixture count')
    before = (output.read_bytes(), output.with_suffix('.bin').read_bytes())
    try:
        g['conformance'](data, output)
    except FileExistsError:
        pass
    else:
        raise RuntimeError('existing fixtures overwritten')
    if before != (output.read_bytes(), output.with_suffix('.bin').read_bytes()):
        raise RuntimeError('existing fixtures changed')
""")


if __name__ == "__main__":
    unittest.main()
