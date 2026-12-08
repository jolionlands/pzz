#!/usr/bin/env python3
"""Tests of the two gate record scripts, full_gate.sh and full_gate.ps1, against the same logs.
Each script is tested where its shell exists (bash; powershell or pwsh). No compiler is run:
the run mode is driven with a stand-in for zig.

    python tools/ci/test_gate.py
"""
import hashlib
import io
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
TREE = '0123456789abcdef0123456789abcdef01234567'
BASH = shutil.which('bash')
POWERSHELL = shutil.which('powershell') or shutil.which('pwsh')
GIT = shutil.which('git')

GREEN_LOG = '''test
+- run test success 21ms MaxRSS:6M
Build Summary: 33/33 steps succeeded; 10948/11432 tests passed (484 skipped)
test success
+- run test success 21ms MaxRSS:6M
+- run test 6724 pass, 268 skip (6992 total) 21m MaxRSS:698M
+- run test 4224 pass, 216 skip (4440 total) 11m MaxRSS:269M
'''
# A failing run prints the failing binary's line twice: with the failure, and in the step tree.
RED_LOG = '''test
+- run test 19 pass, 8 skip, 1 fail (28 total)
error: 'app.cli.test.something' failed:
Build Summary: 31/33 steps succeeded (1 failed); 19/28 tests passed (8 skipped, 1 failed)
test transitive failure
+- run test 19 pass, 8 skip, 1 fail (28 total)
'''
# The full Linux run of plan batch 2 at 59c387c: one test ended with a signal.
CRASH_LOG = '''test
+- run test 6742 pass, 268 skip, 1 crash (7011 total)
error: 'app.p08_cli_test.test.P08 gemini-cli' terminated with signal ABRT with stderr:
Build Summary: 31/33 steps succeeded (1 failed); 10983/11468 tests passed (484 skipped, 1 crashed)
test transitive failure
+- run test 6742 pass, 268 skip, 1 crash (7011 total)
+- run test 4241 pass, 216 skip (4457 total) 11m MaxRSS:271M
'''
LEAK_LOG = '''Build Summary: 3/3 steps succeeded; 30/30 tests passed (1 leaked)
+- run test 30 pass, 1 leak (30 total) 1s
'''
COMPILE_ERROR_LOG = '''src/app/cli.zig:10:5: error: expected type 'u8', found 'bool'
error: the following command failed with 1 compilation errors:
'''
SMALL_LOG = '''Build Summary: 3/3 steps succeeded; 20/28 tests passed (8 skipped)
+- run test 20 pass, 8 skip (28 total) 1s
'''
# The summary counts a binary whose line is missing from the step tree.
LOPSIDED_LOG = '''Build Summary: 3/3 steps succeeded; 30/30 tests passed
+- run test 20 pass (20 total) 1s
'''


def slashes(path):
    return path.replace('\\', '/')


