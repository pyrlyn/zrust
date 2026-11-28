# T7. Done

ZRust compiles programs with global memory and with pointers that carry a length. `zrust-codegen` turns every static of a unit into a global typed by the shape of its initializer, `[n x i8]` or a packed struct of byte runs and pointers; all of them are declared before any initializer or body is lowered, so statics may point at each other and at functions, and a static the unit only mentions is declared without a size. A relocation in a constant or an initializer becomes the address of what it points at: anonymous memory (one private global per allocation, read-only only when rustc says so), a function or a static, plus the offset the bytes hold. A pointer to a slice or a `str` is a pair of a data pointer and a length, and a place reached through one carries that length: `deref`, `index`, `constant_index` (also counted from the end), `subslice` of a slice, a struct whose last field is a slice or a `str`, `ref` and `address_of`, the `ptr_metadata` operator, the `raw_ptr` aggregate, the `unsize` cast of an array to a slice, pointer casts between wide pointers and from a wide one to a thin one, and transmutes of values that are not scalars.

Three things differ from the plan. The `len` rvalue is not lowered: the pinned rustc emits `ptr_metadata` in its place, so nothing could test it, and it stays refused. `subslice` of a slice and structs with an unsized tail, first listed as out of scope, came in, because slice patterns and `&Packet<[u8]>` need nothing beyond the length a place already carries. And the format did not change: ZRMIR stays at version 2.

Pull request: https://github.com/pyrlyn/zrust/pull/8 (commits `c296cfb`, `f49b1b6`, `be9b100`, `ff81afe`, `540011f`).

## How it was checked

- `zig build test --summary all` on macOS arm64: 197 of 197 steps, 9 of 9 unit tests. It includes `test-run-pass`, which builds the new programs `globals.rs`, `slices.rs`, `strings.rs` and `puts.rs` with stock rustc once and with zrust twice (plain and `-O`), runs all three and compares them with the header: exit code 0, and for `puts.rs` also the six lines it prints through the C library's `write`, `puts` and `fputs`.
- CI on `540011f`, run https://github.com/pyrlyn/zrust/actions/runs/45928095307: `build (macos-latest)` and `build (ubuntu-latest)` pass, and so does the SonarCloud quality gate. The Linux job is the only run of this part on x86_64.
- The LLVM IR of `globals.rs` was read by hand: a table of function pointers is `<{ ptr, ptr }>`, a pointer into the middle of another static is a byte `getelementptr` off its global, two statics that point at each other both resolve, a `static mut` is a `global` and not a `constant`, and the empty `str` is `inttoptr (i64 1 to ptr)`.
- Programs outside the part are refused with an error that names the construct, checked by hand: a call on a `dyn Trait`, `==` on two slice pointers, `[_, rest @ ..]` of an array, a `#[thread_local]` static, `&a[1..3]` and `==` on `str`.

SonarCloud failed the first head (`ff81afe`) on one line of `slices.rs`, a cast from `*const [u32]` to `*const [u8]`, which keeps a length that no longer matches the memory. The test only needed a cast between two wide pointers and now casts to `*const [i32]` (`540011f`); the code generator did not change.

## Known gaps

Those of the code generator are listed in `plan/README.md` ("Known gaps after A5, part 2"), those of the format in `docs/ZRMIR.md` §10. Beyond them:

- x86_64 was run only in CI; on a developer machine only aarch64 was.
- No committed test covers the refusals above: they were checked with scratch programs.
- The output was compared with stock rustc by what the programs do, not instruction by instruction: stock rustc's IR for these programs was not read.
- The intermediate commits of the pull request were not built one by one; only its final tree was tested.
