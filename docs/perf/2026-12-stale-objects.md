---
title: "Object files of a crate's earlier compilations"
tags:
  - zrust
  - research
---

# Object files of a crate's earlier compilations

Measurements for T22.12. On macOS the object files of a linked crate stay beside it for their debug information, and
under `-C incremental` every compilation names its objects anew. With the stable Cargo the objects of the earlier
compilations stayed in the target directory. The shim now removes them after the crate is linked.

## Summary

- The tokio test build after rebuilds of all test targets goes from 1,523.9 MB to 1,405.7 MB (−118.2 MB, −7.8%):
  2,397 object files under 6,363 names become 2,142 files under as many names.
- A build of the library alone, after ten rebuilds, goes from 157.0 MB to 144.7 MB, and does not grow any more: its
  object files are 11.3 MB after any number of rebuilds, where they were 21.3 MB after four and 23.6 MB after ten.
- A clean build is the same, in size and in time: there is nothing to remove.
- Removing the names costs time: 0.02 s of a rebuild of tokio's library, which leaves 257 names per compilation
  (the median rebuild went from 0.94 s to 0.98 s, the mean from 0.944 s to 0.972 s). The rebuilds of the library
  and one test, and of all test targets, are within the noise of the machine.
- With the Cargo of the nightly toolchain nothing changes: it removes a crate's output directory before every
  compilation, so there is nothing left to remove.
- A panic backtrace and a debugger session are the same after rebuilds with and without the change.

## Where the files come from

- **A suffix per compilation.** Under `-C incremental` rustc names the object of a unit
  `<stem>.<unit>.<suffix>.rcgu.o`, the suffix being 32 random bits it draws for the compilation
  (`OutputFilenames::temp_path_for_cgu`), so that it never writes over a file the incremental directory names too.
  A unit that is reused is a hard link under the new name; a unit that is compiled again is a new file.
- **Objects that stay.** rustc removes a crate's objects after linking it unless the debug information stays in
  them: `-C split-debuginfo=unpacked` with debug information on, which is what Cargo's `dev` profile asks for on
  macOS (`preserve_objects_for_their_debuginfo` in `rustc_codegen_ssa`). On Linux ZRust never keeps them.
- **Nobody removes the old ones.** rustc removes only the objects of the compilation it has just linked. So each
  rebuild leaves one more set of names. The names of reused units cost no space; the old objects of the units that
  were compiled again do, and so do the objects of a large crate's first compilation, which ZRust makes without
  incremental data (T22.9), in at most sixteen units, and which are named differently:
  `<stem>.<crate>.<crate id>-cgu.<n>.rcgu.o`.
- **The nightly Cargo** (1.102.0-nightly) gives every unit an output directory of its own and removes it before it
  runs rustc. Cargo 1.100.0 has the same directories and does not remove them.

## What the shim removes

After `link_binary` has returned without an error, from the directory of the crate's objects, every regular file
that is named as an object of this crate under this output's stem and is not one of the objects just linked
(`shim/src/stale_objects.rs`). A name counts only in one of the forms rustc makes: a numbered unit of the crate
(`<crate>.<8 to 16 hex digits>-cgu.<digits>`), or a unit's 25-digit base-36 hash with a compilation's 7-digit
suffix, or ZRust's own helpers unit in either form. Any other file is left alone, whatever its name starts and
ends with.

It does so only where all of this holds:

- Cargo runs the compilation (`CARGO_CRATE_NAME` is set). Cargo gives every unit file names of its own and compiles
  a unit once at a time. Outside of it two compilations may share a stem, a program and its tests built by hand
  into one directory, and then the objects of one are not the leftovers of the other.
- `-C save-temps` is not given, and the compilation reported no error.
- rustc kept the objects of this compilation. Where it removed them, it removed those of every earlier compilation
  as well.

A file that cannot be removed, or a directory that cannot be read, is a warning. With `ZRUST_CACHE_VERBOSE` the shim
reports `zrust: <crate>: removed <n> object files of earlier compilations`.

## Method

- tokio at `0dfdc6ac`, `dev` profile, features `full`, `CARGO_INCREMENTAL=1`, Cargo 1.100.0, rustc 1.102.0-nightly
  (nightly-2026-11-24), an Apple M3 Max in use by other work.
- "Before" is `main` at `66971bf`; "after" adds this change. Both run the same code generator, so the object files
  are the same.
- Clean build: `cargo test -p tokio --features full --lib --tests --no-run` into an empty target directory, median
  of 3, the builds alternating.
- Rebuilds: the body of one function of the library (`tokio/src/sync/batch_semaphore.rs`) is changed, and Cargo
  builds the library (`cargo build -p tokio --features full`), the library and one test
  (`cargo test … --test sync_mutex --no-run`), or all test targets. Each variant has its own target directory per
  scenario, built first and rebuilt once before the measured rebuilds; the order of the variants alternates between
  repeats.
- Two runs. Run 1: the clean builds, and 3 measured rebuilds per scenario, under load averages between 10 and 41.
  Run 2: 9 measured rebuilds of the two small scenarios, under load averages between 11 and 18. Times are medians.
- Sizes are the bytes of the files in MB of 10^6 bytes, a file with several hard links counted once
  (`scripts/target_size.py kinds`). Names are the paths that end in `.rcgu.o`.

## Sizes

Target directory, MB:

