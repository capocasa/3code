#!/usr/bin/env python3
"""Build the tty tests in parallel, then run them one at a time.

With --shard i/n the tests are split into n duration-balanced subsets
(longest-processing-time over tests/tools/tty_times.txt, plus each
shard's compile cost) and only subset i is built and run; CI runs the
subsets as separate jobs, so each runner still runs one PTY test at a
time while the whole category takes a fraction of the wall time. Every
test of the selection lands in exactly one shard, so a shard run proves
what a full run proves for its subset.

`testament cat tty` compiles and runs each of the 55 tty files sequentially:
one full source compile per file, then the test. The tty tests are
PTY-scheduler-sensitive, so the run phase stays serial, but the compile phase
is pure CPU work and can use every core. This runner precompiles the test
binaries (and the two stub variants) with a worker pool, then executes the
binaries in file order with a per-test cap.

Testament's spec handling is preserved where the tty category uses it:
`disabled: "osx" / "win"` is honored, and a test's exit code is the verdict.
No tty test uses matrix/output/exitCode specs. Runs on the Windows runner
too (git-bash): the per-test kill is the process there, not its group.

Usage: parallel_tty.py [-j N] [--timeout SECS] [--build-only] [--list]
                  [--soak | --no-soak] [--shard i/n]
  -j N             compile workers (default: min(4, max(1, cpu_count - 1)))
  --timeout S      per-test run cap, 0 = off (default 720); a failed test
                  runs once more and is reported FLAKY if that passes
  --build-only     compile and stop
  --list           print the selected files and exit
  --soak           run only the soak tests in tests/tools/tty_soak.txt
  --no-soak        leave out the four stress tests in tty_soak.txt (the
                   default runs them, like every other tty test)
  --shard i/n      build and run only balanced subset i of n
"""
import argparse
import hashlib
import os
import re
import signal
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor, as_completed

ROOT = os.getcwd()
TTY = os.path.join(ROOT, "tests", "tty")
CACHE = os.path.join(ROOT, "nimcache", "parallel_tty")
NIMFLAGS = ["--hints:on", "-d:testing", "--nimblePath:build/deps/pkgs2"]
SOAK_LIST = os.path.join(ROOT, "tests", "tools", "tty_soak.txt")
TIMES_LIST = os.path.join(ROOT, "tests", "tools", "tty_times.txt")
# A stem missing from tty_times.txt: near the suite median, so an unknown
# test neither starves a shard nor lands all of them on one.
UNKNOWN_SECS = 3.0
# A test binary's compile (~10s) as its share of the compile pool's wall
# time: the pool runs 4 workers on the 4-core runner.
COMPILE_TEST_SECS = 2.5
# Binary variants the tty tests build through stub_helpers.binaryPath. The
# tag is Nim's `$secureHash(defines)` (sha1, first 16 hex chars, lowercase).
BINARY_VARIANTS = [
    ("3code_stub", "-d:ssl -d:providerStub --threads:on ",
     "-d:ssl -d:providerStub --threads:on", "default"),
    ("3code_stub", "-d:ssl -d:providerStub --threads:on -d:fastStubRetries",
     "-d:ssl -d:providerStub --threads:on -d:fastStubRetries", "fastStubRetries"),
    ("3code_stub", "-d:ssl -d:providerStub --threads:on -d:release",
     "-d:ssl -d:providerStub --threads:on -d:release", "release"),
    ("3code_stub", "-d:ssl -d:providerStub --threads:on -d:computerUse",
     "-d:ssl -d:providerStub --threads:on -d:computerUse", "computerUse"),
    ("3code_real", "-d:ssl -d:testPlainHttp --threads:on",
     "-d:ssl -d:testPlainHttp --threads:on", "real"),
    ("3code_quiet", "-d:ssl -d:testPlainHttp --threads:on -d:QuietTooLongMs=3000",
     "-d:ssl -d:testPlainHttp --threads:on -d:QuietTooLongMs=3000", "quiet"),
]


def read_stems(path):
    try:
        lines = open(path, encoding="utf-8").read().splitlines()
    except OSError:
        return set()
    return {l.strip() for l in lines
            if l.strip() and not l.lstrip().startswith("#")}


def read_times(path):
    times = {}
    try:
        for line in open(path, encoding="utf-8"):
            parts = line.split()
            if len(parts) == 2 and not parts[0].startswith("#"):
                times[parts[0]] = float(parts[1])
    except (OSError, ValueError):
        pass
    return times


def run_times():
    times = read_times(TIMES_LIST)
    # Fall back to Linux measurements for newly added tests.
    if platform() in ("win", "osx"):
        times.update(read_times(os.path.join(ROOT, "tests", "tools",
                                             f"tty_times_{platform()}.txt")))
    return times


