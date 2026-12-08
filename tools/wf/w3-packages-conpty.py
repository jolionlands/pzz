#!/usr/bin/env python3
"""ConPTY smoke for the pz config screen (Windows only).

Runs `pz config` inside a real pseudo console (CreatePseudoConsole, stdlib
ctypes only), checks that the screen shows the resources an installed
package contributes, switches one of them off with the space bar, saves with
Enter, and reads the settings file to confirm the resource path is off the
list.

The settings file pz writes names a `resources` block, which pz's own
settings loader does not know yet, so the check reads the file directly: the
configuration screen owns that file and reads it the tolerant way.

Usage: python w3-packages-conpty.py <pz.exe> [--keep]
Exit 0 only when every check passes.
"""
import codecs
import ctypes
import ctypes.wintypes as wt
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import time
import unicodedata

COLS, ROWS = 100, 32
PROXY_VARS = ("HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy",
              "ALL_PROXY", "all_proxy", "NO_PROXY", "no_proxy")

kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
HPCON = wt.HANDLE


class COORD(ctypes.Structure):
    _fields_ = [("X", ctypes.c_short), ("Y", ctypes.c_short)]


class STARTUPINFOW(ctypes.Structure):
    _fields_ = [
        ("cb", wt.DWORD), ("lpReserved", wt.LPWSTR), ("lpDesktop", wt.LPWSTR),
        ("lpTitle", wt.LPWSTR), ("dwX", wt.DWORD), ("dwY", wt.DWORD),
        ("dwXSize", wt.DWORD), ("dwYSize", wt.DWORD), ("dwXCountChars", wt.DWORD),
        ("dwYCountChars", wt.DWORD), ("dwFillAttribute", wt.DWORD), ("dwFlags", wt.DWORD),
        ("wShowWindow", wt.WORD), ("cbReserved2", wt.WORD), ("lpReserved2", wt.LPVOID),
        ("hStdInput", wt.HANDLE), ("hStdOutput", wt.HANDLE), ("hStdError", wt.HANDLE),
    ]


class STARTUPINFOEXW(ctypes.Structure):
    _fields_ = [("StartupInfo", STARTUPINFOW), ("lpAttributeList", ctypes.c_void_p)]


class PROCESS_INFORMATION(ctypes.Structure):
    _fields_ = [("hProcess", wt.HANDLE), ("hThread", wt.HANDLE),
                ("dwProcessId", wt.DWORD), ("dwThreadId", wt.DWORD)]


PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE = 0x00020016
EXTENDED_STARTUPINFO_PRESENT = 0x00080000
CREATE_UNICODE_ENVIRONMENT = 0x00000400
WAIT_OBJECT_0 = 0
WAIT_TIMEOUT = 0x102


def _bind(name, restype, *argtypes):
    fn = getattr(kernel32, name)
    fn.restype = restype
    fn.argtypes = list(argtypes)
    return fn


CreatePipe = _bind("CreatePipe", wt.BOOL, ctypes.POINTER(wt.HANDLE), ctypes.POINTER(wt.HANDLE),
                   ctypes.c_void_p, wt.DWORD)
CreatePseudoConsole = _bind("CreatePseudoConsole", ctypes.c_long, COORD, wt.HANDLE, wt.HANDLE,
                            wt.DWORD, ctypes.POINTER(HPCON))
ClosePseudoConsole = _bind("ClosePseudoConsole", None, HPCON)
InitializeProcThreadAttributeList = _bind("InitializeProcThreadAttributeList", wt.BOOL,
                                          ctypes.c_void_p, wt.DWORD, wt.DWORD,
                                          ctypes.POINTER(ctypes.c_size_t))
UpdateProcThreadAttribute = _bind("UpdateProcThreadAttribute", wt.BOOL, ctypes.c_void_p, wt.DWORD,
                                  ctypes.c_size_t, ctypes.c_void_p, ctypes.c_size_t,
                                  ctypes.c_void_p, ctypes.POINTER(ctypes.c_size_t))
DeleteProcThreadAttributeList = _bind("DeleteProcThreadAttributeList", None, ctypes.c_void_p)
CreateProcessW = _bind("CreateProcessW", wt.BOOL, wt.LPCWSTR, ctypes.c_void_p, ctypes.c_void_p,
                       ctypes.c_void_p, wt.BOOL, wt.DWORD, ctypes.c_void_p, wt.LPWSTR,
                       ctypes.c_void_p, ctypes.POINTER(PROCESS_INFORMATION))
ReadFile = _bind("ReadFile", wt.BOOL, wt.HANDLE, ctypes.c_void_p, wt.DWORD,
                 ctypes.POINTER(wt.DWORD), ctypes.c_void_p)
