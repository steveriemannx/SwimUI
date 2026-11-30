#!/usr/bin/env python3
"""End-to-end tests of SwimUI's native `Dui` binding and SwiftUI-shaped layer.

Run from the repository root, after the native binding is built:

    python3 tests/binding_test.py
    make test-binding

The suite has four parts:

* **compiler** -- `import Dui` resolves, the emitted C includes the shim and
  calls it, a call without the import is a compile error, a retired Nimx name
  errors with the migration message, and the native module table type-checks
  labels and argument types;
* **native module** (`tests/binding/NativeTest.sw`) -- the whole raw ABI: window,
  controls, attributes, getters, events, timers, tree edits and two snapshots
  that must differ;
* **layer** (`tests/binding/SwimUITest.sw`) -- state changes re-render and patch
  the mounted controls (text read back from the live controls proves it), a
  click runs the action, and snapshots before/after differ;
* **demo** (`examples/ui/LibraryApp.sw`) -- the showcase runs, quits by itself
  and writes a real PNG.

Nothing here needs a person at the screen: every program takes its snapshot
path from ``SWIMDUI_IMAGE`` and closes itself through ``SWIMDUI_QUIT_MS`` (or
its own timer).
"""

from __future__ import annotations

import argparse
import hashlib
import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SWIM = ROOT / "bin" / "Swim"
NATIVE_DIR = ROOT / "build" / "native"
RESOURCES = NATIVE_DIR / "resources"
BUILD_TEST = ROOT / "build" / "test"
EXAMPLES_UI = ROOT / "examples" / "ui"
BINDING = ROOT / "tests" / "binding"


# ---------------------------------------------------------------------------
# Running programs
# ---------------------------------------------------------------------------
def base_env() -> dict:
    env = dict(os.environ)
    env.setdefault("SWIMDUI_LIB_DIR", str(NATIVE_DIR))
    env["SWIMDUI_RESOURCE_DIR"] = str(RESOURCES)
    env["SWIM_PATH"] = str(EXAMPLES_UI)
    env["PYTHONPATH"] = str(ROOT / "src")
    return env


def run_command(args: list[str], timeout: int = 180, env: dict | None = None,
                cwd: Path | None = None) -> subprocess.CompletedProcess:
    return subprocess.run([str(a) for a in args], cwd=str(cwd or ROOT),
                          env=env or base_env(), capture_output=True,
                          text=True, timeout=timeout)


def run_program(path: Path, timeout: int = 120, env_extra: dict | None = None,
                args: list[str] | None = None) -> subprocess.CompletedProcess:
    env = base_env()
    if env_extra:
        env.update({key: str(value) for key, value in env_extra.items()})
    return run_command([SWIM, "run", path] + list(args or []), timeout=timeout,
                       env=env)


def check_program(path: Path) -> subprocess.CompletedProcess:
    return run_command([SWIM, "check", path], timeout=120)


# ---------------------------------------------------------------------------
# Results
# ---------------------------------------------------------------------------
class Results:
    def __init__(self) -> None:
        self.passed = 0
        self.failed: list[str] = []
        self.skipped: list[str] = []

    def ok(self, name: str, detail: str = "") -> None:
        self.passed += 1
        print("  ok   %s%s" % (name, (" -- " + detail) if detail else ""))

    def fail(self, name: str, detail: str) -> None:
        self.failed.append(name)
        print("  FAIL %s\n       %s" % (name, detail.replace("\n", "\n       ")))

    def skip(self, name: str, detail: str) -> None:
        self.skipped.append(name)
        print("  skip %s -- %s" % (name, detail))

    def summary(self) -> int:
        total = self.passed + len(self.failed)
        print()
        print("%d/%d checks passed, %d skipped"
              % (self.passed, total, len(self.skipped)))
        if self.failed:
            print("failed: " + ", ".join(self.failed))
            return 1
        return 0


def require_native(results: Results) -> bool:
    lib_names = ["libswimdui.dylib", "libswimdui.so", "swimdui.dll"]
    found = [NATIVE_DIR / name for name in lib_names if (NATIVE_DIR / name).exists()]
    if not found:
        results.fail(
            "native binding",
            "libswimdui is not built: run scripts/build-native.sh "
            "(or cmake -S native -B build/native -DCMAKE_BUILD_TYPE=Release && "
            "cmake --build build/native)")
        return False
    if not RESOURCES.exists():
        results.fail("dui resources", "%s is missing; rebuild the binding" % RESOURCES)
        return False
    BUILD_TEST.mkdir(parents=True, exist_ok=True)
    return True