def variants_of(path):
    """The BINARY_VARIANTS a single test builds (see needed_variants)."""
    return {v[3] for v in needed_variants([path])}


def variant_secs(kind):
    # Effective wall-time weight of an extra stub variant when compiled in
    # parallel with ccache enabled (keeps shard run times balanced instead of
    # over-penalizing the shard that owns the release/real/quiet stubs).
    return 20.0 if kind == "release" else 10.0


def shard_of(paths, index, count):
    """Subset `index` (1-based) of `count` duration-balanced subsets.

    Longest-processing-time: walk the tests from slowest to fastest (counting
    rare/expensive stub variants like `-d:release` or `real`/`quiet` up front
    so a short test that drags an 80s stub compile is placed early instead of
    stacking onto the heaviest shard) and append each to the shard whose
    resulting total load (existing load + incremental stub compile + test
    compile + run time) is smallest.
    """
    times = run_times()
    loads = [0.0] * count
    shards = [[] for _ in range(count)]
    built = [set() for _ in range(count)]
    secs = lambda p: times.get(os.path.basename(p)[:-4], UNKNOWN_SECS)
    rare_cost = lambda p: sum(
        variant_secs(v) for v in variants_of(p)
        if v not in ("default", "fastStubRetries")
    )
    for path in sorted(paths, key=lambda p: (-(secs(p) + rare_cost(p)), p)):
        vset = variants_of(path)
        def inc_compile(k):
            return COMPILE_TEST_SECS + sum(
                variant_secs(kind) for kind in (vset - built[k])
            )
        i = min(range(count), key=lambda k: (loads[k] + inc_compile(k), k))
        compile_secs = inc_compile(i)
        built[i] |= vset
        loads[i] += secs(path) + compile_secs
        shards[i].append(path)
    return sorted(shards[index - 1])


def platform():
    if sys.platform == "darwin":
        return "osx"
    if sys.platform.startswith("win"):
        return "win"
    if sys.platform.startswith("linux"):
        return "linux"
    return sys.platform


def disabled_on(path):
    try:
        text = open(path, encoding="utf-8", errors="replace").read(4096)
    except OSError:
        return []
    return re.findall(r'disabled:\s*"([^"]+)"', text)


def source_newer_than(binary, *inputs):
    try:
        bt = os.path.getmtime(binary)
    except OSError:
        return True
    for root in inputs:
        if os.path.isfile(root):
            if os.path.getmtime(root) > bt:
                return True
            continue
        for dirpath, _, names in os.walk(root):
            for n in names:
                if n.endswith(".nim") and os.path.getmtime(
                        os.path.join(dirpath, n)) > bt:
                    return True
    return False


def binary_path(out_name, defines):
    tag = hashlib.sha1(defines.encode()).hexdigest()[:16]
    out = os.path.join(ROOT, "build", out_name + "_" + tag)
    if platform() == "win":
        out += ".exe"
    return out


def needed_variants(selected):
    """Return only the BINARY_VARIANTS referenced by `selected` tests."""
    kinds = set()
    for path in selected:
        try:
            text = open(path, encoding="utf-8", errors="replace").read()
        except OSError:
            continue
        if re.search(r"ensureStubBinary\(\s*\)", text):
            kinds.add("default")
        if "-d:fastStubRetries" in text:
            kinds.add("fastStubRetries")
        if "-d:release" in text:
            kinds.add("release")
        if "-d:computerUse" in text and os.environ.get("DISPLAY"):
            kinds.add("computerUse")
        if "3code_real" in text:
            kinds.add("real")
        if "3code_quiet" in text:
            kinds.add("quiet")
    return [v for v in BINARY_VARIANTS if v[3] in kinds]


def default_jobs():
    cpus = os.cpu_count() or 2
    if os.environ.get("GITHUB_ACTIONS") == "true":
        return max(1, min(4, cpus))
    return min(4, max(1, cpus - 1))


def default_run_jobs():
    cpus = os.cpu_count() or 2
    if os.environ.get("GITHUB_ACTIONS") == "true" and cpus >= 3:
        return 3 if platform() == "osx" else 2
    return 1


def compile_one(args):
    kind, name, cmd, log = args
    start = time.monotonic()
    with open(log, "wb") as out:
        proc = subprocess.Popen(cmd, stdout=out, stderr=subprocess.STDOUT,
                                cwd=ROOT, start_new_session=True)
        rc = proc.wait()
    return kind, name, rc, time.monotonic() - start, log


