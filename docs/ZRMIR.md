---
title: "ZRMIR"
tags:
  - zrust
  - spec
---

# ZRMIR

ZRMIR is the interchange format between the two halves of ZRust: the Rust shim (`shim/`), which runs inside rustc, writes it, and `zrust-codegen`, the Zig backend, reads it. It carries everything rustc knows that code generation needs — monomorphic MIR bodies, types, layouts, function ABIs, constants and global memory — so that the Zig side never has to ask rustc anything.

This document specifies **version 13**. The data model is declared twice, and both declarations follow this document:

- `shim/src/zrmir.rs` — the writing side (serde types);
- `src/zrmir/schema.zig` — the reading side (`std.json` types).

ZRMIR is ZRust's own format. It does not depend on the serialized shape of `rustc_public` types: the shim translates every value into the types below by hand.

## 1. Files

One file per codegen unit (CGU). The shim writes it where rustc would put the unit's object file, with the extension `zrmir`:

```
<out-dir>/<crate>.<cgu name>.rcgu.zrmir      e.g. target/hello.hello.7f70e975c4f329d4-cgu.0.rcgu.zrmir
```

A file is self-contained: its tables are not shared with the other units of the crate.

### 1.1 Encoding

The module has two encodings of the same data: JSON (UTF-8), which this document describes field by field, and a
binary form (§1.3) that a build hands from the shim to `zrust-codegen` over a pipe. Files are always JSON.

A file is in **canonical form**:

- no whitespace between tokens and no trailing newline;
- object fields in exactly the order this document lists them, every field present (an absent optional value is `null`);
- integers in decimal without sign, fraction or exponent.

Canonical form makes a module a pure function of its content: decoding a file and encoding the result gives the same bytes. `zrust-codegen --check` relies on this (§8).

### 1.2 Conventions

| Convention | Meaning |
| --- | --- |
| Names | Fields, tags and enum values are `snake_case`. |
| Structs | JSON objects. |
| Plain enums | JSON strings: `"little"`. Written below as `a \| b \| c`. |
| Tagged unions | An object with exactly one key, the tag, whose value is the payload: `{"return":{}}`, `{"copy":<Place>}`. A tag without data still has the payload `{}`. Written below as a table of tags. |
| Optional values | `T?` is either a `T` or `null`. |
| Lists | `[T]` is a JSON array. |
| Ids | A `u32` index into a table, written as a plain number. `TypeId` indexes `types`, `LayoutId` `layouts`, `FnAbiId` `fn_abis`, `FnAttrsId` `fn_attrs`, `AllocId` `allocs`, `SymbolId` `symbols`, `SpanId` `spans`, `FileId` `files`, `NamespaceId` `namespaces`, `SubprogramId` `subprograms`. `BlockId`, `LocalId` and `ScopeId` index `blocks`, `locals` and `scopes` of the body they appear in. |
| Sizes, offsets, alignments | Bytes. |
| Wide integers | `u64` and `u128` values are JSON numbers with all their digits. A reader must not go through floating point. |
| Bits | A value described as "bits" is the bit pattern of the value, zero-extended: the `i8` value `-128` is `128`. |

A table may refer to itself: a type can name a type with a higher id, and a struct that holds a pointer to itself names its own id.

There is no "unknown" or "other" value anywhere. What the shim cannot express stops the compilation with an error (§9) instead of being dropped, and a reader rejects every tag, field or enum value it does not know.

### 1.3 Binary form

A build does not write ZRMIR files. The shim encodes every unit in the binary form and streams it to one
`zrust-codegen --stdin` process per crate, which starts compiling a unit as soon as it has arrived, while the shim
encodes the next (§8, §9). When rustc's frontend is parallel (the pinned nightly's default), the shim encodes units on
several threads, largest first, and sends each as soon as it is ready with `--stdin-indexed`: every unit is preceded by
its 0-based position in `--in` as a little-endian `u32`, and an index out of range or repeated is refused. The binary form is the JSON tree written without names (`shim/src/binary.rs`,
`src/zrmir/binary.zig`):

- the 8 bytes `ZRMIRBIN`, then the module;
- a struct is its fields in the order of §2–§7, with no names and nothing between them;
- `bool` and `u8` are one byte (a `bool` is 0 or 1); every other unsigned integer is LEB128, every signed one zigzag
  then LEB128; a float is its IEEE bits, little-endian;
- a string or byte string is its length (LEB128) and its bytes; a sequence its length and its items; an optional value
  0 (absent) or 1 and the value;
- an enum is the number of its variant (LEB128), then the variant's payload as a struct. A module numbers the variants
  of each enum from 0 in the order it first uses them. That first use, which is the one whose number is the count of
  the enum's variants used so far, is followed by two strings: the name of the enum as §2–§7 call it (`PassMode`) and
  the name of the variant as JSON spells it (`indirect`). So a name is written once for a module and one byte stands
  for it after that, and neither side depends on the order in which the other declares its variants. Numbers start
  again with every module.

For example the sequence `big`, `big`, `little`, `big` of **Endian** is `00 06 "Endian" 03 "big"`, `00`,
`01 06 "Endian" 06 "little"`, `00`.

The `version` field is checked as in JSON. The decoder is as strict as the JSON one: a truncated module, a number that
does not fit its field, an unknown variant, a variant number the module has not given yet, a variant named under
another enum or named twice, a `bool` or an option tag that is neither 0 nor 1, and bytes after the module are errors.
`zrust-codegen --check` accepts both forms; it checks a binary module by encoding it again.

## 2. Module

The top-level object.

| Field | Type | Meaning |
| --- | --- | --- |
| `magic` | string | Always `"ZRMIR"`. |
| `version` | u32 | Always `13` for this document. |
| `crate_name` | string | The crate being compiled. |
| `cgu_name` | string | rustc's name of the codegen unit. |
| `target` | Target | What code is generated for. |
| `panic_strategy` | `unwind \| abort \| immediate_abort` | |
| `eh_personality` | string? | The symbol of the personality function: what a function with a landing pad names for the unwinder to ask what its pads do. `null` on a target that unwinds through funclets instead of landing pads (MSVC, wasm). It is the `eh_personality` lang item where a crate has one, and `rust_eh_personality` otherwise, as in rustc's own code generators. |
| `opt_level` | `none \| less \| more \| aggressive \| size \| size_min` | `-Copt-level` 0, 1, 2, 3, `s`, `z`. |
| `overflow_checks` | bool | Whether this compilation checks arithmetic for overflow (`-Coverflow-checks`, or what the profile implies). It decides the `overflow` and `overflow_neg` assertions of every body in the unit, whichever crate the body was written in (§7.6). |
| `default_visibility` | `default \| hidden \| protected` | The visibility of the symbols a code generator defines on its own: the entry point and the allocator functions (§6). `-Zdefault-visibility`, or the target's default. |
| `unwind_tables` | `none \| sync \| async` | Whether functions get unwind tables, and of which kind: none where the target and the command line need none, `sync` under `-Zuse-sync-unwind`, `async` otherwise. |
| `frame_pointer` | `may_omit \| non_leaf \| always` | Which functions keep a frame pointer: the target's default, raised by `-Cforce-frame-pointers`. |
| `stack_probes` | StackProbes | How a function that needs a large stack frame makes sure the guard page is hit: the target's choice. |
| `no_redzone` | bool | Functions must not use the red zone: `-Cno-redzone`, or the target's default. |
| `needs_plt` | bool | Calls of functions of other libraries go through the PLT; when `false` they are bound when the program is loaded. |
| `all_executable` | bool | Every crate type of the compilation is an executable, so nothing the unit defines can be replaced by another definition when the program is loaded. |
| `direct_access_external_data` | bool? | `-Zdirect-access-external-data`, or the target's default; `null` where neither says. |
| `debug` | Debug? | The debug info the compilation asks for (`-C debuginfo`); `null` without any. |
| `files` | [File] | Source files, for spans. |
| `spans` | [Span] | |
| `namespaces` | [Namespace] | What the functions debug info describes are in. Empty without `debug`. |
| `subprograms` | [Subprogram] | The functions debug info describes. Empty without `debug`. |
| `types` | [Type] | |
| `layouts` | [Layout] | |
| `fn_abis` | [FnAbi] | |
| `fn_attrs` | [FnAttrs] | What the source says of functions besides how they are called (§6). |
| `allocs` | [GlobalAlloc] | Everything a pointer in constant memory can point at. |
| `symbols` | [Symbol] | Every function and static the unit defines or refers to. |
| `functions` | [Function] | The functions the unit defines. |
| `statics` | [Static] | The statics the unit defines. |
| `entry` | Entry? | Present in the one unit that has to define the program's entry point. |
| `allocator_shim` | [AllocatorShim] | The functions the allocator is called through. Empty in every unit of the crate's own code: they are a module of their own (§9). |

`functions` and `statics` are in rustc's deterministic item order. The other tables are in the order the encoder first met each entry.

**Target**

| Field | Type | Meaning |
| --- | --- | --- |
| `triple` | string | The Rust target tuple: `aarch64-apple-darwin`. |
| `llvm_target` | string | The LLVM triple, with the deployment target where there is one: `arm64-apple-macosx11.0.0`. |
| `data_layout` | string | The LLVM data layout string of the target. |
| `cpu` | string | `-Ctarget-cpu`, or the target's default CPU. |
| `features` | string | The target's own LLVM feature string, such as `+v7,+thumb2`; empty on most targets. `-Ctarget-feature` is not in it (§9). |
| `relocation_model` | `static \| pic \| pie \| dynamic_no_pic \| ropi \| rwpi \| ropi_rwpi` | `-Crelocation-model`, or the target's default. |
| `tls_model` | `general_dynamic \| local_dynamic \| initial_exec \| local_exec \| emulated` | How the address of a thread-local static is found: `-Ztls-model`, or the target's default. |
| `pointer_width` | u32 | Bits: 16, 32 or 64. |
| `c_int_width` | u32 | The bits of the C type `int`: 16, 32 or 64. |
| `endian` | `little \| big` | |
| `is_like_darwin` | bool | The target is one of Apple's, whose linker decides by itself which symbols are reached directly. |

**StackProbes**