| | Before | After | Difference |
| --- | ---: | ---: | ---: |
| After a clean build of all test targets | 1,088.0 | 1,088.0 | 0 |
| After 4 rebuilds of all test targets | 1,523.9 | 1,405.7 | −118.2 |
| The library, after 4 rebuilds | 154.7 | 144.7 | −10.0 |
| The library, after 10 rebuilds | 157.0 | 144.7 | −12.3 |
| The library and one test, after 4 rebuilds | 293.0 | 282.7 | −10.3 |
| The library and one test, after 10 rebuilds | 295.1 | 282.7 | −12.4 |

Object files in it:

| | Before: MB | files | names | After: MB | files | names |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| After a clean build of all test targets | 271.1 | 903 | 903 | 271.1 | 903 | 903 |
| After 4 rebuilds of all test targets | 388.2 | 2,397 | 6,363 | 270.0 | 2,142 | 2,142 |
| The library, after 4 rebuilds | 21.3 | 382 | 1,060 | 11.3 | 272 | 272 |
| The library, after 10 rebuilds | 23.6 | 568 | 2,602 | 11.3 | 272 | 272 |
| The library and one test, after 4 rebuilds | 42.5 | 485 | 1,178 | 32.2 | 390 | 390 |
| The library and one test, after 10 rebuilds | 44.7 | 641 | 2,720 | 32.2 | 390 | 390 |

Nothing else in the directory differs. After the rebuilds of all test targets the object files are what the nightly
Cargo's build has (T22.11 measured 2,142 files, 269.4 MB, for it).

Nearly all of it is the first compilations of the large crates. The first rebuild after a clean build removes
their numbered objects, 126 files in 9 crates. Every rebuild after it removes 1,365 names in 9 crates, of which
only the units that were compiled again held space: for the library the difference is 10.0 MB after 4 rebuilds and
12.3 MB after 10, so 0.4 MB a rebuild.

## Times

Seconds, wall, with processor time in brackets:

| | Before | After |
| --- | ---: | ---: |
| Clean build of all test targets (run 1) | 14.45 (116.9) | 13.98 (115.2) |
| Rebuild of all test targets (run 1) | 8.88 (78.7) | 8.56 (78.9) |
| Rebuild of the library (run 2) | 0.94 (0.87) | 0.98 (0.89) |
| Rebuild of the library and one test (run 2) | 1.25 (1.68) | 1.27 (1.69) |

- A rebuild of the library removes 257 names, the 256 units of the compilation before it and the helpers unit.
  The means of the nine repeats are 0.944 s and 0.972 s wall, 0.873 s and 0.896 s of processor time.
- Timed inside the shim on 12 rebuilds of the library, the removal took 18 to 35 ms, 21 ms in the median: 0.08 ms
  a name, which is what the file system takes to remove one here.
- Removing the names on four threads took 18 ms in the median of 12 rebuilds, the two variants alternating. That
  is not worth the threads, and the shim removes the files one after another.
- The nightly Cargo pays the same for the same: it removes the unit's whole directory before the compilation.

With the nightly Cargo, rebuilds of all test targets (median of 3, alternating): 8.22 s (79.3) before and 7.81 s
(80.0) after; nothing is removed, and the target directory is 1,353.5 MB and 1,353.6 MB with 2,142 object files
(269.4 MB) in both.

## Checks

- **`zig build test`** on macOS: a compilation as Cargo runs it, into a directory with planted files, removes the
  three that are named as objects of earlier compilations of the crate (a hashed unit and the helpers unit with a
  compilation's suffix, a numbered unit) and leaves the three that only look like them (another crate's output, a
  stem that only starts with the crate's, a numbered unit of another crate). The same compilation without
  `CARGO_CRATE_NAME` removes none. The program runs afterwards. The shim's unit tests have the rule for a name.
- **A workspace of a shared library and a program**, every crate compiled with incremental data
  (`ZRUST_INCREMENTAL=always`), built and rebuilt twice after an edit of both crates: 74 object files after every
  build with the change; 74, 148 and 222 without it.
- **A panic backtrace** of that program after the rebuilds names the same functions with the same files and lines,
  with and without the change.
- **lldb** on it after the rebuilds: breakpoints set by name (`app::outer`, `deep::innermost`) and by line
  (`main.rs:3`) resolve, the program stops at them, the line breakpoint shows its source line, and `bt` lists the
  frames with files and lines. The session reads the same with and without the change. In both, a function that
  zjit compiled is found by its path only (`innermost` alone does not resolve), and a stop at its first instruction
  has no line: its debug information names it by its symbol.

## Limits

- **macOS only.** Only there do a linked crate's objects stay, so only there is anything removed, and the test in
  `zig build test` runs only there.
- **Only under Cargo.** A build system that sets no `CARGO_CRATE_NAME` keeps its old objects.
- **0.08 ms a name.** A crate of many units pays for it at every rebuild: 0.02 s for tokio's library.
- **A crate that is only archived keeps the objects of its last compilation**, which nothing reads: an executable's
  debug map names the members of the `.rlib`, not the files beside it (checked with a library and a program: with
  the library's objects moved away, a backtrace of the program has the same files and lines). rustc keeps them all
  the same, and so does this change. For tokio's library that is 11.3 MB.
- **An old executable of a failed build is not a concern**: the files go only after a link that succeeded.
