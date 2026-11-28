# T8. Done

ZRust compiles programs with enums. `zrust-codegen` lowers the `discriminant` rvalue, the `set_discriminant` statement, the `downcast` projection with the fields behind it, and the `adt` aggregate of a variant, in both encodings rustc uses. A place remembers the variant it is seen as, and a field takes its offset from the layout of that variant. A tag that holds the discriminant is widened to the discriminant's type with the tag's own signedness; a niche is decoded with one wrapping subtraction, one unsigned comparison and a `select`. The tag may be an integer, a `bool` or a pointer. A variant is built fields first, tag last, and for the variant a niche belongs to nothing is written. The `cmp` operator is `llvm.scmp` or `llvm.ucmp`, whose -1, 0 and 1 are how rustc stores `core::cmp::Ordering`.

Two things differ from the plan. How a tag stands for a discriminant is in its own file, `src/codegen/enums.zig`, and not in `function.zig`: it works on values alone, like `rvalue.zig`. And no test program makes the pinned rustc emit `set_discriminant`, so the statement is covered by a check that is not part of the test suite (below). The format did not change: ZRMIR stays at version 2.

Pull request: https://github.com/pyrlyn/zrust/pull/9 (commits `71d82df`, `a60c87e`, `fe31cbb`, `c87372d`, `3389b77`).

## How it was checked

- `zig build test --summary all` on macOS arm64: 221 of 221 steps. It includes `test-run-pass`, which builds the new programs `variants.rs`, `options.rs` and `ordering.rs` with stock rustc once and with zrust twice (plain and `-O`), runs all three and compares them with the header: exit code 0, where every failed check of a program returns its own code.
- CI on `3389b77`, run https://github.com/pyrlyn/zrust/actions/runs/46147439954: `build (macos-latest)` and `build (ubuntu-latest)` pass, and so does the SonarCloud quality gate. The Linux job is the only run of this part on x86_64.
- `set_discriminant`: the ZRMIR of `variants.rs` and `options.rs` was rewritten by a scratch script so that every variant without fields (23 and 21 statements, with direct tags and with niches) is set through the statement instead of an aggregate. The LLVM IR is identical to that of the original files, and both programs still exit with 0.
- The unoptimised LLVM IR of `options.rs` was read by hand for three functions: a `match` on `Option<Option<bool>>` decodes two niches of one byte (the values 255 and 2 the layouts name), `Option<&u32>::is_some` compares the pointer through `ptrtoint`, and `None` of an `Option<fn(u32) -> u32>` stores `null`.
- Inconsistent input is refused and not compiled, checked by editing ZRMIR by hand: a variant index an enum does not have, in `set_discriminant` and in `downcast`, and a niche that has no value for the variant being written.

SonarCloud failed the first head (`c87372d`) on one line of `variants.rs`: an enum without a `repr` whose discriminant `0x1_0000_0000` does not fit a 32-bit `isize`. The enum now says `#[repr(u64)]` (`3389b77`); the code generator did not change.

## Known gaps

Those of the code generator are listed in `plan/README.md` ("Known gaps after A5, part 3"), those of the format in `docs/ZRMIR.md` §10. Beyond them:

- x86_64 was run only in CI; on a developer machine only aarch64 was.
- No committed test covers `set_discriminant` or the refusals above: they were checked with scratch files.
- A field or a tag of a variant that cannot exist, and a type without values, are refused by code no input reached: the test programs contain neither.
- The output was compared with stock rustc by what the programs do, not instruction by instruction: stock rustc's IR for these programs was not read.
- The intermediate commits of the pull request were not built one by one; only its final tree was tested.