class Script(object):
    """One of the two scripts, with the option names of its shell."""

    def __init__(self, kind):
        self.kind = kind

    def options(self, **named):
        names = {
            'sh': {'from_log': '--from-log', 'exit': '--exit', 'tree': '--tree', 'out': '--out', 'platform': '--platform',
                   'host': '--host', 'finished': '--finished', 'baseline': '--baseline', 'baseline_executed': '--baseline-executed',
                   'reason': '--reason', 'git_hash': '--git-hash', 'zig': '--zig', 'log': '--log', 'commit': '--commit',
                   'timeout': '--timeout'},
            'ps1': {'from_log': '-FromLog', 'exit': '-ExitCode', 'tree': '-Tree', 'out': '-Out', 'platform': '-Platform',
                    'host': '-HostName', 'finished': '-Finished', 'baseline': '-Baseline', 'baseline_executed': '-BaselineExecuted',
                    'reason': '-Reason', 'git_hash': '-GitHash', 'zig': '-Zig', 'log': '-Log', 'commit': '-Commit',
                    'source': '-Source', 'archive': '-Archive', 'timeout': '-TimeoutSec'},
        }[self.kind]
        argv = []
        for key, value in named.items():
            for item in (value if isinstance(value, list) else [value]):
                argv += [names[key], str(item)]
        return argv

    def run(self, cwd=None, **named):
        if self.kind == 'sh':
            # Git Bash on Windows takes C:/x paths; other text (a reason) is left as it is.
            argv = [BASH, slashes(os.path.join(HERE, 'full_gate.sh'))] + [slashes(a) if os.path.isabs(a) else a for a in self.options(**named)]
        else:
            argv = [POWERSHELL, '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', os.path.join(HERE, 'full_gate.ps1')] + self.options(**named)
        done = subprocess.run(argv, cwd=cwd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        return done.returncode, done.stdout.decode('utf-8', 'replace'), done.stderr.decode('utf-8', 'replace')


class GateCase(unittest.TestCase):
    kind = None

    def setUp(self):
        if self.kind == 'sh' and not BASH:
            self.skipTest('no bash')
        if self.kind == 'ps1' and not POWERSHELL:
            self.skipTest('no powershell')
        self.script = Script(self.kind)
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.out = os.path.join(self.tmp.name, 'gates')

    def write(self, name, text):
        path = os.path.join(self.tmp.name, name)
        with io.open(path, 'w', encoding='utf-8', newline='\n') as sink:
            sink.write(text)
        return path

    def records(self):
        if not os.path.isdir(self.out):
            return []
        found = []
        for name in sorted(os.listdir(self.out)):
            with io.open(os.path.join(self.out, name), encoding='utf-8') as source:
                found.append((name, json.load(source)))
        return found

    def from_log(self, text, exit_code=0, finished='2026-12-03T01:00:00Z', **named):
        log = self.write('run.log', text)
        named.setdefault('platform', 'linux-x86_64')
        return self.script.run(from_log=log, exit=exit_code, tree=TREE, out=self.out, host='gatehost',
                               finished=finished, git_hash='77dbc86', **named)

    # --- the verdict, from a log ---------------------------------------------------------

    def test_a_clean_run_at_the_baseline_is_green(self):
        code, out, err = self.from_log(GREEN_LOG, baseline_executed=10948)
        self.assertEqual((code, err), (0, ''))
        self.assertIn('green: 10948 passed, 484 skipped, 0 failed of 11432; baseline executed 10948', out)
        (name, record), = self.records()
        self.assertEqual(name, 'linux-x86_64-20261203T010000Z-0123456789ab.json')
        with io.open(os.path.join(self.tmp.name, 'run.log'), 'rb') as source:
            log_sha = hashlib.sha256(source.read()).hexdigest()
        self.assertEqual(record, {
            'schema': 1, 'verdict': 'green', 'platform': 'linux-x86_64', 'host': 'gatehost', 'tree': TREE, 'commit': '',
            'git_hash': '77dbc86', 'archive_sha256': '', 'zig': '', 'command': 'zig build test -Dgit-hash=77dbc86 --summary all',
            'started': '2026-12-03T01:00:00Z', 'finished': '2026-12-03T01:00:00Z', 'exit': 0,
            'tests_passed': 10948, 'tests_skipped': 484, 'tests_failed': 0, 'tests_total': 11432, 'tests_executed': 10948,
            'binaries': [{'pass': 6724, 'skip': 268, 'fail': 0, 'total': 6992}, {'pass': 4224, 'skip': 216, 'fail': 0, 'total': 4440}],
            'baseline_record': '', 'baseline_executed': 10948, 'reasons': [], 'problems': [], 'log_sha256': log_sha,
        })

    def test_more_tests_than_the_baseline_is_green(self):
        code, _, _ = self.from_log(GREEN_LOG, baseline_executed=10000)
        self.assertEqual(code, 0)

    def test_a_failed_test_is_red_and_its_line_is_counted_once(self):
        code, out, _ = self.from_log(RED_LOG, exit_code=1, baseline_executed=10)
        self.assertEqual(code, 1)
        (_, record), = self.records()
        self.assertEqual(record['verdict'], 'red')
        self.assertEqual((record['tests_passed'], record['tests_skipped'], record['tests_failed'], record['tests_total']), (19, 8, 1, 28))
        self.assertEqual(record['binaries'], [{'pass': 19, 'skip': 8, 'fail': 1, 'total': 28}])
        self.assertEqual(record['problems'], ['the build exited with 1', '1 tests failed'])
        self.assertIn('red: 1 tests failed', out)

    def test_a_crashed_test_is_red_and_the_counts_still_add_up(self):
        code, _, _ = self.from_log(CRASH_LOG, exit_code=1, baseline_executed=10948)
        self.assertEqual(code, 1)
        record = self.records()[0][1]
        self.assertEqual(record['problems'], ['the build exited with 1', '1 tests crashed'])
        self.assertEqual((record['tests_passed'], record['tests_skipped'], record['tests_failed'], record['tests_total'], record['tests_executed']),
                         (10983, 484, 1, 11468, 10984))
        self.assertEqual(record['binaries'], [{'pass': 6742, 'skip': 268, 'fail': 1, 'total': 7011},
                                              {'pass': 4241, 'skip': 216, 'fail': 0, 'total': 4457}])

    def test_a_leaked_test_is_red(self):
        code, _, _ = self.from_log(LEAK_LOG, baseline_executed=30)
        self.assertEqual(code, 1)
        record = self.records()[0][1]
        self.assertEqual(record['problems'], ['1 tests leaked'])
        self.assertEqual((record['tests_passed'], record['tests_failed'], record['tests_total']), (30, 0, 30))

    def test_an_exit_code_alone_is_red(self):
        code, _, _ = self.from_log(GREEN_LOG, exit_code=3, baseline_executed=10948)
        self.assertEqual(code, 1)
        self.assertEqual(self.records()[0][1]['problems'], ['the build exited with 3'])

    def test_a_timeout_reported_by_another_runner_is_red(self):
        code, _, _ = self.from_log(GREEN_LOG, exit_code='timeout', baseline_executed=10948)
        self.assertEqual(code, 1)
        record = self.records()[0][1]
        self.assertEqual((record['problems'], record['exit']), (['the run did not end in its time and was ended'], -1))

    def test_a_log_without_a_summary_is_red(self):
        code, _, _ = self.from_log(COMPILE_ERROR_LOG, exit_code=1, baseline_executed=10)
        self.assertEqual(code, 1)
        record = self.records()[0][1]
        self.assertEqual(record['problems'], ['the build exited with 1', 'the log has no Build Summary line with a test count'])
        self.assertEqual((record['tests_total'], record['binaries']), (0, []))

    def test_counts_that_do_not_add_up_are_red(self):
        code, _, _ = self.from_log(LOPSIDED_LOG, baseline_executed=30)
        self.assertEqual(code, 1)
        self.assertEqual(self.records()[0][1]['problems'], ['the test binaries add up to 20 passed of 20, the summary says 30 of 30'])

    def test_fewer_tests_than_the_baseline_needs_a_written_reason(self):
        code, _, _ = self.from_log(GREEN_LOG, baseline_executed=10949)
        self.assertEqual(code, 1)
        problem, = self.records()[0][1]['problems']
        self.assertTrue(problem.startswith('1 fewer tests ran than in the baseline (10948 against 10949) and no '), problem)

        reason = 'one test moved to the slow set, see docs\\gates'
        code, _, _ = self.from_log(GREEN_LOG, baseline_executed=10949, reason=reason, finished='2026-12-03T02:00:00Z')
        self.assertEqual(code, 0)
        record = self.records()[1][1]
        self.assertEqual((record['verdict'], record['reasons'], record['problems']), ('green', [reason], []))

    def test_no_baseline_is_red(self):
        code, _, _ = self.from_log(GREEN_LOG)
        self.assertEqual(code, 1)
        record = self.records()[0][1]
        self.assertIsNone(record['baseline_executed'])
        self.assertTrue(record['problems'][0].startswith('no baseline: pass '), record['problems'])

    def test_the_newest_green_record_of_the_platform_is_the_baseline(self):
        self.assertEqual(self.from_log(GREEN_LOG, baseline_executed=10948, finished='2026-12-01T00:00:00Z')[0], 0)
        self.assertEqual(self.from_log(RED_LOG, exit_code=1, baseline_executed=1, finished='2026-12-02T00:00:00Z')[0], 1)
        self.assertEqual(self.from_log(GREEN_LOG, baseline_executed=1, platform='windows-x86_64', finished='2026-12-02T12:00:00Z')[0], 0)
        # Fewer tests than the green record of 12-01; the red one of 12-02 and the other platform's do not count.
        code, _, _ = self.from_log(SMALL_LOG, finished='2026-12-03T00:00:00Z')
        self.assertEqual(code, 1)
        name, record = [item for item in self.records() if item[0].startswith('linux')][-1]
        self.assertEqual(record['baseline_record'], 'linux-x86_64-20261201T000000Z-0123456789ab.json')
        self.assertEqual(record['baseline_executed'], 10948)
        self.assertTrue(record['problems'][0].startswith('10928 fewer tests ran than in the baseline (20 against 10948)'), record['problems'])

    def test_a_named_baseline_record_is_read(self):
        self.assertEqual(self.from_log(GREEN_LOG, baseline_executed=10948, finished='2026-12-01T00:00:00Z')[0], 0)
        first = os.path.join(self.out, self.records()[0][0])
        code, _, _ = self.from_log(GREEN_LOG, baseline=first, finished='2026-12-02T00:00:00Z')
        self.assertEqual(code, 0)
        self.assertEqual(self.records()[1][1]['baseline_record'], os.path.basename(first))

    def test_what_cannot_be_recorded_is_refused_without_a_record(self):
        log = self.write('run.log', GREEN_LOG)
        for named, message in (
            (dict(from_log=log, exit=0, tree='abc', out=self.out), 'git tree'),
            (dict(from_log=log, tree=TREE, out=self.out), 'exit code'),
            (dict(from_log=log, exit=0, tree=TREE, out=self.out, baseline=os.path.join(self.tmp.name, 'absent.json')), 'no such baseline record'),
            (dict(from_log=os.path.join(self.tmp.name, 'absent.log'), exit=0, tree=TREE, out=self.out), 'no such log'),
        ):
            code, out, err = self.script.run(**named)
            self.assertEqual((code, out), (2, ''), err)
            self.assertIn(message, err)
        self.assertEqual(self.records(), [])


class ShGate(GateCase):
    kind = 'sh'

    FAKE_ZIG = '''#!/usr/bin/env bash
if [ "$1" = version ]; then echo 0.17.0-fake; exit 0; fi
echo "$*" > "$(dirname "$0")/args.txt"
cat "$(dirname "$0")/canned.log" >&2
exit "$(cat "$(dirname "$0")/canned.exit")"
'''

    def make_repo(self):
        if not GIT:
            self.skipTest('no git')
        repo = os.path.join(self.tmp.name, 'repo')
        os.mkdir(repo)
        with io.open(os.path.join(repo, 'build.zig'), 'w', newline='\n') as sink:
            sink.write('// stand-in\n')
        git = lambda *args: subprocess.run([GIT, '-c', 'user.name=gate', '-c', 'user.email=gate@example.invalid', '-c', 'core.autocrlf=false'] + list(args),
                                          cwd=repo, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE).stdout.decode().strip()
        git('init', '-q')
        git('add', 'build.zig')
        git('commit', '-q', '-m', 'one')
        return repo, git

    def test_a_run_records_the_tree_and_the_commit_that_are_checked_out(self):
        repo, git = self.make_repo()
        zig = self.write('zig', self.FAKE_ZIG)
        os.chmod(zig, 0o755)
        self.write('canned.log', GREEN_LOG)
        self.write('canned.exit', '0\n')
        log = os.path.join(self.tmp.name, 'gate.log')
        code, out, err = self.script.run(cwd=repo, zig=zig, out=self.out, log=log, baseline_executed=10948, git_hash='abc1234')
        self.assertEqual(code, 0, err)
        (_, record), = self.records()
        self.assertEqual((record['tree'], record['commit']), (git('rev-parse', 'HEAD^{tree}'), git('rev-parse', 'HEAD')))
        self.assertEqual((record['zig'], record['git_hash'], record['verdict']), ('0.17.0-fake', 'abc1234', 'green'))
        with io.open(os.path.join(self.tmp.name, 'args.txt')) as source:
            self.assertEqual(source.read().strip(), 'build test -Dgit-hash=abc1234 --summary all')

    # A build that never ends, with a child of its own: the gate's timeout has to end both.
    SLOW_ZIG = '''#!/usr/bin/env bash
if [ "$1" = version ]; then echo 0.17.0-fake; exit 0; fi
cat "$(dirname "$0")/canned.log" >&2
sleep 60 &
echo $! > "$(dirname "$0")/child.pid"
wait
'''

    def test_a_run_that_does_not_end_is_ended_and_red(self):
        repo, _ = self.make_repo()
        zig = self.write('zig', self.SLOW_ZIG)
        os.chmod(zig, 0o755)
        self.write('canned.log', GREEN_LOG)
        started = time.time()
        code, out, err = self.script.run(cwd=repo, zig=zig, out=self.out, log=os.path.join(self.tmp.name, 'gate.log'),
                                         baseline_executed=10948, timeout=2)
        self.assertLess(time.time() - started, 30, err)
        self.assertEqual(code, 1, err + out)
        record = self.records()[0][1]
        self.assertEqual((record['verdict'], record['exit']), ('red', -1))
        self.assertEqual(record['problems'][0], 'the run did not end in its time and was ended')
        if os.name == 'nt':
            return
        with io.open(os.path.join(self.tmp.name, 'child.pid')) as source:
            child = int(source.read().strip())
        self.assert_ended(child)

    def assert_ended(self, pid):
        """The process ended; give its reaping a moment."""
        deadline = time.time() + 5
        while True:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return
            self.assertLess(time.time(), deadline, 'the build\'s child %d is still running' % pid)
            time.sleep(0.1)

    def test_a_signal_to_the_gate_ends_the_build(self):
        # The build runs in a process group of its own, so a Ctrl-C at the terminal reaches only
        # the gate: the gate has to end the build itself.
        if os.name == 'nt':
            self.skipTest('POSIX signals')
        repo, _ = self.make_repo()
        zig = self.write('zig', self.SLOW_ZIG)
        os.chmod(zig, 0o755)
        self.write('canned.log', GREEN_LOG)
        pidfile = os.path.join(self.tmp.name, 'child.pid')
        for sig, code in ((signal.SIGTERM, 143), (signal.SIGINT, 130), (signal.SIGHUP, 129)):
            if os.path.exists(pidfile):
                os.remove(pidfile)
            argv = [BASH, os.path.join(HERE, 'full_gate.sh')] + self.script.options(
                zig=zig, out=self.out, log=os.path.join(self.tmp.name, 'gate.log'), baseline_executed=10948, timeout=600)
            gate = subprocess.Popen(argv, cwd=repo, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            try:
                child = None
                deadline = time.time() + 20
                while child is None:
                    self.assertLess(time.time(), deadline, 'the build never started')
                    try:
                        with io.open(pidfile) as source:
                            child = int(source.read().strip())
                    except (IOError, ValueError):
                        time.sleep(0.05)
                gate.send_signal(sig)
                _, err = gate.communicate(timeout=20)
            finally:
                if gate.poll() is None:
                    gate.kill()
                    gate.wait()
            self.assertEqual(gate.returncode, code, '%s: %s' % (sig, err.decode('utf-8', 'replace')))
            self.assert_ended(child)
        self.assertEqual(self.records(), [])

    def test_a_timeout_that_is_not_a_whole_number_is_refused(self):
        code, out, err = self.script.run(zig='zig', out=self.out, baseline_executed=1, timeout='soon')
        self.assertEqual((code, out), (2, ''))
        self.assertIn('--timeout needs a whole number', err)

    def test_a_tree_with_changes_is_refused(self):
        repo, _ = self.make_repo()
        with io.open(os.path.join(repo, 'build.zig'), 'a', newline='\n') as sink:
            sink.write('// changed\n')
        code, out, err = self.script.run(cwd=repo, zig='zig', out=self.out, baseline_executed=1)
        self.assertEqual((code, out), (2, ''))
        self.assertIn('changed files', err)
        self.assertEqual(self.records(), [])


class Ps1Gate(GateCase):
    kind = 'ps1'

    def setUp(self):
        super(Ps1Gate, self).setUp()
        if os.name != 'nt':
            self.skipTest('the run mode of full_gate.ps1 is for Windows')

    def fake_zig(self, log_text, exit_code, sleep=0):
        self.write('canned.log', log_text)
        wait = 'ping -n %d 127.0.0.1 >nul\n' % (sleep + 1) if sleep else ''
        return self.write('zig.cmd', '@echo off\nif "%%1"=="version" (echo 0.17.0-fake& exit /b 0)\n%stype "%%~dp0canned.log" 1>&2\nexit /b %d\n' % (wait, exit_code))

    def source(self):
        folder = os.path.join(self.tmp.name, 'tree')
        os.mkdir(folder)
        with io.open(os.path.join(folder, 'build.zig'), 'w', newline='\n') as sink:
            sink.write('// stand-in\n')
        return folder

    def test_a_run_in_an_extracted_tree_is_recorded(self):
        zig = self.fake_zig(GREEN_LOG, 0)
        code, out, err = self.script.run(source=self.source(), zig=zig, git_hash='dev', tree=TREE, out=self.out,
                                         log=os.path.join(self.tmp.name, 'gate.log'), baseline_executed=10948)
        self.assertEqual(code, 0, err + out)
        (_, record), = self.records()
        self.assertEqual((record['verdict'], record['zig'], record['tests_executed'], record['platform'][:8]),
                         ('green', '0.17.0-fake', 10948, 'windows-'))

    def test_a_run_that_does_not_end_is_ended_and_red(self):
        zig = self.fake_zig(GREEN_LOG, 0, sleep=30)
        code, out, err = self.script.run(source=self.source(), zig=zig, git_hash='dev', tree=TREE, out=self.out,
                                         log=os.path.join(self.tmp.name, 'gate.log'), baseline_executed=10948, timeout=2)
        self.assertEqual(code, 1, err + out)
        record = self.records()[0][1]
        self.assertEqual((record['verdict'], record['exit']), ('red', -1))
        self.assertEqual(record['problems'][0], 'the run did not end in its time and was ended')

    def test_the_archive_gives_the_commit_and_its_hash(self):
        if not GIT:
            self.skipTest('no git')
        repo = self.source()
        git = lambda *args: subprocess.run([GIT, '-c', 'user.name=gate', '-c', 'user.email=gate@example.invalid', '-c', 'core.autocrlf=false'] + list(args),
                                          cwd=repo, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE).stdout.decode().strip()
        git('init', '-q')
        git('add', 'build.zig')
        git('commit', '-q', '-m', 'one')
        archive = os.path.join(self.tmp.name, 'tree.tar')
        git('archive', '--format=tar', '-o', archive, 'HEAD')
        with io.open(archive, 'rb') as source:
            sha = hashlib.sha256(source.read()).hexdigest()
        code, _, err = self.from_log(GREEN_LOG, baseline_executed=10948, archive=archive, platform='windows-x86_64')
        self.assertEqual(code, 0, err)
        record = self.records()[0][1]
        self.assertEqual((record['commit'], record['archive_sha256']), (git('rev-parse', 'HEAD'), sha))

        code, out, err = self.from_log(GREEN_LOG, baseline_executed=10948, archive=archive, commit='f' * 40, finished='2026-12-04T00:00:00Z')
        self.assertEqual((code, out), (2, ''))
        self.assertIn('the archive was made from', err)
        code, out, err = self.from_log(GREEN_LOG, baseline_executed=10948, archive=self.write('not.tar', 'x' * 2000), finished='2026-12-04T00:00:00Z')
        self.assertEqual((code, out), (2, ''))
        self.assertIn('does not name a commit', err)
        self.assertEqual(len(self.records()), 1)


class Ps1GateAnywhere(GateCase):
    """The verdict rules of full_gate.ps1, also where pwsh runs on another system."""
    kind = 'ps1'


def load_tests(loader, tests, pattern):
    suite = unittest.TestSuite()
    for case in (ShGate, Ps1Gate) if os.name == 'nt' else (ShGate, Ps1GateAnywhere):
        suite.addTests(loader.loadTestsFromTestCase(case))
    return suite


if __name__ == '__main__':
    unittest.main(verbosity=1)