| Tag | Payload | Meaning |
| --- | --- | --- |
| `none` | — | No probes. |
| `inline` | — | The code generator writes the probes into the function. |
| `call` | `symbol`: string | The function calls `symbol`, mangled, which probes. |
| `inline_or_call` | `min_llvm_version`: LlvmVersion, `symbol`: string | `inline` with an LLVM of at least that version, `call` with an older one. |

**LlvmVersion** — `major`, `minor`, `patch`: u32.

**Debug** — the debug info a module is to have. It names what the compile unit says of itself; which metadata follows from the rest of the module is for the code generator to decide (§8).

| Field | Type | Meaning |
| --- | --- | --- |
| `level` | `line_directives_only \| line_tables_only \| limited \| full` | `-C debuginfo`. |
| `dwarf_version` | u32 | 2 to 5: `-Z dwarf-version`, or the target's default. |
| `producer` | string | What made the unit, in rustc's words: `clang LLVM (rustc version …)`. |
| `unit_name` | string | The name of the compile unit: the path of the crate's root source file, then `@`, then the name of the codegen unit, as three steps of one path. No such file exists; the name keeps the units of a crate apart. |
| `directory` | string | The directory the compiler ran in. |
| `split_inlining` | bool | `-Z split-dwarf-inlining`. |

Paths are the ones `--remap-path-prefix` leaves for debug info, here and in `File`.

**File** — a source file, as debug info names it.

| Field | Type | Meaning |
| --- | --- | --- |
| `name` | string | The path of the file, without `directory` in front where the file is under it. A file that is not on disk has the name rustc shows for it, and the file of a span that is nowhere is `<unknown>`. |
| `directory` | string | The directory the compiler ran in when the file is under it, empty otherwise. |
| `hash` | FileHash? | The checksum of the source text; `null` where rustc has one that DWARF has no name for (BLAKE3), and for `<unknown>`. |

**FileHash** — `kind`: `md5 | sha1 | sha256`, `value`: string. `value` is the checksum in lowercase hex digits: 32, 40 or 64 of them.

**Span** — a range of source text, counted the way rustc's debug info counts.

| Field | Type | Meaning |
| --- | --- | --- |
| `file` | FileId | The file the range starts in. |
| `start_line`, `start_col` | u32 | The line of the first character, counted from 1, and its column: the bytes in front of it in the line, plus 1. |
| `end_line`, `end_col` | u32 | The same for the position just past the last character. |

A span that is nowhere in the source has `0` in all four and the file `<unknown>`, and a position rustc finds no line for has the line and the column `0`.

**Namespace** — `name`: string, `parent`: NamespaceId?. One step of the path a function is found by: a crate, a module, a type, or a function something is written in. `parent` is `null` for a crate and a smaller id otherwise.

**Subprogram** — a function as debug info describes it: one the unit defines (`Function.subprogram`, §6), or one whose code MIR inlining put into another function (`Inlined.callee`, §7.1).

