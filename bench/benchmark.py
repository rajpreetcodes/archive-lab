"""Compare the Archive Lab and official 7-Zip CLIs on Windows."""

import argparse
import ctypes
import json
import platform
import random
import statistics
import subprocess
import tempfile
import time
from ctypes import wintypes
from pathlib import Path


ENTRY_COUNT = 2048
MIB = 1024 * 1024
WARMUPS = 2


class MemoryCounters(ctypes.Structure):
    _fields_ = [
        ("cb", wintypes.DWORD),
        ("page_faults", wintypes.DWORD),
        ("peak_working_set", ctypes.c_size_t),
        ("working_set", ctypes.c_size_t),
        ("peak_paged_pool", ctypes.c_size_t),
        ("paged_pool", ctypes.c_size_t),
        ("peak_nonpaged_pool", ctypes.c_size_t),
        ("nonpaged_pool", ctypes.c_size_t),
        ("pagefile", ctypes.c_size_t),
        ("peak_pagefile", ctypes.c_size_t),
    ]


def peak_memory_query():
    query = ctypes.WinDLL("psapi", use_last_error=True).GetProcessMemoryInfo
    query.argtypes = [wintypes.HANDLE, ctypes.POINTER(MemoryCounters), wintypes.DWORD]
    query.restype = wintypes.BOOL
    return query


def measure(command, query):
    start = time.perf_counter_ns()
    with subprocess.Popen(command, stdout=subprocess.DEVNULL) as process:
        status = process.wait()
        elapsed = time.perf_counter_ns() - start
        if status:
            raise subprocess.CalledProcessError(status, command)
        counters = MemoryCounters()
        counters.cb = ctypes.sizeof(counters)
        # CPython retains the Windows process handle until the Popen object is released.
        if not query(int(process._handle), ctypes.byref(counters), counters.cb):
            raise ctypes.WinError(ctypes.get_last_error())
        if not counters.peak_working_set:
            raise RuntimeError("Windows returned an empty peak working set")
    return {"wall_ns": elapsed, "peak_working_set_bytes": counters.peak_working_set}


def make_corpus(root):
    corpus = root / "corpus"
    (corpus / "entries").mkdir(parents=True)
    for index in range(ENTRY_COUNT):
        (corpus / "entries" / f"item-{index:04d}.txt").write_bytes(
            f"archive-lab record {index:04d}\n".encode() * 12
        )
    payload = random.Random(42).randbytes(8 * MIB) + bytes(range(256)) * 32768
    (corpus / "payload.bin").write_bytes(payload)
    return corpus, payload


def check_listing(archive, seven_zip, archive_lab):
    reference = subprocess.check_output(
        [seven_zip, "l", "-slt", "-sccUTF-8", archive], encoding="utf-8"
    ).split("----------\n", 1)[1]
    expected = {}
    for block in reference.strip().split("\n\n"):
        fields = dict(line.split(" = ", 1) for line in block.splitlines() if " = " in line)
        expected[fields["Path"].replace("\\", "/").rstrip("/")] = int(fields["Size"])

    listing = subprocess.check_output([archive_lab, "list", archive], encoding="utf-8")
    actual = {}
    for line in listing.splitlines():
        size, _, quoted_name = line.split("\t", 2)
        actual[json.loads(quoted_name).rstrip("/")] = int(size)
    if len(expected) != ENTRY_COUNT + 2 or actual != expected:
        raise RuntimeError(f"archive listings differ for {archive.name}")
    return len(actual)


def benchmark_workload(archive, root, action, payload, tools, query, runs):
    seven_zip, archive_lab = tools
    samples = {"7zip": [], "archive_lab": []}
    for round_index in range(WARMUPS + runs):
        # Alternate the first executable in each pair to reduce order bias.
        order = tuple(samples) if round_index % 2 == 0 else tuple(reversed(samples))
        for tool in order:
            if action == "list":
                commands = {
                    "7zip": [seven_zip, "l", "-ba", archive],
                    "archive_lab": [archive_lab, "list", archive],
                }
                sample = measure(commands[tool], query)
            else:
                with tempfile.TemporaryDirectory(dir=root) as folder:
                    destination = Path(folder) / "payload.bin"
                    commands = {
                        "7zip": [seven_zip, "e", f"-o{folder}", archive, "payload.bin"],
                        "archive_lab": [archive_lab, "extract", archive, "payload.bin", destination],
                    }
                    sample = measure(commands[tool], query)
                    if destination.read_bytes() != payload:
                        raise RuntimeError(f"{tool} extracted different bytes from {archive.name}")
            if round_index >= WARMUPS:
                samples[tool].append(sample)
    return samples


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--seven-zip", type=Path, required=True)
    parser.add_argument("--archive-lab", type=Path, required=True)
    parser.add_argument("--runs", type=int, default=15)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if platform.system() != "Windows" or args.runs < 3:
        parser.error("use Windows and at least three measured runs")
    seven_zip = args.seven_zip.resolve(strict=True)
    archive_lab = args.archive_lab.resolve(strict=True)
    query = peak_memory_query()
    version = subprocess.check_output([seven_zip, "i"], text=True).strip().splitlines()[0]
    results = {
        "platform": platform.platform(),
        "reference_version": version,
        "runs_per_tool": args.runs,
        "warmups_per_tool": WARMUPS,
        "payload_bytes": 16 * MIB,
        "executable_bytes": {"7zip": seven_zip.stat().st_size, "archive_lab": archive_lab.stat().st_size},
        "workloads": [],
    }
    with tempfile.TemporaryDirectory(prefix="archive-lab-bench-") as folder:
        root = Path(folder)
        corpus, payload = make_corpus(root)
        for label, suffix, flags in (
            ("ZIP Deflate", "zip", ["-mm=Deflate"]),
            ("7z solid LZMA2", "7z", ["-m0=LZMA2", "-md=8m", "-ms=on"]),
        ):
            archive = root / f"corpus.{suffix}"
            subprocess.run(
                [seven_zip, "a", f"-t{suffix}", "-mx=3", "-mmt=1", *flags, archive, "entries", "payload.bin"],
                cwd=corpus, stdout=subprocess.DEVNULL, check=True,
            )
            entries = check_listing(archive, seven_zip, archive_lab)
            for action in ("list", "extract"):
                samples = benchmark_workload(
                    archive, root, action, payload, (seven_zip, archive_lab), query, args.runs
                )
                results["workloads"].append({
                    "archive": label, "operation": action, "entries": entries,
                    "archive_bytes": archive.stat().st_size, "samples": samples,
                })
                medians = [statistics.median(s["wall_ns"] for s in rows) / 1e6 for rows in samples.values()]
                print(f"{label} {action}: 7-Zip {medians[0]:.2f} ms, Archive Lab {medians[1]:.2f} ms", flush=True)

    args.output.write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