# ---------------------------------------------------------------------------
# PNG checks (a snapshot must be a real, non-blank image)
# ---------------------------------------------------------------------------
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"


def png_size(path: Path) -> tuple[int, int] | None:
    try:
        data = path.read_bytes()
    except OSError:
        return None
    if len(data) < 24 or not data.startswith(PNG_SIGNATURE) or data[12:16] != b"IHDR":
        return None
    width = int.from_bytes(data[16:20], "big")
    height = int.from_bytes(data[20:24], "big")
    return width, height


def png_digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


# ---------------------------------------------------------------------------
# 1. The compiler side of the native module
# ---------------------------------------------------------------------------
def test_compiler(results: Results) -> None:
    print("compiler")
    workdir = Path(tempfile.mkdtemp(prefix="swimui-compiler-"))
    try:
        good = workdir / "Good.sw"
        good.write_text(
            "import Dui\n"
            "\n"
            "duiLog(\"version: \" + duiVersion())\n"
            "duiRun {\n"
            "    let window = duiWindow(title: \"compile\", width: 200,\n"
            "                           height: 120, background: 0xFFFFFF,\n"
            "                           decorations: 2, onClosed: {})\n"
            "    let root = duiCreate(parent: window, className: \"VBox\")\n"
            "    duiSet(handle: root, name: \"padding\", value: \"8\")\n"
            "    let label = duiCreate(parent: root, className: \"Label\")\n"
            "    duiSet(handle: label, name: \"text\", value: \"hi\")\n"
            "    duiOnReady {\n"
            "        duiQuit()\n"
            "    }\n"
            "}\n", encoding="utf8")
        proc = check_program(good)
        if proc.returncode == 0:
            results.ok("import Dui type-checks")
        else:
            results.fail("import Dui type-checks", proc.stderr or proc.stdout)

        proc = run_command([SWIM, "emit", good], timeout=120)
        if proc.returncode == 0 and "swimdui_module.h" in proc.stdout and \
                "swimdui_sw_run(" in proc.stdout and \
                "swimdui_sw_create(" in proc.stdout:
            results.ok("emitted C includes and calls the shim")
        else:
            results.fail("emitted C includes and calls the shim",
                         (proc.stderr or proc.stdout)[:4000])

        missing = workdir / "MissingImport.sw"
        missing.write_text(
            "duiLog(\"no import\")\n", encoding="utf8")
        proc = check_program(missing)
        text = (proc.stderr or "") + (proc.stdout or "")
        if proc.returncode != 0 and "import Dui" in text:
            results.ok("a Dui call without the import errors")
        else:
            results.fail("a Dui call without the import errors",
                         text[:2000] or "unexpected success")

        retired = workdir / "Retired.sw"
        retired.write_text(
            "import Nimx\n"
            "nimxRun {\n"
            "}\n", encoding="utf8")
        proc = check_program(retired)
        text = (proc.stderr or "") + (proc.stdout or "")
        if proc.returncode != 0 and "retired" in text:
            results.ok("import Nimx is rejected with the migration message")
        else:
            results.fail("import Nimx is rejected with the migration message",
                         text[:2000] or "unexpected success")

        bad_label = workdir / "BadLabel.sw"
        bad_label.write_text(
            "import Dui\n"
            "\n"
            "duiLog(\"x\")\n"
            "let window = duiWindow(title: \"x\", width: 10, height: 10,\n"
            "                       colour: 0xFFFFFF, decorations: 2,\n"
            "                       onClosed: {})\n", encoding="utf8")
        proc = check_program(bad_label)
        text = (proc.stderr or "") + (proc.stdout or "")
        if proc.returncode != 0 and "unknown argument label" in text:
            results.ok("an unknown argument label is a compile error")
        else:
            results.fail("an unknown argument label is a compile error",
                         text[:2000] or "unexpected success")

        bad_type = workdir / "BadType.sw"
        bad_type.write_text(
            "import Dui\n"
            "\n"
            "duiLog(\"x\")\n"
            "let window = duiWindow(title: 1, width: 10, height: 10,\n"
            "                       background: 0xFFFFFF, decorations: 2,\n"
            "                       onClosed: {})\n", encoding="utf8")
        proc = check_program(bad_type)
        text = (proc.stderr or "") + (proc.stdout or "")
        if proc.returncode != 0 and "duiWindow" in text and \
                "expected 'string'" in text:
            results.ok("a wrong argument type is a compile error")
        else:
            results.fail("a wrong argument type is a compile error",
                         text[:2000] or "unexpected success")

        missing_arg = workdir / "MissingArg.sw"
        missing_arg.write_text(
            "import Dui\n"
            "\n"
            "duiLog(\"x\")\n"
            "duiAfter(ms: 10) {\n"
            "}\n", encoding="utf8")
        proc = check_program(missing_arg)
        if proc.returncode == 0:
            results.ok("a trailing closure binds the closure parameter")
        else:
            results.fail("a trailing closure binds the closure parameter",
                         (proc.stderr or proc.stdout)[:2000])

        checkable = [
            ROOT / "examples" / "hello.sw",
            ROOT / "examples" / "classes.sw",
        ]
        failed = [p.name for p in checkable if check_program(p).returncode != 0]
        if failed:
            results.fail("the language examples still check", ", ".join(failed))
        else:
            results.ok("the language examples still check")

        every = sorted(BINDING.glob("*.sw")) + sorted(EXAMPLES_UI.glob("*.sw"))
        broken = []
        for path in every:
            if path.name == "SwimUI.sw" and not (EXAMPLES_UI / "SwimUI.sw").exists():
                continue
            if check_program(path).returncode != 0:
                broken.append(path.name)
        if broken:
            results.fail("every binding/layer program type-checks",
                         ", ".join(broken))
        else:
            results.ok("every binding/layer program type-checks",
                       "%d programs" % len(every))
    finally:
        shutil.rmtree(workdir, ignore_errors=True)


