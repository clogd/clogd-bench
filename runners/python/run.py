"""Runs the benchmark scenarios against clogd-python and writes the results as JSON.

PYTHONPATH=../../implementations/clogd-python/src python3 run.py [--scenarios=FILE] [--out=FILE]
    [--version=TEXT] [--quick]
"""

from __future__ import annotations

import datetime
import gc
import json
import math
import platform
import sys
import sysconfig
import time
import tracemalloc
from collections.abc import Callable
from pathlib import Path

import clogd


class BenchRecord:
    """A record of a scenario."""

    __slots__ = ("_channel", "_fields", "_level", "_message")

    def __init__(self, channel: str, level: int, message: str, fields: dict[str, str]) -> None:
        self._channel = channel
        self._level = level
        self._message = message
        self._fields = fields

    def channel(self) -> str:
        return self._channel

    def level(self) -> int:
        return self._level

    def message(self) -> str:
        return self._message

    def template(self) -> str | None:
        return None

    def field(self, path: str) -> object:
        return self._fields.get(path, clogd.MISSING)


def measure(batch: Callable[[int], None], target_ns: float, rounds: int, per_call: int = 1) -> dict[str, object]:
    """Times batch, which runs an operation per_call times for each of n, and returns nanoseconds
    per operation.

    The batch size is calibrated so that one round takes about target_ns; the result is the median
    and the fastest of rounds rounds, after one round to warm up.
    """
    n = 1
    while True:
        t = time.perf_counter_ns()
        batch(n)
        elapsed = time.perf_counter_ns() - t
        if elapsed >= target_ns / 8 or n >= 1 << 30:
            break
        n *= 2
    n = max(1, math.ceil(n * target_ns / max(elapsed, 1)))
    batch(n)
    times = []
    for _ in range(rounds):
        t = time.perf_counter_ns()
        batch(n)
        times.append((time.perf_counter_ns() - t) / (n * per_call))
    times.sort()
    return {
        "ns_median": round(times[rounds // 2], 2),
        "ns_min": round(times[0], 2),
        "iterations": n * per_call,
        "rounds": rounds,
    }


def held_bytes(load: Callable[[], object]) -> int:
    """The memory a loaded configuration holds, as tracemalloc counts it."""
    gc.collect()
    tracemalloc.start()
    try:
        before = tracemalloc.get_traced_memory()[0]
        kept = load()
        gc.collect()
        after = tracemalloc.get_traced_memory()[0]
    finally:
        tracemalloc.stop()
    del kept
    return max(0, after - before)


def machine() -> str:
    """The system and architecture as the other runners name them: linux, macos, windows; x86_64, aarch64."""
    system = {"darwin": "macos"}.get(sys.platform, sys.platform.rstrip("0123456789"))
    system = {"win": "windows"}.get(system, system)
    arch = {"amd64": "x86_64", "arm64": "aarch64"}.get(platform.machine().lower(), platform.machine().lower())
    cpu = ""
    try:
        for line in Path("/proc/cpuinfo").read_text().splitlines():
            if line.startswith("model name") and ":" in line:
                cpu = line.split(":", 1)[1].strip()
                break
    except OSError:
        pass
    return f"{system} {arch}, {cpu}" if cpu else f"{system} {arch}"


def runtime() -> str:
    threading = ", free-threaded" if sysconfig.get_config_var("Py_GIL_DISABLED") else ""
    return f"{platform.python_implementation()} {platform.python_version()}{threading}"


def main() -> int:
    options: dict[str, str | bool] = {}
    for arg in sys.argv[1:]:
        name, eq, value = arg.removeprefix("--").partition("=")
        if name not in ("scenarios", "out", "version", "quick"):
            print(f"Unknown argument {arg}", file=sys.stderr)
            return 2
        options[name] = value if eq else True
    scenarios_file = str(options.get("scenarios") or Path(__file__).parent / "../../scenarios/scenarios.json")
    quick = options.get("quick") is True
    target_ns, rounds = (5e6, 3) if quick else (1e8, 7)

    scenarios = json.loads(Path(scenarios_file).read_text(encoding="utf-8"))["scenarios"]
    results: list[dict[str, object]] = []
    failures: list[str] = []
    sink = 0  # keeps every result alive

    for s in scenarios:
        name = s["name"]
        env = dict(s["env"])
        profiles = [clogd.Profile.CORE] if s["profiles"] == "core" else None

        def load(env: dict[str, str] = env, profiles: list[clogd.Profile] | None = profiles) -> clogd.Config:
            return clogd.load(env, profiles=profiles)

        try:
            config = load()
        except clogd.ConfigError as e:
            failures.append(f"{name}: {e}")
            continue
        f = config.filter(s["sink"])
        if f is None:
            failures.append(f"{name}: no filter for sink {s['sink']}")
            continue
        records = [
            BenchRecord(r["channel"], r["level"], r.get("message", ""), r.get("fields", {})) for r in s["records"]
        ]

        # The decisions must be right before the timing counts.
        for i, (r, expected) in enumerate(zip(records, (r["allowed"] for r in s["records"]), strict=True)):
            allows = f.allows(r)
            may = f.may_allow(r.level(), r.channel())
            if allows != expected or (allows and not may):
                failures.append(
                    f"{name}: record {i} ({r.channel()}, {r.level()}): "
                    f"allows {allows}, may_allow {may}, expected {expected}"
                )
        baseline = s.get("baseline")
        if baseline is not None:
            for i, r in enumerate(records):
                if (r.level() >= baseline["channels"].get(r.channel(), baseline["default"])) != s["records"][i][
                    "allowed"
                ]:
                    failures.append(f"{name}: the baseline decides record {i} differently")

        # Measured before the timings, and with tracemalloc off while they run.
        memory = {"scenario": name, "operation": "memory", "bytes": held_bytes(load)}

        # 64 records, repeated from the scenario's. The timed loops go through them in an inner loop
        # over a list, which CPython runs in C, and count in a local: indexing with i & 63 and adding
        # to the nonlocal sink per record cost more than a plain level check.
        recs = [records[i % len(records)] for i in range(64)]
        pairs = [(r.level(), r.channel()) for r in recs]

        def time_load(n: int, load: Callable[[], clogd.Config] = load) -> None:
            nonlocal sink
            for _ in range(n):
                sink += len(load().sinks())

        def time_allows(
            n: int, allows: Callable[[BenchRecord], bool] = f.allows, recs: list[BenchRecord] = recs
        ) -> None:
            nonlocal sink
            passed = 0
            for _ in range(n):
                for r in recs:
                    if allows(r):
                        passed += 1
            sink += passed

        def time_may_allow(
            n: int, may: Callable[[int, str], bool] = f.may_allow, pairs: list[tuple[int, str]] = pairs
        ) -> None:
            nonlocal sink
            passed = 0
            for _ in range(n):
                for level, channel in pairs:
                    if may(level, channel):
                        passed += 1
            sink += passed

        results.append({"scenario": name, "operation": "load", **measure(time_load, target_ns, rounds)})
        results.append({"scenario": name, "operation": "allows", **measure(time_allows, target_ns, rounds, 64)})
        results.append(
            {"scenario": name, "operation": "may_allow", **measure(time_may_allow, target_ns, rounds, 64)}
        )
        if baseline is not None:
            thresholds: dict[str, int] = baseline["channels"]
            fallback: int = baseline["default"]

            def time_baseline(
                n: int,
                thresholds: dict[str, int] = thresholds,
                fallback: int = fallback,
                pairs: list[tuple[int, str]] = pairs,
            ) -> None:
                nonlocal sink
                get = thresholds.get
                passed = 0
                for _ in range(n):
                    for level, channel in pairs:
                        if level >= get(channel, fallback):
                            passed += 1
                sink += passed

            results.append(
                {"scenario": name, "operation": "baseline", **measure(time_baseline, target_ns, rounds, 64)}
            )
        results.append(memory)

    if failures:
        print("Wrong decisions, so no timings:\n  " + "\n  ".join(failures), file=sys.stderr)
        return 1

    document = {
        "format": 1,
        "implementation": "clogd-python",
        "language": "Python",
        "version": options.get("version") or "unknown",
        "runtime": runtime(),
        "machine": machine(),
        "date": datetime.datetime.now(datetime.UTC).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "quick": quick,
        "results": results,
    }
    text = json.dumps(document, indent=2) + "\n"
    out = options.get("out")
    if isinstance(out, str) and out:
        Path(out).write_text(text, encoding="utf-8")
    else:
        sys.stdout.write(text)
    if sink < 0:
        print(sink, file=sys.stderr)  # never: the use makes the results observable
    return 0


if __name__ == "__main__":
    sys.exit(main())
