# Archive Lab

A Rust CLI for inspecting ZIP and native `.7z` archives and extracting one named file. It recreates two 7-Zip workflows in Rust. Official 7-Zip serves as the reference for compatibility tests and benchmarks.

In the Windows benchmark, **Archive Lab listed entries 2.32× to 2.59× as fast and used 37% to 57% less peak memory across the four workloads**. Official 7-Zip extracted the test file faster in both formats. [See the results and method](#benchmarks).

## Quick start

Requires Rust 1.93 or newer. Run from the repository root with an archive you already have.

```sh
cargo build --release --locked
cargo run --release --locked -- list sample.7z
cargo run --release --locked -- extract sample.7z 'nested/file.txt' file.txt
```

Use the entry name shown by `list`, including any directory components. The destination is an explicit file path. Extraction stages the decoded bytes in the destination directory and preserves any file already at that path.

## Format support

| Format | List | Extract one file |
| --- | --- | --- |
| ZIP | Entry sizes, methods, and names | Store and Deflate |
| 7z | Entry sizes, methods, and names | Unencrypted Copy, LZMA, and LZMA2, including solid archives |

Archive input is limited to 128 MiB and the selected entry to 64 MiB. For `.7z`, the target compression block is limited to 512 MiB of decoded data. The scope is listing and single-file extraction. Archive creation, encryption, and a graphical file manager are outside this project's scope.

## Benchmarks

**Baseline** is the standalone x64 7-Zip 26.06 console executable (`7za.exe`). Archive Lab was built with `cargo build --release --locked` using Rust 1.100.1. Measurements ran on Windows 11 build 26300 with a Ryzen 5 4600H and 15.4 GiB of usable RAM. [7-Zip 26.06 release](https://github.com/ip7z/7zip/releases/tag/26.06)

| Workload | 7-Zip time | Archive Lab time | Time result | 7-Zip peak memory | Archive Lab peak memory | Memory change |
| --- | ---: | ---: | --- | ---: | ---: | ---: |
| List ZIP Deflate | 35.98 ms | 13.91 ms | 2.59× as fast | 7.94 MiB | 4.79 MiB | 39.6% less |
| List solid 7z LZMA2 | 33.28 ms | 14.35 ms | 2.32× as fast | 7.59 MiB | 4.78 MiB | 37.0% less |
| Extract 16 MiB from ZIP Deflate | 54.41 ms | 284.95 ms | 5.24× as long | 9.10 MiB | 5.00 MiB | 45.0% less |
| Extract 16 MiB from solid 7z LZMA2 | 67.55 ms | 322.95 ms | 4.78× as long | 32.20 MiB | 13.71 MiB | 57.4% less |

The Archive Lab executable measured **0.72 MiB**, versus **1.27 MiB** for `7za.exe`, a **42.9% smaller executable** for a narrower feature set.

Each archive contains 2,048 small text files, a directory entry, and a 16 MiB binary file. Both CLIs listed the same 2,050 names and sizes, and every timed extraction reproduced the original 16 MiB file exactly. The table reports medians from 15 fresh launches per tool and workload after two warmups. The harness alternates run order and measures wall time including process startup and output I/O. Peak memory is the Windows peak working set of the child process. [Current samples](bench/windows-2026-12-13-streaming.json) · [Windows memory counter](https://learn.microsoft.com/en-us/windows/win32/api/psapi/ns-psapi-process_memory_counters)

These are CLI measurements on one machine. Listing formats differ. Archive Lab stages and syncs extraction output before publishing it, while the baseline uses 7-Zip's normal extraction command. Streaming the selected 7z entry lowered Archive Lab's peak memory from 45.74 MiB in the initial benchmark to 13.71 MiB. [Initial benchmark samples](bench/windows-2026-12-13.json)

### Run the benchmark

Use Windows, CPython 3.9 or newer, and an official 7-Zip console build. The script generates its fixtures and needs no downloads beyond the executables.

```powershell
cargo build --release --locked
python .\bench\benchmark.py --seven-zip 'C:\path\to\7za.exe' --archive-lab .\target\release\archive-lab.exe --output .\target\benchmark.json
```

## Compatibility checks

Official 7-Zip creates and extracts six archives for the end-to-end suite. The suite compares each listing and all 24 extracted files byte for byte. Fixtures include a nested Unicode name, empty and binary files, and both solid and non-solid `.7z`. The suite also checks missing entries, truncated input, a bad 7z checksum, and overwrite protection.

```powershell
cargo build --release --locked
& .\verify.ps1 -Reference7Zip 'C:\path\to\7za.exe'
```

## How it works

Archive Lab identifies native 7z by its file signature. It delegates decoding and checksum checks to `zip` and `sevenz-rust2`. The application handles entry selection, resource limits, and final file output. Both formats stream the selected file through a bounded write buffer. The solid 7z path may have to decode earlier entries in the same block to reach the selected file. [Rust `Read`](https://doc.rust-lang.org/std/io/trait.Read.html) · [7z format](https://github.com/ip7z/7zip/blob/26.06/DOC/7zFormat.txt)

The project began with a local REA inspection of the official 7-Zip executable. That inspection identified Windows file I/O imports. The observable contract for the Rust implementation came from the listings and bytes produced by the reference CLI on local fixtures. [REA CLI guide](https://github.com/morluto/rea/blob/main/docs/getting-started/cli.md)