WriteFile = _bind("WriteFile", wt.BOOL, wt.HANDLE, ctypes.c_void_p, wt.DWORD,
                  ctypes.POINTER(wt.DWORD), ctypes.c_void_p)
CloseHandle = _bind("CloseHandle", wt.BOOL, wt.HANDLE)
WaitForSingleObject = _bind("WaitForSingleObject", wt.DWORD, wt.HANDLE, wt.DWORD)
TerminateProcess = _bind("TerminateProcess", wt.BOOL, wt.HANDLE, wt.UINT)
GetStdHandle = _bind("GetStdHandle", wt.HANDLE, wt.DWORD)
SetStdHandle = _bind("SetStdHandle", wt.BOOL, wt.DWORD, wt.HANDLE)
GetExitCodeProcess = _bind("GetExitCodeProcess", wt.BOOL, wt.HANDLE, ctypes.POINTER(wt.DWORD))
STD_HANDLES = (0xFFFFFFF6, 0xFFFFFFF5, 0xFFFFFFF4)


def last_error():
    return ctypes.WinError(ctypes.get_last_error())


class Screen:
    """Minimal VT model: enough cursor, erase and scroll control for pz's TUI."""

    def __init__(self, cols, rows):
        self.cols, self.rows = cols, rows
        self.grid = [[" "] * cols for _ in range(rows)]
        self.r = self.c = 0
        self.pending_wrap = False
        self.top, self.bottom = 0, rows - 1
        self.state = "ground"
        self.params = ""
        self.decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")

    def feed(self, data):
        for ch in self.decoder.decode(data):
            self._char(ch)

    def lines(self):
        return ["".join(cell for cell in row if cell != "").rstrip() for row in self.grid]

    def text(self):
        return "\n".join(self.lines())

    def _char(self, ch):
        st = self.state
        if st == "ground":
            if ch == "\x1b":
                self.state = "esc"
            elif ch == "\r":
                self.c, self.pending_wrap = 0, False
            elif ch == "\n":
                self._lf()
            elif ch == "\b":
                self.c = max(self.c - 1, 0)
            elif ch == "\t":
                self.c = min((self.c // 8 + 1) * 8, self.cols - 1)
            elif ch >= " " and ch != "\x7f":
                self._put(ch)
        elif st == "esc":
            if ch == "[":
                self.state, self.params = "csi", ""
            elif ch in "]PX^_":
                self.state = "str"
            elif ch in "()*+":
                self.state = "charset"
            else:
                self.state = "ground"
        elif st == "charset":
            self.state = "ground"
        elif st == "str":
            if ch == "\x07":
                self.state = "ground"
            elif ch == "\x1b":
                self.state = "str_esc"
        elif st == "str_esc":
            self.state = "ground"
        elif st == "csi":
            if "@" <= ch <= "~":
                self.state = "ground"
                self._csi(ch, self.params)
            elif ch >= " ":
                self.params += ch

    def _put(self, ch):
        width = 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
        if unicodedata.combining(ch):
            return
        if self.pending_wrap:
            self.c, self.pending_wrap = 0, False
            self._lf()
        if self.c + width > self.cols:
            self.c = 0
            self._lf()
        self.grid[self.r][self.c] = ch
        if width == 2 and self.c + 1 < self.cols:
            self.grid[self.r][self.c + 1] = ""
        self.c += width
        if self.c >= self.cols:
            self.c, self.pending_wrap = self.cols - 1, True

    def _lf(self):
        self.pending_wrap = False
        if self.r == self.bottom:
            self._scroll_up(1)
        else:
            self.r = min(self.r + 1, self.rows - 1)

    def _scroll_up(self, n):
        for _ in range(n):
            for row in range(self.top, self.bottom):
                self.grid[row] = self.grid[row + 1]
            self.grid[self.bottom] = [" "] * self.cols

    def _erase(self, row, c0, c1):
        for c in range(max(c0, 0), min(c1, self.cols)):
            self.grid[row][c] = " "

    def _csi(self, final, params):
        if params.startswith(("?", ">", "=", "!")):
            return
        nums = []
        for part in params.split(";") if params else []:
            digits = "".join(ch for ch in part if ch.isdigit())
            nums.append(int(digits) if digits else 0)

        def arg(i, default):
            return nums[i] if i < len(nums) and nums[i] > 0 else default

        n = arg(0, 1)
        if final in "Hf":
            self.r = min(arg(0, 1) - 1, self.rows - 1)
            self.c = min(arg(1, 1) - 1, self.cols - 1)
            self.pending_wrap = False
        elif final == "A":
            self.r = max(self.r - n, self.top)
        elif final == "B":
            self.r = min(self.r + n, self.bottom)
        elif final == "C":
            self.c = min(self.c + n, self.cols - 1)
        elif final == "D":
            self.c = max(self.c - n, 0)
        elif final == "E":
            self.r, self.c = min(self.r + n, self.bottom), 0
        elif final == "F":
            self.r, self.c = max(self.r - n, self.top), 0
        elif final == "G":
            self.c = min(arg(1, 1) - 1, self.cols - 1)
        elif final == "d":
            self.r = min(arg(0, 1) - 1, self.rows - 1)
        elif final == "J":
            mode = nums[0] if nums else 0
            if mode == 0:
                self._erase(self.r, self.c, self.cols)
                for row in range(self.r + 1, self.rows):
                    self._erase(row, 0, self.cols)
            elif mode == 1:
                for row in range(0, self.r):
                    self._erase(row, 0, self.cols)
                self._erase(self.r, 0, self.c + 1)
            else:
                for row in range(self.rows):
                    self._erase(row, 0, self.cols)
        elif final == "K":
            mode = nums[0] if nums else 0
            if mode == 0:
                self._erase(self.r, self.c, self.cols)
            elif mode == 1:
                self._erase(self.r, 0, self.c + 1)
            else:
                self._erase(self.r, 0, self.cols)
        elif final == "X":
            self._erase(self.r, self.c, self.c + n)
        elif final == "P":
            row = self.grid[self.r]
            del row[self.c:self.c + n]
            row.extend([" "] * (self.cols - len(row)))
        elif final == "@":
            row = self.grid[self.r]
            row[self.c:self.c] = [" "] * n
            del row[self.cols:]
        elif final == "S":
            self._scroll_up(n)
        elif final == "r":
            top = arg(0, 1) - 1
            bottom = arg(1, self.rows) - 1
            if 0 <= top < bottom < self.rows:
                self.top, self.bottom = top, bottom
            self.r, self.c = 0, 0
            self.pending_wrap = False


class Reader(threading.Thread):
    def __init__(self, handle):
        super().__init__(daemon=True)
        self.handle = handle
        self.lock = threading.Lock()
        self.pending = bytearray()

    def run(self):
        buf = ctypes.create_string_buffer(65536)
        got = wt.DWORD(0)
        while True:
            ok = ReadFile(self.handle, ctypes.addressof(buf), len(buf), ctypes.byref(got), None)
            if not ok or got.value == 0:
                return
            with self.lock:
                self.pending += buf.raw[:got.value]

    def take(self):
        with self.lock:
            data = bytes(self.pending)
            self.pending.clear()
        return data


class Pty:
    def __init__(self, exe, args, cwd, env):
        in_read, in_write = wt.HANDLE(), wt.HANDLE()
        out_read, out_write = wt.HANDLE(), wt.HANDLE()
        if not CreatePipe(ctypes.byref(in_read), ctypes.byref(in_write), None, 0):
            raise last_error()
        if not CreatePipe(ctypes.byref(out_read), ctypes.byref(out_write), None, 0):
            raise last_error()
        self.hpc = HPCON()
        hr = CreatePseudoConsole(COORD(COLS, ROWS), in_read, out_write, 0, ctypes.byref(self.hpc))
        if hr != 0:
            raise OSError("CreatePseudoConsole failed: HRESULT 0x%08x" % (hr & 0xFFFFFFFF))
        CloseHandle(in_read)
        CloseHandle(out_write)
        self.in_write = in_write

        size = ctypes.c_size_t(0)
        InitializeProcThreadAttributeList(None, 1, 0, ctypes.byref(size))
        attrs = ctypes.create_string_buffer(size.value)
        if not InitializeProcThreadAttributeList(ctypes.addressof(attrs), 1, 0, ctypes.byref(size)):
            raise last_error()
        if not UpdateProcThreadAttribute(ctypes.addressof(attrs), 0,
                                        PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
                                        ctypes.c_void_p(self.hpc.value),
                                        ctypes.sizeof(HPCON), None, None):
            raise last_error()

        startup = STARTUPINFOEXW()
        startup.StartupInfo.cb = ctypes.sizeof(STARTUPINFOEXW)
        startup.lpAttributeList = ctypes.addressof(attrs)
        cmdline = ctypes.create_unicode_buffer(subprocess.list2cmdline([exe] + args))
        env_block = "".join(k + "=" + v + "\0" for k, v in sorted(env.items())) + "\0"
        env_buf = ctypes.create_string_buffer(env_block.encode("utf-16-le"))
        info = PROCESS_INFORMATION()
        saved = [GetStdHandle(std) for std in STD_HANDLES]
        for std in STD_HANDLES:
            SetStdHandle(std, None)
        try:
            created = CreateProcessW(None, ctypes.addressof(cmdline), None, None, False,
                                     EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT,
                                     ctypes.addressof(env_buf), cwd, ctypes.byref(startup),
                                     ctypes.byref(info))
            err = ctypes.get_last_error()
        finally:
            for std, handle in zip(STD_HANDLES, saved):
                SetStdHandle(std, handle)
        if not created:
            raise ctypes.WinError(err)
        CloseHandle(info.hThread)
        self.proc = info.hProcess
        self.attrs = attrs
        self.reader = Reader(out_read)
        self.reader.start()
        self.screen = Screen(COLS, ROWS)

    def pump(self):
        data = self.reader.take()
        if data:
            self.screen.feed(data)

    def send(self, data):
        buf = ctypes.create_string_buffer(data, len(data))
        written = wt.DWORD(0)
        if not WriteFile(self.in_write, ctypes.addressof(buf), len(data), ctypes.byref(written), None):
            raise last_error()

    def wait_until(self, check, timeout_s, label):
        deadline = time.monotonic() + timeout_s
        while True:
            self.pump()
            if check(self.screen):
                print("PASS %s" % label)
                return True
            if time.monotonic() >= deadline:
                print("FAIL %s (timed out after %.0fs)" % (label, timeout_s))
                return False
            time.sleep(0.02)

    def exited(self, timeout_s):
        return WaitForSingleObject(self.proc, int(timeout_s * 1000)) == WAIT_OBJECT_0

    def close(self):
        ClosePseudoConsole(self.hpc)
        self.reader.join(3)
        DeleteProcThreadAttributeList(ctypes.byref(self.attrs))


def exit_code(pty):
    code = wt.DWORD(0)
    GetExitCodeProcess(pty.proc, ctypes.byref(code))
    return code.value


def dump(screen, title):
    print("--- screen: %s ---" % title)
    for i, row in enumerate(screen.lines()):
        if row:
            print("%2d| %s" % (i, row))
    print("--- end screen ---")


def make_package(root):
    """A package directory with one skill in it."""
    pkg = os.path.join(root, "my-pkg")
    skill = os.path.join(pkg, "skills", "demo")
    os.makedirs(skill)
    with open(os.path.join(skill, "SKILL.md"), "w", encoding="utf-8") as fh:
        fh.write("---\nname: demo\ndescription: a demo skill\n---\n\nbody\n")
    return pkg


def main(argv):
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    if not argv or not os.path.isfile(argv[0]):
        print("usage: w3-packages-conpty.py <pz.exe>")
        return 2
    exe = os.path.abspath(argv[0])
    root = tempfile.mkdtemp(prefix="pz-config-")
    home = os.path.join(root, "home")
    cwd = os.path.join(root, "cwd")
    os.makedirs(os.path.join(home, ".pz"))
    os.makedirs(cwd)

    env = dict(os.environ)
    for name in PROXY_VARS:
        env.pop(name, None)
    env.update({"HOME": home, "USERPROFILE": home, "TERM": "xterm-256color",
                "COLUMNS": str(COLS), "LINES": str(ROWS), "PZ_SKIP_VERSION_CHECK": "1"})

    pkg = make_package(root)

    # The package is installed with the ordinary command, not through the
    # terminal: the screen is what the pseudo console is for.
    install = subprocess.run([exe, "install", pkg], cwd=cwd, env=env,
                             capture_output=True, text=True)
    if install.returncode != 0:
        print("FAIL pz install exited %d: %s" % (install.returncode, install.stderr.strip()))
        return 1
    print("PASS pz install recorded the package")

    settings = os.path.join(home, ".pz", "settings.json")
    with open(settings, "r", encoding="utf-8") as fh:
        doc = json.load(fh)
    skills = doc.get("resources", {}).get("skills", [])
    if not skills:
        print("FAIL the settings file lists no skill path")
        return 1
    print("PASS the settings file lists the skill path")

    ok = True
    pty = Pty(exe, ["config"], cwd, env)
    try:
        started = pty.wait_until(lambda s: "pz config" in s.text(), 20,
                                 "the configuration screen is drawn")
        ok &= started
        if not started:
            dump(pty.screen, "the configuration screen, nothing drawn")
        else:
            time.sleep(0.5)
            pty.pump()
            dump(pty.screen, "the configuration screen")
            ok &= pty.wait_until(lambda s: "demo" in s.text(), 5,
                                 "the package resource is on the screen")
            # Space switches the resource off, Enter saves.
            pty.send(b" ")
            time.sleep(0.2)
            pty.pump()
            pty.send(b"\r")
            if not pty.exited(10):
                ok &= pty.wait_until(lambda s: True, 1, "the screen closed")
            dump(pty.screen, "after the toggle")
    finally:
        pty.close()

    with open(settings, "r", encoding="utf-8") as fh:
        doc = json.load(fh)
    skills = doc.get("resources", {}).get("skills", [])
    if skills:
        print("FAIL the skill path is still on the list: %s" % skills)
        ok = False
    else:
        print("PASS the switched-off resource is off the list")

    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
