# T72. A JIT program starts from its stored image

[PR 156](https://github.com/pyrlyn/zrust/pull/156), merged as `98deaad`.

`zrust-jit` keeps a program's linked image beside its kept objects, starts from it, and after an edit links only the
inputs that changed. What is stored, what makes a full link necessary and the `ZRUST_JIT_IMAGE` switch are in
[ZJIT](../../docs/ZJIT.md#the-stored-image). Two things differ from the first design, both because real Cargo builds
never patched the image otherwise: the files lie beside a unit's `out`, which Cargo empties, and the names of kept
objects leave out rustc's tag of its run.

[Measured](../../docs/perf/t72/results.md) on `rust-analyzer --version`, 20 alternating rounds, median:

| Start | before, ms | after, ms |
| --- | ---: | ---: |
| nothing changed | 117 | 32 |
| `parser` edited | 117 | 38 |
| `ide_db` edited | 116 | 58 |
| `rust_analyzer` library edited | 116 | 96 |
| `hir_ty` edited, the largest crate | 115 | 132 |

The start that stores the image takes 223 ms, once. On disk the image is 111 MiB and the patch up to 22 MiB. No build
gets faster, and against the 2.5 s body-edit loop of T45 the gain is 1 to 3%. Programs under 32 MiB gain about 0.3 ms
and are not stored.

Checked by the unit tests on objects made by zjit and by `zig build test-jit-image`, which runs real programs through
edits, random edits, damage and faults, and Cargo builds. Five deliberate breakages of the patching code each fail at
least one of its parts. The `symbols`, `highlight` and `parse` output of rust-analyzer was the same from the image as
from a full link, also after edits of four crates. CI passed on Linux, macOS and Windows before the merge.

Left open:

- The whole loop from an edit to rust-analyzer's first answer is not timed: its build did not fit on the disk.
- After an edit of a crate as large as `hir_ty` the first start is slower than a full link. The unit of an edit is a
  whole archive; patching by archive member would be the way to lower that.
