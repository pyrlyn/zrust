---
status: in progress
priority: P2
complexity: 5
readiness: 90%
agent: Claude Code / claude-opus-5-6
---

# T72. Keep a program's linked image and patch it after an edit

Stage 5 of [T55](../T55/task.md) ("Link once"). `zrust-jit` links the whole program in memory at every start. For
rust-analyzer that is 125 ms a launch, nearly all of it work whose result is the same as last time.

Done means: a program that did not change starts from its stored image, and after an edit the runner replaces in that
image only the objects of the inputs that changed. Thread-locals, unwinding, initializers and the debugger behave as
after a full link. Every doubt is a full link with a named reason, and a store that is missing, damaged or cannot be
written never fails a run. Measured on rust-analyzer and on a small program, before and after.

A throwaway prototype showed the ceiling before this task was opened: 125.3 → 41.5 ms (p50, 30 alternating rounds of
`rust-analyzer --version`) for about 100 MiB on disk. That is about 3% of the 2.5 s body-edit loop of T45, and it makes
no build faster. The owner decided to build it anyway.

The idea of patching the image of the previous run in place comes from Anthropic's Rattle
(<https://github.com/anthropics/rattle>, Apache-2.0, checked 2026-12-21). Only the idea is taken.

## Design

- **What is stored.** `<output>.jit/image`: the code and data as linked, the places that hold an absolute address with
  what each points at, the names bound to dynamic libraries, thread-local descriptors, the unwind table; and for
  patching, who defines each global, and where other inputs refer to it. Code reaches data by `adrp` and branches, so
  the bytes do not depend on where the image is mapped.
- **When it is valid.** The runner's executable is the same file, the machine was not restarted since, and every input
  has the same device, inode, size, modification and change time, or the same contents. Anything else is an edit or a
  full link.
- **An edit.** The unit is an input: an object, or an archive with every member loaded from it. The new objects go into
  spare room behind the code and the data, with a GOT, stubs and unwind table of their own; the references of other
  inputs are pointed at the new addresses; the old objects stay, dead. The next edit of the same inputs takes the same
  room again.
- **What makes patching the same as linking.** Whatever a link resolves by the order of its inputs, or by a file the
  patch does not read, is a full link with a named reason. The list is in `docs/ZJIT.md`.
- **Writing.** The image is not written again after an edit: a copy, even a copy-on-write clone, is not in the system's
  cache and cost the next start about 50 ms. A second file, `patch`, holds what the edits put on top. Both are renamed
  into place, so a run that has the old one open keeps it. One process stores at a time.
- **Cargo.** It empties a unit's `out` before each build, so the files lie beside it; and rustc puts a tag of its run
  into the names of an incremental build's objects, so the kept objects leave it out.
- **Disk.** A program is stored from its second start, so a test that runs once per build costs nothing. Programs under
  32 MiB are not stored: they link in a few milliseconds.

## Execution plan

1. `src/jit/link.zig`: split layout from placement, let a definition be an address inside an existing image, and note
   while relocating what a stored image needs. The ordinary link stays as it is.
2. `src/jit/image.zig`: write, check, load and patch. `src/jit/unwind.zig`: one table per range.
3. `src/jit_main.zig`: use the image, or say why not (`ZRUST_JIT_IMAGE`).
4. Unit tests on objects made by zjit; `tests/support/jit-image.py` on real programs: every kind of edit T55 lists,
   panics, thread-locals, a debugger, damage, a full disk, several starts at once.
5. Alternating A/B rows on rust-analyzer and a small program: unchanged, after an edit, the start that stores, and the
   size on disk. Results in `docs/perf/t72/`, the behaviour in `docs/ZJIT.md`.