| Field | Type | Meaning |
| --- | --- | --- |
| `name` | string | The name in the source, with the generic arguments of the instance: `generic<core::option::Option<u8>>`. |
| `linkage_name` | LinkageName | The mangled symbol. A code generator leaves it out where it is `name` itself (`#[no_mangle]`). |
| `namespace` | NamespaceId | What the function is in: the type, for a method of an inherent impl of a struct, an enum or a union, and otherwise what the function is written in. |
| `span` | SpanId | The definition without its body (rustc's `def_span`). It starts on the line the function is said to be at. |
| `local_to_unit` | bool | No other crate reaches the function by its symbol: it is generic, or not exported. |
| `no_return` | bool | The return type has no values. |
| `main` | bool | The function the program starts in. |

**LinkageName** — the mangled symbol of a subprogram. The names are long (270 bytes on average in tokio's test build) and
most subprograms are of a function the module defines or calls, so the module holds such a name once, in `symbols`.

| Tag | Payload | Meaning |
| --- | --- | --- |
| `symbol` | `id`: SymbolId | The name of that symbol. The shim writes this form wherever the module has a function symbol of the subprogram's instance. |
| `text` | `name`: string | The name itself: the function was inlined, and nothing in the module calls it or takes its address. |

A reader takes either form for the same name, and nothing else follows from which one it is. `zig build test` builds
`tests/run-pass/linkage_names.rs`, which has a function of each kind, and reads back the dump and the debug info LLVM
writes: every function with code has to be at the symbol its debug info names.

## 3. Types and layouts

### 3.1 Type

Every type is monomorphic. A type says what a value *is*; how it is stored is the business of its layout.

| Field | Type | Meaning |
| --- | --- | --- |
| `name` | string? | The type as rustc prints it, with full paths: `core::option::Option<u32>`. For people, not an identity: `zrust-codegen` only puts it into its messages. `null` in a build: there a message has `<<zrust-type <id>>>` with the type's own id in place of the name, and the shim prints the names of only those types the messages mention (§9, "Type names"). |
| `layout` | LayoutId? | `null` only when rustc refuses to compute a layout (a type too large to exist). No value of such a type is ever created. |
| `kind` | TypeKind | |

**TypeKind**

| Tag | Payload | Meaning |
| --- | --- | --- |
| `bool`, `char`, `never`, `str` | — | |
| `int` | `width`: `isize \| i8 \| i16 \| i32 \| i64 \| i128` | |
| `uint` | `width`: `usize \| u8 \| u16 \| u32 \| u64 \| u128` | |
| `float` | `width`: `f16 \| f32 \| f64 \| f128` | |
| `adt` | `name`: string, `kind`: `struct \| enum \| union`, `variants`: [Variant], `pack`: u64?, `simd`: SimdLanes? | A struct or a union has exactly one variant. `pack` is the alignment `#[repr(packed(N))]` caps the fields at, null without it. `simd` is the lanes of a `#[repr(simd)]` type, null for any other. |
| `foreign` | `name`: string | An `extern type`. |
| `array` | `elem`: TypeId, `len`: u64 | |
| `pat` | `base`: TypeId | A pattern type; stored like `base`. |
| `slice` | `elem`: TypeId | |
| `raw_ptr` | `pointee`: TypeId, `mutable`: bool | |
| `ref` | `pointee`: TypeId, `mutable`: bool | |
| `fn_def` | `name`: string | The zero-sized type of a function item. |
| `fn_ptr` | — | The signature is not recorded (§10). |
| `closure`, `coroutine`, `coroutine_closure`, `coroutine_witness` | `name`: string | The captured state is described by the layout only. |
| `dynamic` | — | `dyn Trait`. |
| `tuple` | `fields`: [TypeId] | The unit type is the empty tuple. |

**Variant** — `name`: string, `discr`: u128, `fields`: [Field]. `discr` is the bits of the variant's discriminant for an enum and `0` otherwise. **Field** — `name`: string, `ty`: TypeId. Variants and fields are in source order; every variant and field index in this format counts in that order.

**SimdLanes** — `element`: TypeId, `count`: u64: the type of a lane and how many lanes there are, as rustc's own code generators find them (`simd_size_and_type`). The layout says the same where its representation is `vector`. It does not for a `#[repr(simd, packed)]` type whose lane count is no power of two, `std::simd::Simd<u8, 3>` for one: rustc lays that out without padding, as an `aggregate` of as many bytes as the lanes take, and a SIMD operation on it takes its lanes from here.

### 3.2 Layout

rustc's layout of a type, taken as is. ZRust never computes a layout of its own, which is what keeps its objects compatible with the prebuilt standard library.

| Field | Type | Meaning |
| --- | --- | --- |
| `size` | u64 | |
| `align` | u64 | The ABI alignment. |
| `uninhabited` | bool | The type has no values, so code that would make one never runs. |
| `repr` | ValueRepr | How a value travels as an SSA value. |
| `fields` | FieldsShape | Where the fields are. |
| `variants` | VariantsShape | How the variants of an enum are told apart. |

**ValueRepr**

| Tag | Payload | Meaning |
| --- | --- | --- |
| `scalar` | `scalar`: Scalar | One scalar. |
| `scalar_pair` | `a`: Scalar, `b`: Scalar, `b_offset`: u64 | Two scalars; `a` is at offset 0. |
| `vector` | `element`: Scalar, `count`: u64 | A SIMD vector. Not every SIMD type has it: see SimdLanes. |
| `aggregate` | `sized`: bool | Lives in memory. `sized` is false for unsized types. |

**Scalar** — `primitive`: Primitive, `valid_range`: WrappingRange?. `valid_range` is `null` for a scalar that may hold any bits, uninitialised ones included (a union's scalar). **WrappingRange** — `start`: u128, `end`: u128, both inclusive, as bits; when `start > end` the range wraps around: the valid values are `start..=MAX` and `0..=end`.

**Primitive**

| Tag | Payload |
| --- | --- |
| `bool` | — |
| `int` | `bits`: u32, `signed`: bool |
| `float` | `format`: `f16 \| f16b \| f32 \| f64 \| x87_f80 \| f128 \| ppc_f128` |
| `pointer` | `address_space`: u32 |

**FieldsShape**

| Tag | Payload | Meaning |
| --- | --- | --- |
| `primitive` | — | No fields. |
| `union` | `count`: u64 | `count` fields, all at offset 0. |
| `array` | `stride`: u64, `count`: u64 | Element `i` is at `i * stride`. |
| `arbitrary` | `offsets`: [u64] | `offsets[i]` is the offset of field `i` in source order. |

**VariantsShape**

| Tag | Payload | Meaning |
| --- | --- | --- |
| `empty` | — | An uninhabited type without variants. |
| `single` | `index`: u32 | One variant, or an enum of which only variant `index` can exist. |
| `multiple` | `tag`: Scalar, `tag_encoding`: TagEncoding, `tag_field`: u32, `variants`: [VariantLayout] | Several variants behind a tag. `tag_field` indexes the layout's own `fields`; `variants[i].offsets` are the field offsets of variant `i`. |

**TagEncoding**

| Tag | Payload | Meaning |
| --- | --- | --- |
| `direct` | — | The tag holds the discriminant. |
| `niche` | `untagged_variant`: u32, `first_niche_variant`: u32, `last_niche_variant`: u32, `niche_start`: u128 | Variant `v` in `first_niche_variant..=last_niche_variant` is stored as the tag value `niche_start + (v - first_niche_variant)`, wrapping in the tag's width. Any other tag value means `untagged_variant`. |

**VariantLayout** — `offsets`: [u64].

## 4. Function ABIs

rustc's `FnAbi`, taken as is: how each argument and the return value are passed. One entry may be shared by many functions and call sites.

**FnAbi**

| Field | Type | Meaning |
| --- | --- | --- |
| `conv` | CallConv | |
| `c_variadic` | bool | |
| `fixed_count` | u32 | How many of `args` are not variadic. |
| `can_unwind` | bool | Whether a call with this ABI may unwind. When it is `false` the `unwind` action of the call (§7.6) is never taken, whatever it says: under `-C panic=abort` that is every function with the Rust ABI. |
| `args` | [ArgAbi] | |
| `ret` | ArgAbi | |

`args` describes the arguments as they are passed, which is not always how the body sees them:

- a function with `track_caller` (§6) has one more argument at the end, the caller's location, which is no local of its body;
- a function called through the `rust-call` ABI receives the fields of its last tuple argument one by one (`spread_arg` in §7.1, `rust_call` in §7.7).

**CallConv** — `c | rust | cold | preserve_most | preserve_all | preserve_none | tail | custom | swift | arm_aapcs | c_cmse_non_secure_call | c_cmse_non_secure_entry | msp430_intr | ptx_kernel | gpu_kernel | x86_fastcall | x86_intr | x86_stdcall | x86_this_call | x86_vector_call | x86_64_sys_v | x86_64_win64 | avr_interrupt | avr_non_blocking_interrupt | riscv_interrupt`.

**ArgAbi** — `ty`: TypeId, `layout`: LayoutId, `mode`: PassMode.

**PassMode**

| Tag | Payload | Meaning |
| --- | --- | --- |
| `ignore` | — | Not passed at all. |
| `direct` | `attrs`: ArgAttrs | Passed as one value. |
| `pair` | `a`: ArgAttrs, `b`: ArgAttrs | A `scalar_pair` passed as two values. |
| `cast` | `pad_i32_count`: u8, `prefix`: [Reg], `rest_offset`: u64?, `rest`: Uniform, `attrs`: ArgAttrs | Passed as other types: `pad_i32_count` padding `i32`s, then each of `prefix`, then `rest` starting at `rest_offset` (right after the prefix when `null`). `attrs` are those of the value as it is passed. |
| `indirect` | `attrs`: ArgAttrs, `address_space`: u32?, `mode`: `pointer \| on_stack \| amdgpu_kernel_arg` | Passed as a pointer to the value; `on_stack` is LLVM's `byval`. |
| `indirect_unsized` | `attrs`: ArgAttrs, `meta_attrs`: ArgAttrs | An unsized value passed as a pointer and its metadata. |

**ArgAttrs**

| Field | Type | Meaning |
| --- | --- | --- |
| `flags` | [ArgFlag] | In the order of the list below. |
| `ext` | `none \| zext \| sext` | How a small integer is extended. |
| `pointee_size` | u64 | For a pointer: how many bytes behind it are dereferenceable; `0` when unknown. |
| `pointee_align` | u64? | For a pointer: the alignment of what it points at. |

**ArgFlag** — `captures_none | captures_address | captures_read_only | no_alias | non_null | read_only | in_reg | no_undef | writable | no_free`.

`ArgAttrs` are rustc's facts about a value. Which LLVM attributes follow from them, and at which optimization level, is decided by `zrust-codegen` (§8).

**Reg** — `kind`: `integer | float | vector`, `size`: u64. **Uniform** — `unit`: Reg, `total`: u64, `is_consecutive`: bool: as many `unit`s as cover `total` bytes.

## 5. Constants and global memory

### 5.1 Memory

Bytes, and the pointers among them.

| Field | Type | Meaning |
| --- | --- | --- |
| `bytes` | string | Two characters per byte, in memory order: lowercase hex digits, or `__` for a byte that is not initialised. |
| `relocs` | [Reloc] | The pointers, by ascending offset. |

**Reloc** — `offset`: u64, `alloc`: AllocId. The pointer-sized bytes at `offset` are a pointer into `allocs[alloc]`. The bytes themselves hold, in the target's byte order, the offset of the pointer inside that allocation.

### 5.2 Constants

**Const** — `ty`: TypeId, `value`: ConstValue.

| Tag | Payload | Meaning |
| --- | --- | --- |
| `zero_sized` | — | The only value of a zero-sized type; a function item, for one. |
| `memory` | Memory | The value as it would lie in memory, as long as the layout of `ty`. |

Every constant is evaluated: `42u32` is `{"memory":{"bytes":"2a000000","relocs":[]}}`, a `&str` is a pointer with a relocation followed by the length.

### 5.3 Global allocations

**GlobalAlloc** — what a relocation can point at.

| Tag | Payload | Meaning |
| --- | --- | --- |
| `memory` | Allocation | Anonymous constant memory: a string literal, a promoted constant, the contents of a vtable. An allocation of zero bytes has no address of its own: rustc turns a pointer into it into the integer `align` plus the offset. |
| `function` | `symbol`: SymbolId | The address of a function. |
| `static` | `symbol`: SymbolId | The address of a static. |
| `vtable` | `ty`: TypeId, `alloc`: AllocId | The vtable of the concrete type `ty` for some trait; `alloc` is a `memory` entry with its contents. Every vtable starts with three pointer-sized entries: the drop glue of the type (null when dropping it does nothing), its size and its alignment. |
| `type_id` | `ty`: TypeId, `hash`: u128 | A piece of a `TypeId`. Nothing is addressed: the bytes at the relocation already hold that piece of `hash`, and the pointer is those bytes. |

**Allocation** — `align`: u64, `mutable`: bool, `memory`: Memory.

## 6. Symbols and items

**Symbol** — `name`: string, `kind`: SymbolKind. `name` is the mangled linker name. The table holds every function and static the unit mentions: the ones it defines, and the ones it only calls or takes the address of, which the code generator declares.

| Tag | Payload |
| --- | --- |
| `fn` | `abi`: FnAbiId, `attrs`: FnAttrsId |
| `static` | `thread_local`: bool |

**FnAttrs** — what the attributes of an item say about the code of a function, for a function the unit defines and for one it only calls alike. One entry may be shared by many symbols.

| Field | Type | Meaning |
| --- | --- | --- |
| `inline` | `none \| hint \| always \| force \| never` | `#[inline]`, `#[inline(always)]`, `#[rustc_force_inline]`, `#[inline(never)]`; `none` without any. |
| `requires_inline` | bool | rustc treats the instance as `#[inline]` whatever is written on it: a closure, a shim, a constructor. |
| `optimize` | `default \| none \| size \| speed` | `#[optimize(...)]`; `default` leaves it to the module's `opt_level`. |
| `flags` | [FnFlag] | In the order of the list below. |
| `alloc_zeroed_variant` | string? | For an allocating function: the mangled symbol of the function that does the same and zeroes the memory. |
| `target_features` | [string] | The target features the function turns on for itself (`#[target_feature]`), under rustc's names, with the features each one implies. |
| `alignment` | u64? | The alignment of the function's code in bytes (`#[rustc_align]`, `-Zmin-function-alignment`). |
| `link_section` | string? | `#[link_section]`. |

**FnFlag** — `cold | ffi_pure | ffi_const | allocator | allocator_zeroed | reallocator | deallocator | no_builtins`: `#[cold]`; `#[ffi_pure]` and `#[ffi_const]`; the part a function plays for the global allocator (`__rust_alloc`, `__rust_alloc_zeroed`, `__rust_realloc`, `__rust_dealloc`); `#![no_builtins]`.

**Function** — a function the unit defines.

| Field | Type | Meaning |
| --- | --- | --- |
| `symbol` | SymbolId | A `fn` symbol. |
| `linkage` | Linkage | |
| `visibility` | `default \| hidden \| protected` | |
| `track_caller` | bool | The function receives its caller's location as a hidden last argument (`#[track_caller]`). |
| `subprogram` | SubprogramId? | What debug info says of the function. Set exactly when the module has `debug`. |
| `body` | Body | |

**Linkage** — `external | available_externally | link_once_any | link_once_odr | weak_any | weak_odr | internal | external_weak`, with LLVM's meaning.

**Static** — a static the unit defines.

| Field | Type | Meaning |
| --- | --- | --- |
| `symbol` | SymbolId | A `static` symbol. |
| `linkage` | Linkage | |
| `visibility` | `default \| hidden \| protected` | |
| `link_section` | string? | `#[link_section]`. |
| `used` | `none \| compiler \| linker` | `#[used]`: the static stays in the object file although nothing refers to it (`compiler`), and in the linked artifact too (`linker`). |
| `init` | Allocation | The evaluated initializer. |

**Entry** — the function the system starts the program with, which no MIR describes. The unit that holds a local `main` gets the entry; when `main` comes from another crate, the primary unit does.

| Field | Type | Meaning |
| --- | --- | --- |
| `name` | string | The symbol to define: `main` on most targets. |
| `main` | SymbolId | The Rust `main` function. |
| `start` | SymbolId | The `start` lang item (`std::rt::lang_start`) for what `main` returns. |
| `sigpipe` | u8 | What the runtime is told to do about `SIGPIPE`. |

The function to define is `int name(int argc, char **argv)` in the C ABI, with external linkage and the module's `default_visibility`. It calls `start` with a pointer to `main`, `argc` sign-extended to `isize`, `argv` and `sigpipe`, and returns the `isize` it gets back, truncated to `int`. `int` has `target.c_int_width` bits.

**AllocatorShim** — one function the allocator is called through: `alloc` calls `__rust_alloc`, and this function passes the call on to the allocator that is linked in.

| Field | Type | Meaning |
| --- | --- | --- |
| `name` | string | The symbol to define, mangled. |
| `forwards_to` | string? | The symbol to call with the same arguments, mangled; it is defined elsewhere in the program and is declared `hidden`. `null`: the function does nothing and returns. `alloc` refers to such a symbol so that a program only links where a compiler made this module. |
| `params` | [`usize \| ptr`] | The parameters: a pointer-sized integer or a pointer. |
| `ret` | `ptr \| unit \| never` | A pointer; nothing; or nothing, from a function that does not return. |
| `special` | FnFlag? | The part the function plays for the allocator: `allocator`, `allocator_zeroed`, `reallocator` or `deallocator`. `null` for the others. |

Every such function has the C calling convention, external linkage and the module's `default_visibility`.

## 7. Bodies

A body is rustc's optimized, monomorphic MIR: a control-flow graph of basic blocks over numbered locals.

### 7.1 Body

| Field | Type | Meaning |
| --- | --- | --- |
| `span` | SpanId | The whole function. |
| `arg_count` | u32 | |
| `spread_arg` | LocalId? | The argument local, a tuple, that the caller passes field by field (`rust-call`). |
| `locals` | [Local] | Local `0` is the return place, locals `1..=arg_count` are the arguments, the rest are variables and temporaries. |
| `scopes` | [Scope] | rustc's source scopes: which part of the source the code of a statement belongs to. Scope `0` is the function itself. Empty without `debug`. |
| `blocks` | [Block] | Block `0` is the entry. |

**Local** — `ty`: TypeId. **Block** — `cleanup`: bool, `statements`: [Statement], `terminator`: Terminator. `cleanup` marks a block that only runs while the function is unwound.

**Scope** — `span`: SpanId, `parent`: ScopeId?, `inlined`: Inlined?. `span` is the source the scope covers. `parent` is the scope it is in: `null` for scope `0` alone, and a smaller id otherwise. `inlined` is set on the outermost scope of a function that MIR inlining put into this body; the scopes inside it are those of that function.

**Inlined** — `callee`: SubprogramId, `call_site`: SpanId. The function whose code the scope holds, and where the call stood that the code replaced: a place in the parent scope, written as the span of a statement is (§7.2).

### 7.2 Statements

**Statement** — `span`: SpanId, `scope`: ScopeId?, `kind`: StatementKind.

`span` is where the statement is written, as debug info says it: a span out of a macro expansion is replaced by the call of the macro, as far out as rustc collapses expansions for debug info (`#[collapse_debuginfo]`, `-Z collapse-macro-debuginfo`). `scope` is the scope of the body the statement is in, set exactly when the module has `debug`.

| Tag | Payload | Meaning |
| --- | --- | --- |
| `assign` | `place`: Place, `rvalue`: Rvalue | |
| `set_discriminant` | `place`: Place, `variant`: u32 | Make `place` the variant with this index. |
| `storage_live`, `storage_dead` | LocalId | The local's stack slot starts or stops being in use. |
| `assume` | Operand | The operand is true; behaviour is undefined otherwise. |
| `copy_nonoverlapping` | `src`: Operand, `dst`: Operand, `count`: Operand | Copy `count` values (not bytes) of the pointee type. |

MIR statements that generate no code (`FakeRead`, `PlaceMention`, `AscribeUserType`, `Coverage`, `ConstEvalCounter`, `Nop`) are not written.

### 7.3 Places

**Place** — `local`: LocalId, `projection`: [ProjectionElem]: start at the local and apply the projections left to right.

| Tag | Payload | Meaning |
| --- | --- | --- |
| `deref` | — | The place a pointer points at. |
| `field` | `index`: u32, `ty`: TypeId | Field `index`, of type `ty`. |
| `index` | `local`: LocalId | The element whose index is in a `usize` local. |
| `constant_index` | `offset`: u64, `min_length`: u64, `from_end`: bool | Element `offset`, counted from the end when `from_end`. |
| `subslice` | `from`: u64, `to`: u64, `from_end`: bool | Elements `from..to`, or `from..len-to` when `from_end`. |
| `downcast` | `variant`: u32 | The place seen as this variant. |
| `opaque_cast` | `ty`: TypeId | The place seen as type `ty`. |

### 7.4 Operands

| Tag | Payload | Meaning |
| --- | --- | --- |
| `copy` | Place | Read the place. |
| `move` | Place | Read the place; it is not used again. |
| `constant` | Const | |
| `runtime_checks` | `kind`: `ub_checks \| contract_checks \| overflow_checks`, `value`: bool | Whether the checks of that kind are compiled in. The shim has already looked the answer up: use `value`. |

### 7.5 Rvalues

| Tag | Payload | Meaning |
| --- | --- | --- |
| `use` | Operand | |
| `repeat` | `operand`: Operand, `count`: u64 | `[operand; count]`. |
| `ref` | `kind`: `shared \| fake \| mut`, `place`: Place | `&place`. |
| `reborrow` | `ty`: TypeId, `mutable`: bool, `place`: Place | A reborrow of a user type that imitates the reborrowing of references; the result has type `ty`. |
| `address_of` | `kind`: `const \| mut \| fake_for_ptr_metadata`, `place`: Place | `&raw const place`. |
| `thread_local_ref` | `symbol`: SymbolId | The address of a thread-local static in the current thread. This is the only way such a static is reached: no constant points at one. |
| `len` | Place | The length of an array or slice. |
| `cast` | `kind`: CastKind, `operand`: Operand, `ty`: TypeId | `operand as ty`. |
| `binary_op` | `op`: BinOp, `left`: Operand, `right`: Operand | |
| `checked_binary_op` | `op`: BinOp, `left`: Operand, `right`: Operand | The pair of the wrapped result and a `bool` that is true on overflow. |
| `unary_op` | `op`: `not \| neg \| ptr_metadata`, `operand`: Operand | |
| `discriminant` | Place | The discriminant of an enum value. |
| `aggregate` | `kind`: AggregateKind, `ty`: TypeId, `operands`: [Operand] | Build a value of type `ty` from its fields. |
| `copy_for_deref` | Place | Like `use` of a copy. |

**CastKind** — tags without payload: `pointer_expose_address`, `pointer_with_exposed_provenance`, `unsafe_fn_pointer`, `mut_to_const_pointer`, `array_to_pointer`, `int_to_int`, `float_to_int`, `float_to_float`, `int_to_float`, `ptr_to_ptr`, `fn_ptr_to_ptr`, `transmute`, `box_deref_transmute`, `subtype`. Tags with the payload `symbol`: SymbolId, the function whose address the cast produces: `reify_fn_pointer` (a function item becomes a function pointer) and `closure_fn_pointer` (a closure without captures does). `unsize` has the payload `metadata`: UnsizeMetadata.

**UnsizeMetadata** — what an `unsize` cast adds to the pointer it is given. The pointer may be a reference, a raw pointer, or one of those inside structs whose other fields take no space (`NonNull<T>`, `Box<T>`); the shim has looked through them, and through a struct that ends with the unsized value.

| Tag | Payload | Meaning |
| --- | --- | --- |
| `length` | `count`: u64 | An array becomes a slice: the new pointer carries the number of elements. |
| `vtable` | `alloc`: AllocId | A value becomes a trait object: the new pointer carries the address of this `memory` allocation, the vtable of the value's type for the trait. |
| `upcast` | `slot`: u64? | A trait object becomes one of a supertrait. With `null` the pointer keeps its vtable: the new trait's vtable is the beginning of the old one, or only marker traits were given up. Otherwise the new vtable pointer is read from entry `slot` of the old vtable, counting pointer-sized entries from its start. |

**BinOp** — `add | add_unchecked | sub | sub_unchecked | mul | mul_unchecked | div | rem | bit_xor | bit_and | bit_or | shl | shl_unchecked | shr | shr_unchecked | eq | lt | le | ne | ge | gt | cmp | offset`. The `_unchecked` forms have undefined behaviour on overflow, the plain forms wrap; `cmp` gives a `core::cmp::Ordering`; `offset` is pointer arithmetic in units of the pointee.

**AggregateKind** — tags without payload: `array`, `tuple`, `closure`, `coroutine`, `coroutine_closure`, `raw_ptr` (a pointer from a data pointer and its metadata). `adt` has the payload `variant`: u32, `active_field`: u32?; `active_field` is set for a union and names the one field the single operand initialises.

### 7.6 Terminators

**Terminator** — `span`: SpanId, `scope`: ScopeId?, `kind`: TerminatorKind. `span` and `scope` are those of a statement (§7.2).

| Tag | Payload | Meaning |
| --- | --- | --- |
| `goto` | `target`: BlockId | |
| `switch_int` | `discr`: Operand, `branches`: [SwitchBranch], `otherwise`: BlockId | Go to the branch whose `value` equals `discr`, else to `otherwise`. |
| `resume` | — | Continue unwinding: what the cleanup path the block is on was entered with goes on to the caller. |
| `abort` | `panic`: SymbolId | Unwinding may not go on: call `panic`, which takes nothing and does not return. It is the lang item rustc has for the reason (`panic_cannot_unwind` at the edge of a function that cannot unwind, `panic_in_cleanup` in a destructor that runs because of a panic). |
| `return` | — | Return local `0`. |
| `unreachable` | — | Never executed. |
| `drop` | `place`: Place, `glue`: DropGlue, `target`: BlockId, `unwind`: UnwindAction | Drop the value in `place`. |
| `call` | see §7.7 | |
| `assert` | `cond`: Operand, `expected`: bool, `msg`: AssertMessage, `panic`: SymbolId, `caller_location`: CallerLocation, `target`: BlockId, `unwind`: UnwindAction | Go to `target` when `cond == expected`, panic with `msg` otherwise: call `panic`, which does not return. |
| `inline_asm` | `template`: string, `instruction_free`: bool, `can_elide`: bool, `operands`: [InlineAsmOperand], `options`: string, `line_spans`: string, `destination`: BlockId?, `unwind`: UnwindAction | See §10. |

**SwitchBranch** — `value`: u128 (bits), `target`: BlockId.

**UnwindAction** — what happens when the operation unwinds: `continue` (keep unwinding out of this function), `unreachable` (it cannot unwind), `terminate` with the payload `panic`: SymbolId (call that function, as the terminator `abort` does), `cleanup` with the payload `target`: BlockId (run that block, which ends in `resume` or `abort`, or never ends). The action is taken only when the ABI of the callee says that it can unwind (`can_unwind`, §4).

**DropGlue**

| Tag | Payload | Meaning |
| --- | --- | --- |
| `none` | — | Dropping this type does nothing: go to `target`. |
| `direct` | `symbol`: SymbolId | Call this drop glue with a pointer to the place, a wide one when the place has no size of its own. |
| `virtual` | `abi`: FnAbiId | The place is a `dyn Trait`: call the drop glue in entry `0` of its vtable with the data pointer alone, unless that entry is null, which it is for a type with nothing to drop. `abi` is how the glue is called. |

**AssertMessage** — what failed: `bounds_check` (`len`, `index`), `overflow` (`op`: BinOp, `left`, `right`), `overflow_neg` (`operand`), `division_by_zero` (`operand`), `remainder_by_zero` (`operand`), `resumed_after_return`, `resumed_after_panic`, `resumed_after_drop` (each with `coroutine`: `coroutine | async | gen | async_gen`), `misaligned_pointer_dereference` (`required`, `found`), `null_pointer_dereference`, `null_reference_constructed`, `invalid_enum_construction` (`operand`). The named payload fields other than `op` and `coroutine` are Operands.

The panic function of an assertion is the lang item rustc calls for its message. It takes the caller location last, and before it the `index` and the `len` of a `bounds_check`, the `required` and the `found` of a `misaligned_pointer_dereference`, or the `operand` of an `invalid_enum_construction`; for every other message the location is all it takes. An `overflow_neg` assertion, and an `overflow` one whose `op` is `add`, `sub`, `mul`, `shl` or `shr`, is not checked at all when the module's `overflow_checks` is `false`: control goes to `target`.

**InlineAsmOperand** — `in_value`: Operand?, `out_place`: Place?, `raw`: string.

`instruction_free` is true when the template is block comments (`/* ... */`) and whitespace only, and every operand is a register (`in`, `out` or `inout`). A tied output receives its input's unchanged value. The shim decides this using rustc's template pieces, not the diagnostic string. A `//` comment counts as an instruction since not every assembler recognizes it. `can_elide` is true only for `pure, nomem`: plain copies are then sufficient. LLVM conservatively keeps the optimization barrier for other supported blocks, including an opaque memory clobber and escaped operand snapshots. Strict zjit rejects such blocks, and auto mode falls back to LLVM.

### 7.7 Calls

The payload of `call`:

| Field | Type | Meaning |
| --- | --- | --- |
| `func` | Operand | The callee as a value: a zero-sized constant of a `fn_def` type, or a function pointer. |
| `callee` | Callee | What the shim resolved `func` to. |
| `abi` | FnAbiId? | The ABI of this call; `null` exactly when `callee` is `llvm_intrinsic`. |
| `rust_call` | bool | The last argument is a tuple whose fields are passed one by one. |
| `fn_span` | SpanId | Where the callee and its arguments are written, without the receiver of a method call: `c(d)` of `a.b().c(d)`. This is where a debugger says the call itself is; the `span` of the terminator is the whole expression. |
| `caller_location` | CallerLocation? | Set when the callee takes a caller location (§4): what to pass as that hidden last argument. Also set for the intrinsic `caller_location`, which gives it back. |
| `args` | [Operand] | |
| `destination` | Place | Where the result goes. |
| `target` | BlockId? | Where to continue; `null` when the call does not return. |
| `unwind` | UnwindAction | |

**Callee**

| Tag | Payload | Meaning |
| --- | --- | --- |
| `direct` | `symbol`: SymbolId | Call this function. |
| `intrinsic` | `name`: string, `generic_args`: [GenericArg], `fallback`: SymbolId? | A compiler intrinsic. A code generator that does not implement it calls `fallback`; without one the intrinsic has to be implemented. `generic_args` is what the intrinsic is instantiated with: the operands alone do not say what `size_of_val::<T>` measures or which ordering an atomic access asks for. |
| `llvm_intrinsic` | `name`: string | An LLVM intrinsic, declared in Rust as an `extern "llvm-intrinsic"` item: `name` is what LLVM calls it, `llvm.aarch64.neon.umaxp.v16i8`. It is no symbol and has no Rust ABI: the arguments and the result are passed as LLVM values, the way LLVM declares the intrinsic. |
| `virtual` | `index`: u64 | A `dyn Trait` method: the function pointer is entry `index` of the receiver's vtable, counting pointer-sized entries from the start of the vtable. `abi` already takes the receiver as a thin data pointer. |
| `indirect` | — | Call the function pointer in `func`. |

Where there is one, `abi` equals the ABI of the callee's symbol except for a C-variadic call that passes more than the fixed arguments, where the extra arguments are classified for this call alone.

A call of drop glue that does nothing (`drop_in_place::<u8>(p)`) is no `call`: rustc does not make that function for a call by name, so the shim writes the terminator as a `goto` to the call's target.

**GenericArg** — what a generic item is instantiated with, one for each of its parameters in the order it declares them.

| Tag | Payload | Meaning |
| --- | --- | --- |
| `lifetime` | — | A lifetime, which code generation knows nothing of. |
| `type` | `ty`: TypeId | A type. |
| `const` | Const | A constant, evaluated: a `bool`, an integer, or an enum such as the ordering of an atomic access, which is its discriminant. |

**CallerLocation** — the `&'static core::panic::Location` a call or an assertion reports.

| Tag | Payload | Meaning |
| --- | --- | --- |
| `inherited` | — | The location the enclosing function itself received; only inside a function with `track_caller`. |
| `const` | Const | A constant location. |

## 8. Reading: `zrust-codegen`

```
zrust-codegen --check --in <file.zrmir>... [--threads <n>]
zrust-codegen --in <file.zrmir>... --out <file>... [--emit=obj|llvm-ir] [--threads <n>]
```

Both forms take any number of modules and deal with them in parallel, on `--threads` threads (the calling one included) or, without it, a thread for each core. Every thread takes the next module as soon as it is free, the largest files first, so that a large module does not start last and keep the others waiting. What they print is in the order the modules were given. The second form takes one `--out` file for each `--in` module, in the same order, and exits with `1` after `zrust-codegen: <path>: <message>` on stderr for each module it could not compile; the others are compiled all the same. If the code generator crashes, it names the module it was compiling before the stack trace, and no module of that run is to be trusted.

The first form ignores output options, including `--helpers` and `--helpers-from`. It reads every file and exits with `0` when all pass, printing one line per file (`ok <path>: <n> functions, <n> statics, <n> types, <n> allocs`), and with `1` after `zrust-codegen: <path>: <message>` on stderr for each file that does not. A file passes three checks:

1. **Decoding.** `magic` and `version` are checked first, so a file of another version is reported as such. A canonical file starts with them (`{"magic":"ZRMIR","version":13,`), and they are read there in place; a file that starts otherwise is scanned for them by the JSON parser. Then the file is parsed strictly: an unknown or duplicate field, a missing field, an unknown tag or enum value, a value of the wrong shape or a number that does not fit its type is an error with the line, the column, the byte offset and the text around it.
2. **Validation**, for what the shape of the data cannot express. The error names the path of the value (`functions[0].body.locals[0].ty: id 7 is out of range: ...`).
   - Every id is inside its table; block and local ids are inside their own body.
   - A symbol is of the kind its use needs: `fn` for a function, a direct callee, an intrinsic fallback, the panic function of an assertion, of an `abort` and of a `terminate` action, direct drop glue, a `function` allocation, `entry.main` and `entry.start`; `static` for a static and a `static` allocation.
   - The `alloc` of a `vtable`, as an allocation or as the metadata of an `unsize` cast, is a `memory` entry.
   - A body has at least one block and more locals than arguments.
   - `bytes` is an even number of characters, each pair hex or `__`, and every relocation leaves room for a pointer.
   - `pointer_width` is 16, 32 or 64, and so is `c_int_width`.
   - A layout's alignment is a power of two of at most 2^29 bytes, and so is the `alignment` of a function. A layout with a `scalar` representation is as large as its scalar, and an integer scalar has 8, 16, 32, 64 or 128 bits.
   - A `memory` constant has as many bytes as the layout of its type, when the type has one.
   - The lanes of a SIMD type (`simd`) are of a type whose layout is a `scalar`, there is at least one, they take no more bytes than the type has, and a layout that is a `vector` has as many.
   - A call has an `abi` exactly when its callee is not `llvm_intrinsic`, and the name of an LLVM intrinsic starts with `llvm.`.
   - The checksum of a file has the length of its kind, in lowercase hex digits. The parent of a namespace has a smaller id. Scope `0` of a body has no parent and is not inlined, and every other scope has a parent with a smaller id.
   - With `debug`: `dwarf_version` is 2 to 5, every function has a `subprogram`, every body has scopes, and every statement and terminator has a `scope`.
3. **Canonical form.** The decoded module is encoded again and compared with the file byte for byte. This also rejects what a lenient JSON parser lets through, and it proves that the Rust and the Zig declarations of the format describe the same thing for every value that occurs in the file.

The second form compiles one module: after decoding and validation (but not the check of canonical form, which re-encodes the whole module and proves nothing new about a file the shim has just written; every test dumps its modules through the first form, so the tests keep checking it) it lowers the module to LLVM IR, has LLVM verify the result when `ZRUST_VERIFY_IR=1` is set (the tests set it; a build leaves it off, see below), runs the pass pipeline of the module's `opt_level` and writes an object file, or the textual IR with `--emit=llvm-ir`. The target, the CPU, the features, the relocation model and the optimization level all come from the module; the command line names only files. A construct the code generator does not implement yet is an error that names the function, the block and the statement (`` `main`, bb0[3]: the rvalue `aggregate` is not supported yet ``) and no output is written; nothing is ever approximated.

`ZRUST_VERIFY_IR` turns on `LLVMVerifyModule` for every module: unset or empty is off, `1` is on, `each` also has the pass pipeline verify the module after every pass (`LLVMPassBuilderOptionsSetVerifyEach`, which names the pass that broke it; [`DIFFTEST.md`](DIFFTEST.md) builds with it), and any other value is refused with exit code `2`, so that a misspelled value does not leave the check off unnoticed. Invalid IR is a bug in the lowering, which LLVM's later stages crash on or miscompile; every program `zig build test` compiles is verified, and a build that fails in LLVM is worth rerunning with the variable set to get LLVM's own message.

What LLVM is told besides types is decided here from the facts in the module, the way rustc's own LLVM backend decides it, so that both compile a function under the same assumptions:

- Every function is `unnamed_addr` and has `"target-cpu"`, and `uwtable`, `"frame-pointer"`, `"probe-stack"`, `noredzone` and `nonlazybind` as the module says. Its `FnAttrs` add `inlinehint`, `alwaysinline` or `noinline`; `cold`; `optsize`, `minsize` or `optnone`; `memory(read)` or `memory(none)`; the allocator attributes (`allockind`, `allocsize`, `allocalign`, `allocptr`, `"alloc-family"`); `"target-features"`, each feature under LLVM's name for it (`sse4.2` is `+sse4.2,+crc32`); the alignment and the section.
- `noreturn` follows from a result type without values and `nounwind` from `can_unwind`, on a function and on every call of it.
- Of `ArgAttrs`, the extension, `inreg` and `align` are always written, and so are `sret` and `byval`. What only licenses optimizations (`noalias`, `noundef`, `nonnull`, `readonly`, `writable`, `nofree`, `dereferenceable`, `captures`, and on a function `range` from the valid range of an integer, `dead_on_unwind` and `dead_on_return`) is written when `opt_level` is not `none`. An LLVM before 23 reads `dereferenceable` as a promise that the memory is not freed either, so with one it is only written for a pointer with `no_free`.
- A call in a `cleanup` block is `cold`.
- A symbol is `dso_local` where rustc would make it so, which `all_executable`, `direct_access_external_data`, `target.relocation_model` and `target.is_like_darwin` decide together with its linkage and visibility.
- A static with `used` is listed in `llvm.compiler.used` or `llvm.used`.
- The module flags `PIC Level`, `PIE Level`, `RtLibUseGOT`, `uwtable` and `frame-pointer` say the same as the attributes for the code LLVM makes up itself.

A module with `debug` gets the debug info LLVM writes DWARF line tables from, again as rustc's LLVM backend builds it:

- A compile unit of the language `DW_LANG_Rust` with the producer, the name and the directory of `debug`, marked optimized when `opt_level` is not `none`. It asks for line tables alone at the level `line_tables_only` and for full debug info at `limited` and `full`; `line_directives_only` is refused, because LLVM's C API cannot ask for it. The module flags `Dwarf Version` and `Debug Info Version` go with it.
- A subprogram for every function the module defines, and for every function inlined into one: its name, its linkage name where that differs, its namespaces, the file and the line its `span` starts at, and whether it is local to the unit and whether it returns. Every subprogram has the type of a function that takes and returns nothing.
- A location on every instruction built for a statement or a terminator: the line and the column its `span` starts at, in the subprogram its `scope` belongs to. That is the function itself, or the function an `inlined` scope around it names, and then the location says where the call stood (`call_site`), through every level of inlining. The call instruction of a `call` is at its `fn_span`. A span in another file than its subprogram says which file; a span that is nowhere is line `0`.
- No location on what belongs to no statement: the arguments and the stack memory a function takes on entry, the landing pad in front of a cleanup block, a block that cannot be reached. The pad that ends the program is at the `span` of the body, in scope `0`: one pad serves every call of the function that must not unwind.

### 8.1 The object cache

`ZRUST_OBJECT_CACHE=<dir>` keeps the object files `zrust-codegen` writes in `<dir>`, and a cache hit skips object generation. Auto fallback probes the LLVM cache after native lowering declines a unit. The cache is off when the variable is unset or empty, and it is never used with `--check`.

- **Key.** BLAKE3 of the module's bytes, salted with what else decides the object: the bytes of the running `zrust-codegen` executable and of the library with its LLVM half (§8.2; so any rebuild of ZRust starts a new set of keys), the version of the LLVM library that half loaded, `ZRUST_BACKEND` and `--emit`. For objects that may use zjit, the key also includes whether `--helpers` was supplied, since a standalone object cannot depend on the crate’s atomic helpers. Explicit `ZRUST_BACKEND=zjit` uses a separate versioned native-only key domain covering the executable bytes, output kind and helper capability, but neither the LLVM library bytes nor its version: no LLVM provider ever writes a strict CGU, and helper objects are regenerated separately. Auto uses a distinct native key covering the executable and output capability. Only LLVM outputs use a second key derived from this digest, the loaded library bytes and the LLVM version. A native miss followed by a fallback lookup counts once. A unit zjit refused or left leaves a small mark under a third key derived from the auto native digest, and a warm build that finds the mark goes straight to the LLVM entry without decoding or lowering the module again; a mark without its object is a miss that LLVM compiles. Marks are never read as objects and are trimmed like entries. Old auto keys are missed. Explicit LLVM still loads the provider at cache startup, unless its salt is remembered.
- **Remembered salts.** Computing a salt reads the executable (about 3 MB) and, for an LLVM salt, loads the LLVM half to ask its version (about 17 ms on an M3 Max, more than a warm hit itself). The digest is therefore also kept as a small cache entry, a memo, named by a question: the kind of salt, the paths of the files it was computed from and each one's `stat` stamp (inode, size, mtime and ctime in nanoseconds). A process whose files have the same stamps reads the memo instead and gets the same digest, so keys do not change. For an LLVM salt the files are the LLVM half and, on macOS only, every file dyld would try for the libraries that half loads by `@rpath`, in dyld's order, absent ones included (`llvm_library.foresee` reads them from the load commands); a memo is never used while any `DYLD_` variable is set, and is written only after loading LLVM confirms that dyld mapped exactly the predicted files. A memo is written only if no stamp changed while the salt was computed and none is younger than two seconds, so a change a coarse clock cannot show is never hidden; it carries a check over the question and answer, so a torn write is no answer. Rewriting a file changes its ctime, and replacing it changes its inode, so a memo cannot outlive the bytes it describes short of forging the kernel's ctime. Elsewhere than macOS the LLVM salt is computed by loading, as before; the executable's memo works everywhere. `tests/support/salt-memo.sh` covers replacement, a `DYLD_` variable, fresh files and a re-signed executable. The target, the CPU, the optimization level and the rest of what the module says are in its bytes. Two compilations of the same unchanged code therefore share an entry only if the shim writes byte-identical ZRMIR for it, which it does for an unchanged crate (it holds no addresses, timestamps or counters that vary between runs); the source paths in the module mean that another checkout of the same code makes other keys, as its debug info names other files.
- **What is cached.** Every object, whichever code generator wrote it: what zjit compiles is as much a function of the module and of this `zrust-codegen` as what LLVM does. The atomic helpers an object from the cache calls (`docs/ZJIT.md`, "Atomics") are read from its symbol table and written with the crate's helpers as if the module had been compiled. ARM64 Mach-O inspection can recover that set natively; other formats may still need LLVM. If recovery fails on a native object, the cache hit becomes a miss and the unit is compiled afresh, preserving cold-build behavior without LLVM. Under `ZRUST_ZJIT_VERBOSE` only the modules `codegen.compile` gives straight to LLVM are cached (every module under `ZRUST_BACKEND=llvm`; under `auto` a module whose `opt_level` is not `none`, read from the start of the module in either form, or one written as LLVM IR), since what zjit would report of the others is not in their objects.
- **Layout.** `<dir>/<first two hex digits>/<64 hex digits>.o`. An entry is a copy-on-write clone of the object where the file system makes those (macOS on APFS, with the cache on the volume of the target directory), and elsewhere a copy written under a temporary name and renamed into place. Either way any number of `zrust-codegen` processes may share the directory, and a reader sees a whole object file or none. An object taken from the cache is a clone or a copy in the same way and never a hard link: writing to it leaves the entry as it was, and it is dated when it was taken, not when the entry was stored. An entry that cannot be read is a miss, and one that cannot be written is skipped: the cache never fails a build.
- **Size.** `ZRUST_OBJECT_CACHE_MAX_MB=<n>` (default 10240, so 10 GiB) bounds it. A process that stored anything walks the directory afterwards, unless one did within the last minute (the time of the file `last-trim` in the cache says when), and, when it holds more than the limit, removes the least recently used entries (by modification time, which a hit refreshes) until 80% of the limit is left. The cache may therefore pass its limit by what a minute of building stores; the walk is a `stat` for each entry, which every process of a build used to pay. A value that is not a positive number of MiB is refused with exit code `2`. Removing the directory at any time is safe.
- **`ZRUST_CACHE_VERBOSE`** set and not empty prints `zrust-codegen: object cache: <h> hits, <m> misses` once per process; the shim passes the line on to stderr or to a file (§9).

`--helpers <file>` names where to write the atomic helpers of the crate, `--helpers-from <file>` an earlier helpers object whose helpers the new one keeps: the shim passes the previous incremental session's when it reuses units, whose objects may call helpers that no unit compiled now needs.

Before writing any object file, `zrust-codegen` removes the file at the output path. rustc hard-links the objects of an incremental compilation into its incremental directory and back (§9), and writing into such a file in place would also change the copy rustc keeps.

### 8.2 The LLVM half

Everything of `zrust-codegen` that calls LLVM is a dynamic library of its own, `libzrust_codegen_llvm.{dylib,so}` (`src/codegen_llvm.zig`); the program is not linked to libLLVM. Loading libLLVM is most of what a launch costs, and a launch that compiles everything with zjit has no use for it (`docs/BENCH_TOKIO.md`, "LLVM on demand", has the numbers).

- **Where it is.** In `../lib` from the directory of the `zrust-codegen` executable: `zig build` installs it in `zig-out/lib`, next to the shim. The two are built together and belong together; nothing else names the path.
- **When it is loaded.** The first time something needs LLVM, by the thread that needs it, while the others wait: a module that goes to LLVM (an `opt_level` other than `none`, `--emit=llvm-ir`, `ZRUST_BACKEND=llvm`, or a module zjit refuses), the object of the atomic helpers (`--helpers`, once a module has called one), the helpers of an earlier object (`--helpers-from`), `--version`, which prints the version of the LLVM that is loaded, and `ZRUST_OBJECT_CACHE` in mixed/LLVM mode (§8.1). Supported native ARM64 Mach-O helpers and their symbol inspection do not load LLVM. A process that meets none of these conditions requiring LLVM never loads it.
- **What crosses.** C types only (`src/codegen/llvm_abi.zig`). A module goes over as the bytes it came in and the library decodes it for itself, so a module that is LLVM's from the start is not decoded by the program at all: its `opt_level` is read from its first fields, in either form. A module zjit gets a turn at is decoded by the program, and freed with everything zjit built before LLVM starts on it.
- **Guards.** The first thing the program asks the library is what it is: the versions of their interface, of ZRust and of ZRMIR, and how many atomic helpers there are. A library that is missing, answers anything else or lacks a function is an error that names the file and the reason, reported for whatever needed LLVM (`zrust-codegen: <module>: cannot load <path>, the LLVM half of zrust-codegen: <what the loader said>`); the object cache alone goes on without it. LLVM's backends are registered as part of loading, before any module is compiled. With an LLVM built without threads one thread at a time is let into the library, and zjit still compiles on all of them. The keys of the object cache and the identity the shim records for incremental compilation (§9) cover the bytes of the library.
- **Limits.** The explicit LLVM cache loads LLVM when the process starts, unless its salt is remembered. Auto defers the lookup until a module needs LLVM. Unsupported atomic helper objects still load LLVM after the last module. Windows has no `zrust-codegen` at all yet (`toolchain.md`), and the loader is the C library's `dlopen`.
- **To see it.** `zig build test` runs a copy of `zrust-codegen` that has no `lib` beside it: it compiles the modules of an unoptimized program, names the missing file for `ZRUST_BACKEND=llvm` and for `--version`, and uses the native auto cache. Both strict and auto tests compile and fetch native objects without any LLVM library. Two stand-in libraries (`tests/support/other_codegen_llvm.zig`) are refused, one for its identity and one for having none. On a build of your own, `DYLD_PRINT_LIBRARIES=1 zig-out/bin/zrust-codegen --in <unoptimized.zrmir> --out <file>` on macOS (`LD_DEBUG=libs` on Linux) lists what a launch loads.

## 9. Writing: the shim

For every compilation the shim encodes every codegen unit and streams the modules to `zrust-codegen` over a pipe (§1.3). It writes files of them only for `ZRUST_KEEP_ZRMIR` and `ZRUST_ZRMIR_ONLY`. Where rustc says that this crate has to bring the functions the allocator is called through (a program, as a rule), one more module holds them: its `allocator_shim` is filled, its other tables are empty, and its name is the one rustc's own code generators give their allocator module. What follows depends on the environment:

| Variable | Meaning |
| --- | --- |
| `ZRUST_CODEGEN` | The path of `zrust-codegen`. Required; the `zrust` driver sets it. |
| `ZRUST_ZRMIR_ONLY` | Set and not empty: stop after the ZRMIR. |
| `ZRUST_KEEP_ZRMIR` | Set and not empty: do not delete the files afterwards. |
| `ZRUST_VERIFY_IR` | `1`: `zrust-codegen` has LLVM verify every module (§8); `each`: after every pass of the pipeline too. Read by `zrust-codegen` itself, which inherits it through rustc. |
| `ZRUST_CODEGEN_THREADS` | A count of at least 1: the `--threads` the shim passes, instead of what the jobserver allows (below). Any other value that is not empty is an error. |
| `ZRUST_FRONTEND_JOBS` | The `--jobs-frontend` the driver gives rustc. Unset, only `zrust cargo` native Apple Silicon units get a default (min(8, CPUs) for a crate it has not compiled before, 1 for one it has). A command line with `-Zthreads` or `--jobs-frontend` of its own keeps that. |
| `ZRUST_MIR_CHECK_AFTER_METADATA` | `0`/`off`/`false`: rustc's own order, borrow-check every body of a strict-debug rlib before its metadata. Unset: after the metadata, at `codegen_crate`, only when `ZRUST_BACKEND=zjit-debug` and `ZRUST_RUN_MIR` is unset ([`ZJIT.md`](ZJIT.md#bodies-checked-after-the-metadata)). |
| `ZRUST_BACKEND` | `auto` (the default), `llvm`, `zjit` or `zjit-debug`: which code generator `zrust-codegen` uses ([`ZJIT.md`](ZJIT.md)). Any other value is an error. Read by `zrust-codegen` itself. |
| `ZRUST_ZJIT_VERBOSE` | `1`: `zrust-codegen` prints which code generator took each unit, and the first refusal of each unit zjit refused; `2`: also every refusal of those units, with its place and ZRMIR ([`ZJIT.md`](ZJIT.md#every-refusal-of-a-unit)). Anything else is quiet. Read by `zrust-codegen` itself. |
| `ZRUST_CODEGEN_TIMES` | `1`: `zrust-codegen` prints one `zrust-codegen-times-v1:` line of decode, lower, isel, object-write and LLVM milliseconds for the process. Any other non-empty value is a file it appends that line to. Unset or empty is off. |
| `ZRUST_CACHE_VERBOSE` | `1`: every compilation prints `zrust: <crate>: reused <r> of <n> codegen units from the incremental cache`, and `zrust-codegen` its object-cache line (§8.1), on stderr. Any other value that is not empty is the path of a file the shim appends both lines to instead: Cargo replays the stderr of the crates it does not rebuild, so only a file counts each compilation once (`scripts/bench_tokio_incremental.py` uses one). A compilation that removed object files of earlier ones (below) also reports `zrust: <crate>: removed <n> object files of earlier compilations`. |
| `ZRUST_OBJECT_CACHE`, `ZRUST_OBJECT_CACHE_MAX_MB` | Read by `zrust-codegen` (§8.1). |
| `ZRUST_RELOCATE_WORKSPACE`, `ZRUST_CRATE_CACHE` | Workspace path remapping and the crate-level cache (`docs/WORKSPACE_CACHE.md`). |
| `ZRUST_CRATE_SIZE_FILE` | The path of a file the shim writes the crate's size to: the sum of rustc's size estimates of the crate's codegen units plus a fixed size for each body of the crate (`BODY_SIZE` in `shim/src/backend.rs`), in decimal, and a newline. The `zrust` driver sets it for the crates it chooses for (below) and reads the file before the crate's next compilation. With `ZRUST_CACHE_VERBOSE` the shim also reports `zrust: <crate>: size <n>, incremental compilation <on or off>`. A file that cannot be written is a warning. |

- **Threads.** The shim passes `--threads <n>`: one for the token the rustc process holds anyway, and one for each token it takes from rustc's jobserver without waiting, up to the number of units and to `-j` (all the cores by default). Under Cargo that jobserver is Cargo's, so the crates compiled at the same time share the cores instead of each starting a thread per core; a rustc run on its own owns a jobserver with a token per core. The tokens go back when `zrust-codegen` exits. A jobserver whose pipe cannot be read without blocking (Cargo's on macOS) is asked how many tokens it has free, and those are taken, which may wait for one if another process takes it first. Tokens that come free while the crate compiles are not picked up.
- **Which crates are compiled incrementally.** The `zrust` driver passes `-C incremental` on only for a crate whose recorded size is at least `min_size` (`src/incremental.zig`). A smaller crate, and one that has no recorded size yet, is compiled without it: rustc's incremental data makes the rebuild of a large crate faster and costs a small one disk space and time for nothing ([`perf/2026-12-incremental-choice.md`](perf/2026-12-incremental-choice.md)). The sizes are in `zrust-crate-sizes/<crate>-<metadata>` inside the directory `-C incremental` names. The driver chooses only where the shim will record a size and it can tell the crate: the command line has `--crate-name`, its `-C metadata` and the name are plain names, none of it is in a response file, and the compilation generates code (a `cargo check` keeps what the command line says). `ZRUST_INCREMENTAL=always` passes `-C incremental` on for every crate and has the sizes recorded as well, `never` does neither; `auto` and nothing are the choice above, and any other value is an error.
- **An executable's exported symbols.** For an Apple target the `zrust` driver has an executable linked with the linker's `-no_exported_symbols` (it adds `-C link-arg=-Wl,-no_exported_symbols`): that linker exports every global symbol of an executable unasked, a table nothing reads unless the program looks its own symbols up at run time or loads plug-ins that link back to it ([`perf/2026-12-executable-exports.md`](perf/2026-12-executable-exports.md)). The symbol table and the debug information stay, so backtraces and debuggers name functions as before. The driver adds the option only where the command line shows an executable linked the default way: `--test`, or `--crate-type bin` and no other crate type; no `-C linker` or `-C linker-flavor`; no linker argument about exports; nothing in a response file. `-Zexport-executable-symbols`, rustc's own way to ask for an executable's exports, keeps them (`src/executable_exports.zig`).
- **Incremental compilation.** Under `-C incremental` (Cargo's default for the packages of a workspace in the `dev` profile) the shim does what rustc's own code generators do. It asks rustc which codegen units nothing they are made of has changed in since the last compilation (`determine_cgu_reuse`), takes the object file of each of those from the previous session's incremental directory and neither encodes nor compiles it. Before asking, it runs the `codegen_unit` query of every unit, as rustc's backends do: a unit's task reads that query, rustc cannot run it again from a dependency node (its key is the unit's name), and left unsettled it makes every unit count as changed as soon as an edit changes the partitioning anywhere ([measurements](perf/2026-12-incremental-rebuilds.md)). Every other unit is encoded inside the unit's dependency-graph task (`CompileCodegenUnit`), so that rustc records what it was made from, and gets a cache of type names and ABIs of its own, since a cache shared between units would hide from rustc what the second unit read. After the build every regular unit's object goes into the new session's incremental directory as its work product. rustc cannot see what ZRust makes an object with, so the shim records an identity in the session directory (`zrust-backend-identity`: a hash of the shim, of `zrust-codegen`, of the library with its LLVM half and of `ZRUST_BACKEND`) and reuses objects only from a session that recorded the same one; after rebuilding ZRust or switching the code generator, the first compilation reuses nothing. The allocator module is made again every time. An unchanged unit of an optimized crate rustc offers only as it was before LTO (`CguReuse::PreLto`), since its own backend runs local ThinLTO over every such crate of more than one unit; ZRust runs no LTO, so the object of the unit is taken like any other. `ZRUST_ZRMIR_ONLY` writes every unit.
- **A build.** The shim runs `zrust-codegen --in <units>.zrmir --out <units>.o` once, for all units of the crate that were not reused (not at all when every unit was), and hands the objects to rustc, which links them like those of its own backend. When a unit is refused the compilation fails with that program's output, which names every unit it refused. A build has no ZRMIR files unless `ZRUST_KEEP_ZRMIR` is set, which writes them and keeps them. Where the stream ends early, `zrust-codegen` fails and still reports the modules that arrived whole.
- **Object files of earlier compilations.** Under `-C incremental` rustc gives the objects of a compilation a suffix of that compilation, and where the objects of a linked crate stay beside it for their debug information (`-C split-debuginfo=unpacked`, which Cargo's `dev` profile asks for on macOS) nobody removes those of the compilation before: every rebuild leaves one more set of names, and so does the first compilation of a large crate, which is made without incremental data and names its objects differently. After the crate is linked without an error the shim removes them (`shim/src/stale_objects.rs`): from the directory of the crate's objects, every regular file that is named as an object of this crate under this output's stem and is not one of the objects just linked. A name counts only in a form rustc makes: `<stem>.<crate>.<8 to 16 hex digits>-cgu.<digits>.rcgu.o`, `<stem>.<25 base-36 digits>.<7 base-36 digits>.rcgu.o`, or the helpers unit in either form; any other file is left alone. The shim does this only where Cargo runs the compilation (`CARGO_CRATE_NAME` is set): Cargo gives every unit file names of its own and compiles a unit once at a time, and outside of it two compilations may share a stem. It does not under `-C save-temps`, nor where rustc removed this compilation's objects itself. A file that cannot be removed is a warning ([measurements](perf/2026-12-stale-objects.md)).
- **Type names.** Printing a type's name was about a quarter of what encoding a unit cost, and `zrust-codegen` only needs names for what it says about a unit it fails on or that zjit refuses. So in a build (the binary form over a pipe) every type's `name` is `null`, and the shim keeps the type. `zrust-codegen` then writes a placeholder where a message names such a type, `<<zrust-type <id>>>` with the id of the type in its module. When `zrust-codegen` exits, the shim replaces each placeholder in its standard error with the name of that type in the unit the line is about: the unit whose `--in` follows `zrust-codegen: ` on that line, or on the closest such line before it for a message of several lines (`shim/src/deferred_names.rs`). A placeholder of no unit it knows is left as it is. The files of `ZRUST_KEEP_ZRMIR` and `ZRUST_ZRMIR_ONLY` are for people and for `zrust-codegen` run on its own, so they have the printed names. The objects are the same either way, which `zig build test` checks by building one program both ways.
- **`ZRUST_ZRMIR_ONLY`.** The shim runs `zrust-codegen --check --in <files>`, keeps the files, lists them in a warning (`zrust: only ZRMIR was asked for, nothing is compiled or linked`) and lets rustc finish successfully without object files or a linked artifact. `zrust dump-zrmir <file.rs>` is this mode: it writes into `target/zrmir/<file stem>/` and prints the paths of the files.

The shim stops with an error, prefixed `zrust:`, for what version 13 cannot express: the entry point of a target whose programs do not start in a C `main(argc, argv)`, `global_asm!`, scalable vector types, a constant or a type that reached code generation unevaluated, an LLVM intrinsic without a link name, an `unsize` cast of something other than a pointer or a pointer in a wrapper, a thread-local static of another crate on a target that reaches one through a function instead of its symbol (Windows with the GNU toolchain). It also refuses `-C target-feature`, which would have to change both `target.features` and the features of single functions, and with debug info a target that takes it as CodeView, split DWARF, `-Z embed-source`, `-Z debuginfo-for-profiling` and `-Z debuginfo-compression`.

## 10. Versioning and known gaps

`version` grows by one with every change of the format, however small: a reader accepts exactly the version it was built for and nothing else. The shim and `zrust-codegen` are built and installed together, so no compatibility between versions is kept.

Versions so far:

- **1** (phase A2): the first one.
- **2** (phase A3): `target.features` and `target.relocation_model`, which LLVM's target machine needs; the callee `llvm_intrinsic`, with a call's `abi` becoming optional for it. Version 1 wrote such a call as a `direct` one, which made rustc compute an ABI it does not define.
- **3** (phase A5): what a trait object and a panic need. `unsize` says what the pointer gains (`UnsizeMetadata`); an `assert` names its panic function; the `virtual` drop glue has an ABI; a `FnAbi` says whether a call may unwind (`can_unwind`); the module says whether arithmetic is checked (`overflow_checks`).
- **4** (phase A6): what a program that links `std` needs and no MIR describes. The entry names its own symbol and the `start` lang item (`name`, `start`), the target says how wide a C `int` is (`c_int_width`), the module lists the functions the allocator is called through (`allocator_shim`) and says how visible such symbols are (`default_visibility`).
- **5** (phase A7): what the intrinsics without a body and thread-local statics need. An `intrinsic` callee says what it is instantiated with (`generic_args`), a layout says whether its type has values (`uninhabited`), the target says how a thread-local static is addressed (`tls_model`). A call of drop glue that does nothing is written as a `goto`.
- **6** (phase A7): what unwinding needs and `rustc_public` drops. The module names the personality function (`eh_personality`); the terminator `abort` and the unwind action `terminate` name the panic function they call, which rustc picks by a reason only its own MIR carries. A call of the intrinsic `caller_location` carries the location.

- **7** (phase A7): what LLVM is told besides types. A function symbol names what its item's attributes say (`fn_attrs`: inlining, `cold`, `optimize`, target features, alignment, link section, the allocator's functions), a static its link section and `used`, an allocator function its part (`special`), a `cast` pass mode its attributes, a block whether it is cleanup. The module says what the compilation asks of every function (`unwind_tables`, `frame_pointer`, `stack_probes`, `no_redzone`, `needs_plt`) and what decides whether a symbol is reached directly (`all_executable`, `direct_access_external_data`, `target.is_like_darwin`).

- **8** (phase A7): what line tables need. The module says which debug info is asked for (`debug`) and names the functions it describes (`subprograms`, `namespaces`); a file has a directory and a checksum; a body has rustc's source scopes, with what was inlined where, and every statement and terminator names its scope; a call says where the call itself is written (`fn_span`). Spans are the ones debug info uses: columns count bytes, a span out of a macro is the macro call, and a span that is nowhere is line `0`.

- **9** (phase A8): what the crates of tokio's test build need. An `adt` says how it is packed (`pack`), which decides where a trait object that is its last field starts. An assertion that a type may be left zeroed or uninitialised (`assert_zero_valid`, `assert_mem_uninitialized_valid`) that holds is written as a `goto`, as rustc's backends emit nothing for it.

- **10** (T22.4): the binary form (§1.3) numbers the variants of an enum where a module first uses them, in place of writing the name of the variant at every use, which was a third of the bytes a build handed over. The data model and the JSON form are those of version 9.

- **11** (T22.5): two names leave the module. A subprogram's `linkage_name` is a `LinkageName`, which refers to the symbol of the same name where the module has one: the mangled names were over a third of what a build handed over, and most were there twice. A type's `name` may be `null`, which it is in a build, where it was a placeholder of about 20 bytes for each type; `zrust-codegen` writes the placeholder itself where a message names the type.

- **12** (T34): an `adt` says what its lanes are when it is a `#[repr(simd)]` type (`simd`). The layout of `std::simd::Simd<T, N>` says so only where `N` is a power of two; for any other `N` it is that of an aggregate, and a SIMD intrinsic on such a vector had no lanes to work on.

- **13** (T40.3): `inline_asm` says whether its template assembles to nothing (`instruction_free`) and whether an optimization barrier can be removed (`can_elide`). zmij, which rust-analyzer formats floats with, hides values from the optimiser with such blocks, and the string forms of the template are not enough to tell one from real assembly.

What version 13 leaves out, and the phase (`docs/AGENT_PROMPT.md` §9) that needs it:

- **A static the unit only mentions** has no type, so its size and alignment are unknown to the code generator.
- **Unsizing casts** of a struct that holds the pointer among other fields with a size are an error in the shim.
- **Vtables** are plain `memory`: the first three entries are fixed (§5.3), but nothing marks an allocation as a vtable where it is read, so a code generator cannot tell LLVM what a load from one may give.
- **Unwinding through funclets** (MSVC, wasm): `eh_personality` is `null` there, and nothing says which funclet a block belongs to.
- **Debug info** is what line tables need and nothing else: a local has no name and no place a debugger could find it by, a type no description (fields, variants, the methods and the generic parameters of a function), a static no entry at all. Nothing says which of several calls on one line an inlined copy came from. CodeView, split DWARF, embedded sources, profiling by debug info and compressed debug sections are errors. A7.
- **Function pointer types** carry no signature; the ABI of an indirect call is at the call site.
- **Function attributes** that are not carried: `naked`, instruction sets, `#[sanitize]`, `#[patchable_function_entry]`, and what only the command line says of every function. Where that changes what the code does, the shim refuses the option: `-Ctarget-feature`, `-Ctarget-cpu=native`, `-Ccode-model`, sanitizers, profiling and coverage, branch protection, `-Zstack-protector`, `-Zfunction-return` and the rest of `dropped_option` (`shim/src/backend.rs`). Where it only changes how fast or how large the code is, it is ignored: `-Ztune-cpu`, `-Zinline-llvm`, `-Cllvm-args`, `-Cpasses`.
- **`#[linkage]` on a foreign static**, which then holds the address of the symbol instead of being at it, is an error in the shim.
- **Layouts** say whether a type has values, not which variants of an enum with several of them do, so `zrust-codegen` cannot tell such a variant that cannot exist from one that can.
- **Inline assembly** is carried only as the strings `rustc_public` renders, which is not enough to generate code from, except for a block that assembles to nothing (`instruction_free`).
- **`global_asm!`** and **scalable vectors** are errors.
- **Size.** JSON is large (49 MB for the 2000-line shim crate in a debug build); a build hands the binary form (§1.3) over a pipe instead.