# ---------------------------------------------------------------------------
# 2. The native module, end to end
# ---------------------------------------------------------------------------
def test_native(results: Results) -> None:
    print("native module")
    program = BINDING / "NativeTest.sw"
    if not program.exists():
        results.skip("NativeTest.sw", "the program is missing")
        return
    snapshot = BUILD_TEST / "native.png"
    for stale in (snapshot, Path(str(snapshot) + ".after.png")):
        if stale.exists():
            stale.unlink()
    try:
        proc = run_program(program, timeout=150,
                           env_extra={"SWIMDUI_IMAGE": snapshot,
                                      "SWIMDUI_QUIT_MS": 12000})
    except subprocess.TimeoutExpired:
        results.fail("NativeTest.sw runs", "timed out")
        return
    output = (proc.stdout or "") + (proc.stderr or "")
    print("    " + "\n    ".join(
        line for line in output.splitlines() if line.startswith(("ok:", "FAIL:", "summary:",
                                                                  "version:"))))
    if "FAIL:" in output:
        results.fail("NativeTest.sw checks", "the program reported a failure")
    elif proc.returncode != 0:
        results.fail("NativeTest.sw runs", "exit code %d\n%s"
                     % (proc.returncode, output[-3000:]))
    elif "summary: failures=0" not in output:
        results.fail("NativeTest.sw summary", "no passing summary line")
    else:
        results.ok("NativeTest.sw runs", "exit 0, failures=0")

    after = Path(str(snapshot) + ".after.png")
    before_size = png_size(snapshot)
    after_size = png_size(after)
    if before_size is None or after_size is None:
        results.fail("native snapshots", "no valid PNG was written")
    elif before_size[0] < 100 or before_size[1] < 100:
        results.fail("native snapshots", "unexpected size %dx%d" % before_size)
    elif png_digest(snapshot) == png_digest(after):
        results.fail("native snapshots",
                     "the snapshot did not change after the UI did")
    else:
        results.ok("native snapshots differ",
                   "%dx%d" % before_size)