def run_one(command, timeout, log):
    start = time.monotonic()
    with open(log, "wb") as out:
        proc = subprocess.Popen(command, stdout=out, stderr=subprocess.STDOUT,
                                cwd=ROOT, start_new_session=True)
        try:
            rc = proc.wait(timeout=timeout if timeout > 0 else None)
        except subprocess.TimeoutExpired:
            # No process groups on Windows (start_new_session is a no-op
            # there): kill the test itself and let its stub children see
            # the closing pty.
            if os.name == "nt":
                proc.kill()
            else:
                os.killpg(proc.pid, signal.SIGKILL)
            proc.wait()
            rc = -9
            out.write(b"\n[parallel_tty] killed: per-test timeout\n")
    return rc, time.monotonic() - start, log


def tail(path, n=40):
    try:
        data = open(path, "rb").read().decode("utf-8", "replace")
    except OSError:
        return ""
    lines = [re.sub(r"\[[0-9;]*m", "", l) for l in data.splitlines()]
    return "\n".join(lines[-n:])


def failure_excerpt(path, tail_n=40, before=25):
    """Return failure blocks from earlier in the log plus the tail.

    Multi-test suites like test_tty_functional keep running after a failed
    test, so dozens of subsequent `[OK]` lines can push the `[FAILED]` block
    out of a plain 40-line tail.
    """
    try:
        data = open(path, "rb").read().decode("utf-8", "replace")
    except OSError:
        return ""
    lines = [re.sub(r"\[[0-9;]*m", "", l) for l in data.splitlines()]
    if len(lines) <= tail_n:
        return "\n".join(lines)
    tail_start = len(lines) - tail_n
    fail_ranges = []
    for idx, line in enumerate(lines[:tail_start]):
        # "FAIL: " catches the iteration-style suites (test_submit_race_
        # real_stream) that report a failed iteration without a unittest block.
        if "[FAILED]" in line or "Unhandled exception:" in line or \
                line.startswith("FAIL: "):
            lo = max(0, idx - before)
            hi = min(tail_start, idx + 3)
            if fail_ranges and lo <= fail_ranges[-1][1]:
                fail_ranges[-1] = (fail_ranges[-1][0], max(fail_ranges[-1][1], hi))
            else:
                fail_ranges.append((lo, hi))
    parts = []
    for lo, hi in fail_ranges:
        parts.append(f"... lines {lo + 1}..{hi} ...")
        parts.extend(lines[lo:hi])
    if fail_ranges:
        parts.append(f"... tail (last {tail_n} lines) ...")
    parts.extend(lines[tail_start:])
    return "\n".join(parts)