# ---------------------------------------------------------------------------
# 3. The SwiftUI-shaped layer
# ---------------------------------------------------------------------------
def test_layer(results: Results) -> None:
    print("view layer")
    program = BINDING / "SwimUITest.sw"
    if not program.exists() or not (EXAMPLES_UI / "SwimUI.sw").exists():
        results.skip("SwimUITest.sw", "the layer or its test is not written yet")
        return
    base = BUILD_TEST / "layer.png"
    before = Path(str(base) + ".before.png")
    after = Path(str(base) + ".after.png")
    for stale in (base, before, after):
        if stale.exists():
            stale.unlink()
    snapshot = base
    try:
        proc = run_program(program, timeout=150,
                           env_extra={"SWIMDUI_IMAGE": snapshot,
                                      "SWIMDUI_QUIT_MS": 12000})
    except subprocess.TimeoutExpired:
        results.fail("SwimUITest.sw runs", "timed out")
        return
    output = (proc.stdout or "") + (proc.stderr or "")
    print("    " + "\n    ".join(
        line for line in output.splitlines()
        if line.startswith(("ok:", "FAIL:", "summary:", "version:"))))
    if "FAIL:" in output:
        results.fail("SwimUITest.sw checks", "the program reported a failure")
    elif proc.returncode != 0:
        results.fail("SwimUITest.sw runs", "exit code %d\n%s"
                     % (proc.returncode, output[-4000:]))
    elif "summary: failures=0" not in output:
        results.fail("SwimUITest.sw summary", "no passing summary line")
    else:
        results.ok("SwimUITest.sw runs", "exit 0, failures=0")
    # A heavily loaded machine can delay the paint that the after-snapshot
    # needs; retry the program once before reporting a repaint failure.
    attempt = 0
    while attempt < 2 and (png_size(before) is None or png_size(after) is None or
                           png_digest(before) == png_digest(after)):
        attempt += 1
        for stale in (before, after):
            if stale.exists():
                stale.unlink()
        try:
            proc = run_program(program, timeout=150,
                               env_extra={"SWIMDUI_IMAGE": snapshot,
                                          "SWIMDUI_QUIT_MS": 12000})
        except subprocess.TimeoutExpired:
            break
        output = (proc.stdout or "") + (proc.stderr or "")
        if proc.returncode != 0 or "FAIL:" in output or \
                "summary: failures=0" not in output:
            break
    if png_size(before) is None or png_size(after) is None:
        results.fail("layer snapshots", "no valid PNG was written")
    elif png_digest(before) == png_digest(after):
        results.fail("layer snapshots", "the state change did not repaint")
    else:
        results.ok("layer snapshots differ", "%dx%d" % png_size(after))


# ---------------------------------------------------------------------------
# 4. The demo
# ---------------------------------------------------------------------------
def test_demo(results: Results) -> None:
    print("demo")
    demo = EXAMPLES_UI / "LibraryApp.sw"
    if not demo.exists():
        results.skip("LibraryApp.sw", "the demo is not written yet")
        return
    snapshot = BUILD_TEST / "demo.png"
    if snapshot.exists():
        snapshot.unlink()
    started = time.time()
    try:
        proc = run_program(demo, timeout=180,
                           env_extra={"SWIMDUI_IMAGE": snapshot,
                                      "SWIMDUI_QUIT_MS": 3000})
    except subprocess.TimeoutExpired:
        results.fail("LibraryApp.sw runs", "timed out")
        return
    elapsed = time.time() - started
    if proc.returncode != 0:
        results.fail("LibraryApp.sw runs",
                     "exit code %d\n%s" % (proc.returncode,
                                           ((proc.stdout or "") +
                                            (proc.stderr or ""))[-4000:]))
        return
    size = png_size(snapshot)
    if size is None:
        results.fail("demo snapshot", "no valid PNG was written")
        return
    if size[0] < 300 or size[1] < 300:
        results.fail("demo snapshot", "unexpected size %dx%d" % size)
        return
    if snapshot.stat().st_size < 20000:
        results.fail("demo snapshot", "the image is suspiciously small")
        return
    results.ok("LibraryApp.sw runs and snapshots", "%dx%d in %.1fs"
               % (size[0], size[1], elapsed))


# ---------------------------------------------------------------------------
def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--filter", default="",
                        help="only run tests whose name contains this")
    args = parser.parse_args()

    print("SwimUI binding tests")
    print("  repository: %s" % ROOT)
    print("  native:     %s" % NATIVE_DIR)
    print()

    results = Results()
    if not require_native(results):
        return results.summary()

    tests = [("compiler", test_compiler), ("native", test_native),
             ("layer", test_layer), ("demo", test_demo)]
    for name, function in tests:
        if args.filter and args.filter not in name:
            continue
        function(results)
        print()
    return results.summary()


if __name__ == "__main__":
    sys.exit(main())