def main():
    # Test logs carry the editor's own glyphs ("\u276f", "\u25a4"). On
    # Windows the console/locale encoding is cp1252 even when stdout is a
    # redirected file, so a single glyph in a failure excerpt raised
    # UnicodeEncodeError and killed the shard before the retry - the real
    # failure never reached the log. Escape what cannot be encoded
    # instead of dying: the excerpt keeps its ASCII and names the glyph
    # by codepoint.
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(encoding="utf-8", errors="backslashreplace")
    ap = argparse.ArgumentParser()
    ap.add_argument("-j", "--jobs", type=int, default=default_jobs())
    ap.add_argument("--run-jobs", type=int, default=default_run_jobs(),
                    help="concurrent test runners (default: 3 on macOS, 2 on other >=3-core CI, else 1)")
    ap.add_argument("--timeout", type=int, default=720)
    ap.add_argument("--build-only", action="store_true")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--soak", action="store_true",
                    help="run only the soak tests")
    ap.add_argument("--no-soak", action="store_true",
                    help="leave out the soak tests (default: run them)")
    ap.add_argument("--file", help="run only the stems listed in this file")
    ap.add_argument("--shard", metavar="i/n",
                    help="build and run only subset i of n")
    args = ap.parse_args()
    if args.soak and args.no_soak:
        ap.error("--soak and --no-soak are mutually exclusive")
    shard = None
    if args.shard:
        m = re.fullmatch(r"([1-9][0-9]*)/([1-9][0-9]*)", args.shard)
        if not m or int(m.group(1)) > int(m.group(2)):
            ap.error("--shard wants i/n with 1 <= i <= n, got " + args.shard)
        shard = (int(m.group(1)), int(m.group(2)))

    here = platform()
    files = sorted(f for f in os.listdir(TTY)
                   if f.startswith("test_") and f.endswith(".nim"))
    selected, skipped, tier_skipped = [], [], []
    soak = read_stems(SOAK_LIST)
    only = read_stems(args.file) if args.file else None
    if only is not None:
        known = {f[:-4] for f in files}
        missing = only - known
        if missing:
            ap.error("unknown test stem(s) in " + args.file + ": " +
                     ", ".join(sorted(missing)))
    for f in files:
        path = os.path.join(TTY, f)
        dis = disabled_on(path)
        if here in dis:
            skipped.append((f, ",".join(dis)))
        elif only is not None and f[:-4] not in only:
            continue
        elif args.soak and f[:-4] not in soak:
            tier_skipped.append((f, "non-soak"))
        elif args.no_soak and f[:-4] in soak:
            tier_skipped.append((f, "soak"))
        else:
            selected.append(path)
    if shard:
        selected = shard_of(selected, *shard)

    if args.list:
        for p in selected:
            print(p)
        for f, dis in skipped:
            print(f"SKIP {f} (disabled: {dis})")
        for f, why in tier_skipped:
            print(f"SKIP {f} ({why})")
        return 0

    flaky = []
    logdir = os.path.join(ROOT, "build", "parallel_tty_logs")
    os.makedirs(logdir, exist_ok=True)
    which = f"shard {shard[0]}/{shard[1]}, " if shard else ""
    run_workers = max(1, args.run_jobs)
    print(f"parallel_tty: {which}{len(selected)} files, {len(skipped)} disabled, "
          f"{len(tier_skipped)} other-tier, {args.jobs} compile workers, "
          f"{run_workers} run workers, run cap {args.timeout or 'off'}s", flush=True)

    # Compile only the stub/real binary variants this shard's tests actually
    # execute alongside the test binaries. Different output paths mean
    # different build locks; build_binary.sh's up-to-date check turns a warm
    # binary into a no-op.
    #
    # -d:noNotify keeps a turn-end in a spawned test child from firing a
    # real desktop notification (and, on macOS, from compiling tinotify's
    # Swift helper on first use).
    jobs = []
    for out_name, defines, flags, _ in needed_variants(selected):
        out = binary_path(out_name, defines)
        if source_newer_than(out, "src", "tests/testdata/stub"):
            jobs.append(("stub", os.path.basename(out),
                         ["sh", "tests/tools/build_binary.sh", out,
                          "src/threecode.nim", "-d:noNotify"] +
                         flags.split(),
                         os.path.join(logdir, "stub_" + os.path.basename(out) + ".log")))

    for path in selected:
        stem = os.path.basename(path)[:-4]
        binary = os.path.join(TTY, stem)
        if platform() == "win":
            binary += ".exe"
        if source_newer_than(binary, path, "src", "tests/tty_expect.nim",
                             "tests/stub_helpers.nim", "tests/ask_catalogue.nim",
                             "tests/ask_matrix_runner.nim",
                             "tests/spinner_stress_helpers.nim",
                             "tests/testdata/stub"):
            jobs.append(("test", stem,
                         ["nim", "c"] + NIMFLAGS +
                         ["--nimCache:" + os.path.join(CACHE, stem),
                          "--out:" + binary, path],
                         os.path.join(logdir, stem + ".compile.log")))

    failed = []
    total = len(jobs)

    def report(i, kind, name, rc, dur, log):
        if rc == 0:
            print(f"[build {i}/{total}] OK {kind} {name} "
                  f"({dur:.1f}s)", flush=True)
            return
        failed.append((kind, name, log))
        print(f"[build {i}/{total}] FAIL {kind} {name} "
              f"(rc={rc}, {dur:.1f}s)", flush=True)
        # Whole log, not a tail: the truncated block loses the
        # deferred-dump sections a test prints after its failure
        # (the settings_midturn config-write trace), and the
        # recovery patterns in ci_tests.sh then find nothing.
        print(tail(log, n=100000), flush=True)

    # build_binary.sh isolates each stub's cwd into its own nimcache dir, so
    # Windows linker response files (`threecode_linkerArgs.txt`) never collide
    # and all stub + test builds can share the worker pool.
    done = 0
    if jobs:
        with ThreadPoolExecutor(max_workers=args.jobs) as pool:
            futures = [pool.submit(compile_one, j) for j in jobs]
            for fut in as_completed(futures):
                done += 1
                report(done, *fut.result())

    if args.build_only:
        print(f"parallel_tty: build done, {len(failed)} failed", flush=True)
        return 1 if failed else 0

    run_failed = []
    times = run_times()
    run_order = selected
    if run_workers > 1:
        run_order = sorted(
            selected,
            key=lambda p: (-times.get(os.path.basename(p)[:-4], UNKNOWN_SECS), p))

    run_items = []
    for path in run_order:
        stem = os.path.basename(path)[:-4]
        binary = os.path.join(TTY, stem)
        if platform() == "win":
            binary += ".exe"
        if not os.path.isfile(binary):
            run_failed.append((stem, "not built"))
            print(f"[run] FAIL {stem}: not built", flush=True)
            continue
        # Compile once, then schedule independent, PID-isolated unittest
        # suites on the existing worker pool. Derive the filters from the
        # file so new suites run too. Retries reuse the same command.
        if (stem == "test_sandbox_ask_prompt" and run_workers > 1
                and platform() in ("win", "osx")):
            with open(path, encoding="utf-8") as source:
                suites = re.findall(r'^suite "([^"]+)":', source.read(), re.M)
            if len(suites) > 1:
                for i, suite in enumerate(suites, 1):
                    name = f"{stem}.{i}"
                    run_items.append((name, [binary, suite + "::*"],
                                      os.path.join(logdir, name + ".run.log")))
                continue
        run_items.append((stem, [binary], os.path.join(logdir, stem + ".run.log")))

    def retry_serial(stem, binary, first_rc, first_dur, first_log, label):
        # One retry, labeled and always serial: a PTY test's frame geometry
        # depends on when the child's paints land relative to the harness's
        # drains, and on a loaded runner a long suite (test_tty_functional)
        # trips that race in one of its 59 scenarios every few runs while
        # passing alone. The first failure is printed in full above the retry
        # so the flake stays visible; the verdict is the retry's.
        print(f"{label} FAIL {stem} (rc={first_rc}, "
              f"{first_dur:.1f}s); retrying once serially", flush=True)
        print(failure_excerpt(first_log), flush=True)
        rlog = os.path.join(logdir, stem + ".retry.run.log")
        rc, dur, rlog = run_one(binary, args.timeout, rlog)
        if rc == 0:
            flaky.append(stem)
            print(f"{label} PASS {stem} on retry "
                  f"({dur:.1f}s, FLAKY)", flush=True)
        else:
            run_failed.append((stem, rc))
            print(f"{label} FAIL {stem} (rc={rc}, "
                  f"{dur:.1f}s) on retry", flush=True)
            print(failure_excerpt(rlog), flush=True)

    total_runs = len(run_items) + len(run_failed)
    if run_workers == 1:
        for i, (stem, binary, log) in enumerate(run_items, 1):
            rc, dur, log = run_one(binary, args.timeout, log)
            label = f"[run {i}/{total_runs}]"
            if rc == 0:
                print(f"{label} PASS {stem} ({dur:.1f}s)", flush=True)
            else:
                retry_serial(stem, binary, rc, dur, log, label)
    else:
        to_retry = []
        done_runs = 0

        def exec_item(item):
            stem, binary, log = item
            rc, dur, log = run_one(binary, args.timeout, log)
            return stem, binary, rc, dur, log

        with ThreadPoolExecutor(max_workers=run_workers) as pool:
            futures = [pool.submit(exec_item, it) for it in run_items]
            for fut in as_completed(futures):
                stem, binary, rc, dur, log = fut.result()
                done_runs += 1
                label = f"[run {done_runs}/{total_runs}]"
                if rc == 0:
                    print(f"{label} PASS {stem} ({dur:.1f}s)", flush=True)
                else:
                    to_retry.append((stem, binary, rc, dur, log, label))
        for stem, binary, rc, dur, log, label in to_retry:
            retry_serial(stem, binary, rc, dur, log, label)

    print(f"parallel_tty: {which}{total_runs - len(run_failed)}/{total_runs} "
          f"passed, {len(skipped)} disabled, {len(tier_skipped)} "
          f"other-tier, {len(failed)} build failures" +
          (f", {len(flaky)} flaky (passed on retry): {' '.join(flaky)}"
           if flaky else ""), flush=True)
    if failed:
        print("build failures:", flush=True)
        for kind, name, _ in failed:
            print(f"  {kind} {name}", flush=True)
        # The error lines again, last: ci_tests.sh keeps only the final
        # 200 lines, and the whole-log block above has scrolled out of it
        # by the time the run phase ends.
        for _, _, log in failed:
            print(f"----- {os.path.basename(log)} (error lines) -----")
            for line in tail(log, n=100000).splitlines():
                if re.search(r"(?i)error|fatal|cannot|timed out|undefined|No such", line) \
                        and not line.startswith(("CC:", "Hint:")):
                    print(line, flush=True)
    if run_failed:
        print("run failures:", flush=True)
        for name, rc in run_failed:
            print(f"  {name} (rc={rc})", flush=True)
    return 1 if failed or run_failed else 0


if __name__ == "__main__":
    sys.exit(main())
