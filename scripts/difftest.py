#!/usr/bin/env python3
"""Differential tests of zrust's code generators on generated Rust programs.

Every program is generated from a seed and an index, so `--seed S --count N` always makes the same N programs, and
`--program S:I` makes program I of seed S alone. A program is well typed and has no undefined behaviour: integer
operations say what they do on overflow (`wrapping_*`, `checked_*`, `saturating_*`, `overflowing_*`) or panic as
Rust defines (`+` under `-C overflow-checks=on`, `/` by zero, an index out of bounds); every loop has a constant trip
count, a call only goes to a function defined before it, and the cost of the calls is bounded. What would differ by
the specification rather than by a bug is kept out: float `min`/`max` of zeros, `copysign` and the bits of a NaN
(results are printed with NaN canonicalized).

Each function sits in a module of its own, so that an unoptimized build gives it a codegen unit of its own, and is
called from `main` under `catch_unwind`; `main` prints each result, or the panic with its line and column, on a
line of its own. The program is compiled in several configurations and run, and what each prints is compared with
stock rustc's unoptimized build (`stock-O0`):

    stock-O2     stock rustc -O: a program on which the two stock builds disagree is not a valid test and is
                 counted as `invalid` (the generator produced something unspecified), not as a bug
    zjit-O0      zrust, ZRUST_BACKEND=zjit: zjit alone, no LLVM; a refusal is reported with its reason
    zjit-O0-g    the same with -g (line tables)
    zjit-O0-mir2 the same with -Zmir-opt-level=2: zjit on MIR that rustc's MIR passes of -O have rewritten
    auto-O0      zrust's default: zjit per codegen unit, LLVM for the units zjit refuses (both counted)
    llvm-O0      zrust, ZRUST_BACKEND=llvm, default<O0>
    llvm-O2      zrust -O (LLVM's default<O2>)

zrust compiles with ZRUST_VERIFY_IR=each: LLVM verifies the module before the pipeline and after every pass, and
zjit verifies and type-checks every function it compiles (always). A result is one of `match`, `mismatch` (it
compiled and ran and printed something else: a compiler bug), `refused` (zjit or zrust said it does not support a
construct, with the reason), `error` (the compiler failed otherwise: a bug), `timeout`. `--minimize` reduces each
mismatch to a small program and `--save-fixtures <dir>` writes it as a `tests/run-pass` program.

Usage:
    scripts/difftest.py --seed 1 --count 20 [--configs zjit-O0,llvm-O2] [--jobs 4] [--json report.json]
    scripts/difftest.py --program 1:7 --keep <dir>
    scripts/difftest.py --seed 1 --count 200 --minimize --save-fixtures tests/run-pass

Exit code 1 when any program has a mismatch or an error, or when stock rustc cannot compile a generated program
(a bug in the generator).
"""

from __future__ import annotations

import argparse
import concurrent.futures
import dataclasses
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MASK = (1 << 64) - 1

# Integer types: bits and signedness.
INTS = {
    "i8": (8, True), "i16": (16, True), "i32": (32, True), "i64": (64, True), "i128": (128, True), "isize": (64, True),
    "u8": (8, False), "u16": (16, False), "u32": (32, False), "u64": (64, False), "u128": (128, False),
    "usize": (64, False),
}
FLOATS = ("f32", "f64")
SCALARS = tuple(INTS) + FLOATS + ("bool",)
# Portable SIMD vectors: element type and lanes.
SIMDS = {"u32x4": ("u32", 4), "i16x8": ("i16", 8), "u8x16": ("u8", 16), "i64x2": ("i64", 2), "f32x4": ("f32", 4)}

# Flags of every compilation: the same semantics of overflow in every configuration, optimized or not.
COMMON_FLAGS = ["--edition", "2021", "-C", "overflow-checks=on", "-C", "debug-assertions=on", "--cap-lints", "allow"]


class Rng:
    """splitmix64: the same numbers for a seed on every machine and Python version."""

    def __init__(self, seed: int) -> None:
        self.state = seed & MASK

    def next(self) -> int:
        self.state = (self.state + 0x9E3779B97F4A7C15) & MASK
        z = self.state
        z = ((z ^ (z >> 30)) * 0xBF58476D1CE4E5B9) & MASK
        z = ((z ^ (z >> 27)) * 0x94D049BB133111EB) & MASK
        return z ^ (z >> 31)

    def below(self, n: int) -> int:
        if n <= 1 << 64:
            return self.next() % n
        return ((self.next() << 64) | self.next()) % n

    def range(self, lo: int, hi: int) -> int:
        return lo + self.below(hi - lo + 1)

    def pick(self, seq):
        return seq[self.below(len(seq))]

    def chance(self, num: int, den: int) -> bool:
        return self.below(den) < num


def program_seed(seed: int, index: int) -> int:
    """The seed of program `index` of a run: depends on both, and on nothing else."""
    rng = Rng((seed * 0x100000001B3) ^ (index * 0x9E3779B97F4A7C15))
    rng.next()
    return rng.next()


# Types are strings for scalars and SIMD vectors, tuples for the rest:
# ("arr", elem, n), ("tup", a, b), ("st", index), ("slice", elem).
def struct_type(index: int) -> tuple:
    return ("st", index)


def rs(ty) -> str:
    if isinstance(ty, str):
        return ty
    kind = ty[0]
    if kind == "arr":
        return f"[{rs(ty[1])}; {ty[2]}]"
    if kind == "tup":
        return f"({rs(ty[1])}, {rs(ty[2])})"
    if kind == "st":
        return f"S{ty[1]}"
    if kind == "slice":
        return f"&[{rs(ty[1])}]"
    raise ValueError(ty)


def kind_of(ty) -> str:
    if isinstance(ty, str):
        if ty in INTS:
            return "int"
        if ty in FLOATS:
            return "float"
        if ty == "bool":
            return "bool"
        if ty in SIMDS:
            return "simd"
    return ty[0]


@dataclasses.dataclass
class Var:
    name: str
    ty: object
    mutable: bool


@dataclasses.dataclass
class Func:
    index: int
    params: list
    ret: object
    abi: str
    lines: list
    cost: int
    may_panic: bool
    deps: set


@dataclasses.dataclass
class Features:
    floats: bool
    float_intrinsics: bool
    bit_intrinsics: bool
    i128: bool
    simd: bool
    c_abi: bool
    slices: bool
    panics: bool
    structs: bool
    # Tuples, arrays and structs through control-flow joins: `if` and `match` values, and loop-carried state that a
    # `for` updates under a condition or a `loop` breaks with. Drawn from a stream of its own (see `Generator`).
    aggregate_joins: bool = False

    def describe(self) -> str:
        return " ".join(name for name, on in dataclasses.asdict(self).items() if on)


class Generator:
    """A random well-typed program; see the module comment for what it may and may not contain."""

    MAX_COST = 4000
    # The stream of the aggregate joins. Kept apart from the program's, so that a program without them is the same
    # text it was before they existed, and the seeds of earlier reports still name the same programs.
    JOIN_STREAM = 0xA66E_6A7E_D701_5EED

    def __init__(self, seed: int, functions: int | None = None, aggregate_joins: bool | None = None) -> None:
        self.seed = seed
        self.rng = rng = Rng(seed)
        self.features = Features(
            floats=rng.chance(3, 4),
            float_intrinsics=rng.chance(1, 4),
            bit_intrinsics=rng.chance(1, 3),
            i128=rng.chance(1, 3),
            simd=rng.chance(1, 5),
            c_abi=rng.chance(1, 3),
            slices=rng.chance(1, 2),
            panics=rng.chance(1, 2),
            structs=rng.chance(2, 3),
        )
        self.joins = Rng(seed ^ self.JOIN_STREAM)
        drawn = self.joins.chance(1, 3)
        self.features.aggregate_joins = drawn if aggregate_joins is None else aggregate_joins
        self.aggregate_join_count = 0
        self.n_functions = functions if functions is not None else rng.range(4, 12)
        self.structs: list[list] = []
        self.funcs: list[Func] = []
        self.env: list[list[Var]] = []
        self.counter = 0
        self.no_panic = False
        self.may_panic = False
        self.cost = 0
        self.mult = 1
        self.deps: set = set()
        self.lines: list[str] = []
        self.depth = 0

    # Types -------------------------------------------------------------------------------------------------------

    def int_types(self):
        return [t for t in INTS if self.features.i128 or INTS[t][0] != 128]

    def scalar(self):
        choices = self.int_types() + ["bool"]
        if self.features.floats:
            choices += list(FLOATS) * 2
        return self.rng.pick(choices)

    def value_type(self, c_abi: bool = False):
        rng = self.rng
        k = rng.below(10)
        if k < 6 or (c_abi and not (self.features.structs and self.c_structs())):
            return self.scalar() if not c_abi else self.c_scalar()
        if c_abi:
            return struct_type(rng.pick(self.c_structs()))
        if k == 6 and self.features.structs and self.structs:
            return struct_type(rng.below(len(self.structs)))
        if k == 7:
            return ("tup", self.scalar(), self.scalar())
        if k == 8:
            return ("arr", rng.pick(self.int_types() + (["f32"] if self.features.floats else [])), rng.pick([1, 2, 3, 4, 5, 8]))
        if self.features.simd:
            return rng.pick(list(SIMDS) if self.features.floats else [s for s in SIMDS if SIMDS[s][0] != "f32"])
        return self.scalar()

    def c_scalar(self):
        return self.rng.pick([t for t in self.int_types() if t not in ("i128", "u128")] + (list(FLOATS) if self.features.floats else []) + ["bool"])

    def c_structs(self):
        return [i for i, s in enumerate(self.structs) if s[0]]

    def make_structs(self):
        if not self.features.structs:
            return
        for _ in range(self.rng.range(1, 4)):
            repr_c = self.rng.chance(1, 2)
            fields = []
            for _ in range(self.rng.range(1, 4)):
                if not repr_c and self.rng.chance(1, 5):
                    fields.append(("arr", self.rng.pick(["u8", "u16", "i32"]), self.rng.pick([2, 3])))
                else:
                    fields.append(self.c_scalar() if repr_c else self.scalar())
            self.structs.append([repr_c, fields])

    # Names and scopes --------------------------------------------------------------------------------------------

    def fresh(self, prefix: str) -> str:
        self.counter += 1
        return f"{prefix}{self.counter}"

    def visible(self):
        return [v for scope in self.env for v in scope]

    def declare(self, name: str, ty, mutable: bool) -> None:
        self.env[-1].append(Var(name, ty, mutable))

    def emit(self, line: str) -> None:
        self.lines.append("    " * (self.depth + 1) + line)

    # Literals ----------------------------------------------------------------------------------------------------

    def int_lit(self, ty: str) -> str:
        bits, signed = INTS[ty]
        lo = -(1 << (bits - 1)) if signed else 0
        hi = (1 << (bits - 1)) - 1 if signed else (1 << bits) - 1
        k = self.rng.below(7)
        if k == 0:
            v = self.rng.range(max(lo, -4), min(hi, 8))
        elif k == 1:
            return f"{ty}::{self.rng.pick(['MIN', 'MAX'])}"
        elif k == 2:
            v = lo + self.rng.below(hi - lo + 1)
        elif k == 3:
            v = 1 << self.rng.below(bits - 1 if signed else bits)
        elif k == 4:
            v = self.rng.pick([hi, hi - 1, lo + 1, -1 if signed else 1, 0])
        else:
            v = self.rng.range(max(lo, -100), min(hi, 100))
        if v == lo and signed:
            return f"{ty}::MIN"
        return f"{v}{ty}" if v >= 0 else f"({v}{ty})"

    def float_lit(self, ty: str) -> str:
        v = self.rng.pick(["0.0", "-0.0", "1.0", "-1.5", "0.1", "3.25", "1e10", "-7.0e-3", "123456.789", "2.5",
                           "MAX", "MIN_POSITIVE", "INFINITY", "NEG_INFINITY", "NAN", "EPSILON", "0.5", "-3.0"])
        if v[0].isalpha():
            return f"{ty}::{v}"
        return f"({v}{ty})" if v.startswith("-") else f"{v}{ty}"

    def lit(self, ty) -> str:
        k = kind_of(ty)
        if k == "int":
            return self.int_lit(ty)
        if k == "float":
            return self.float_lit(ty)
        if k == "bool":
            return self.rng.pick(["true", "false"])
        if k == "arr":
            return "[" + ", ".join(self.lit(ty[1]) for _ in range(ty[2])) + "]"
        if k == "tup":
            return f"({self.lit(ty[1])}, {self.lit(ty[2])})"
        if k == "st":
            fields = self.structs[ty[1]][1]
            return f"S{ty[1]} {{ " + ", ".join(f"f{i}: {self.lit(f)}" for i, f in enumerate(fields)) + " }"
        if k == "slice":
            return "&[" + ", ".join(self.lit(ty[1]) for _ in range(self.rng.below(5))) + "]"
        if k == "simd":
            elem, lanes = SIMDS[ty]
            if self.rng.chance(1, 2):
                return f"{ty}::splat({self.lit(elem)})"
            return f"{ty}::from_array([" + ", ".join(self.lit(elem) for _ in range(lanes)) + "])"
        raise ValueError(ty)

    # Expressions -------------------------------------------------------------------------------------------------

    def expr(self, ty, d: int) -> str:
        if d <= 0 or self.rng.chance(1, 4):
            return self.leaf(ty)
        k = kind_of(ty)
        if k == "int":
            return self.int_expr(ty, d)
        if k == "float":
            return self.float_expr(ty, d)
        if k == "bool":
            return self.bool_expr(d)
        if k == "simd":
            return self.simd_expr(ty, d)
        if k == "slice":
            return self.slice_expr(ty)
        return self.aggregate_expr(ty, d)

    def leaf(self, ty) -> str:
        if kind_of(ty) == "slice":
            return self.slice_expr(ty)
        vs = [v for v in self.visible() if v.ty == ty]
        if vs and self.rng.below(3):
            return self.rng.pick(vs).name
        return self.lit(ty)

    def slice_expr(self, ty) -> str:
        arrays = [v for v in self.visible() if kind_of(v.ty) == "arr" and v.ty[1] == ty[1]]
        params = [v for v in self.visible() if v.ty == ty]
        k = self.rng.below(3)
        if k == 0 and params:
            return self.rng.pick(params).name
        if k == 1 and arrays:
            a = self.rng.pick(arrays)
            lo = self.rng.range(0, a.ty[2])
            hi = self.rng.range(lo, a.ty[2])
            return f"&{a.name}[{lo}..{hi}]"
        return self.lit(ty)

    def aggregate_expr(self, ty, d: int) -> str:
        k = kind_of(ty)
        if self.features.aggregate_joins and d > 0 and self.joins.chance(1, 2):
            return self.aggregate_join(ty, d)
        call = self.call(ty, d)
        if call and self.rng.chance(1, 3):
            return call
        if k == "tup":
            return f"({self.expr(ty[1], d - 1)}, {self.expr(ty[2], d - 1)})"
        if k == "arr":
            if self.rng.chance(1, 3):
                return f"[{self.expr(ty[1], d - 1)}; {ty[2]}]"
            return "[" + ", ".join(self.expr(ty[1], d - 1) for _ in range(ty[2])) + "]"
        if k == "st":
            fields = self.structs[ty[1]][1]
            return f"S{ty[1]} {{ " + ", ".join(f"f{i}: {self.expr(f, d - 1)}" for i, f in enumerate(fields)) + " }"
        return self.leaf(ty)

    def aggregate_join(self, ty, d: int) -> str:
        """A tuple, array or struct value that comes out of a control-flow join: two arms of an `if`, the arms of a
        `match`, or state carried around a loop and changed on some iterations only. The choice of form comes from
        the stream of the joins, everything inside from the program's."""
        self.aggregate_join_count += 1
        form = self.joins.below(4)
        if form == 0:
            return f"(if {self.bool_expr(d - 1)} {{ {self.expr(ty, d - 1)} }} else {{ {self.expr(ty, d - 1)} }})"
        if form == 1:
            return self.match_expr(ty, d)
        trip = self.rng.range(1, 5)
        acc = self.fresh("j")
        start = self.expr(ty, d - 1)
        self.mult *= trip
        if form == 2:
            # The loop header joins the start and the value of the last iteration; the `if` joins a new value and
            # the old one.
            k = self.fresh("k")
            self.env.append([Var(acc, ty, False), Var(k, "u32", False)])
            update = f"if {self.bool_expr(d - 1)} {{ {self.expr(ty, d - 1)} }} else {{ {acc} }}"
            text = f"({{ let mut {acc}: {rs(ty)} = {start}; for {k} in 0u32..{trip} {{ {acc} = {update}; }} {acc} }})"
        else:
            # The value leaves the loop by a `break` on a condition or after the last trip.
            counter = self.fresh("l")
            self.env.append([Var(acc, ty, False)])
            stop = self.bool_expr(d - 1)
            text = (f"({{ let mut {acc}: {rs(ty)} = {start}; let mut {counter} = 0u8; loop {{ {counter} += 1; "
                    f"if {counter} > {trip} || {stop} {{ break {acc}; }} {acc} = {self.expr(ty, d - 1)}; }} }})")
        self.env.pop()
        self.mult //= trip
        return text

    def int_of_any(self, d: int) -> str:
        return self.expr(self.rng.pick(self.int_types()), d)

    def int_expr(self, ty: str, d: int) -> str:
        rng = self.rng
        bits, signed = INTS[ty]
        a = lambda: self.expr(ty, d - 1)  # noqa: E731
        for _ in range(8):
            c = rng.below(19)
            if c == 0:
                m = rng.pick(["wrapping_add", "wrapping_sub", "wrapping_mul", "saturating_add", "saturating_sub",
                              "saturating_mul", "min", "max"])
                return f"({a()}).{m}({a()})"
            if c == 1:
                op = rng.pick(["add", "sub", "mul", "div", "rem"])
                if rng.chance(1, 2):
                    return f"({a()}).checked_{op}({a()}).unwrap_or({self.int_lit(ty)})"
                v = self.fresh("o")
                return f"(match ({a()}).checked_{op}({a()}) {{ Some({v}) => {v}, None => {self.int_lit(ty)} }})"
            if c == 2:
                return f"(({a()}) {rng.pick(['&', '|', '^'])} ({a()}))"
            if c == 3:
                m = rng.pick(["wrapping_shl", "wrapping_shr", "rotate_left", "rotate_right"])
                return f"({a()}).{m}(({self.int_of_any(d - 1)}) as u32)"
            if c == 4:
                ops = ["!{}", "({}).wrapping_neg()", "(({}).count_ones() as {t})", "(({}).leading_zeros() as {t})",
                       "(({}).trailing_zeros() as {t})"]
                if self.features.bit_intrinsics:
                    ops += ["({}).swap_bytes()", "({}).reverse_bits()"]
                ops += ["({}).wrapping_abs()", "({}).signum()"] if signed else ["(({}).is_power_of_two() as {t})"]
                return rng.pick(ops).format(f"({a()})", t=ty)
            if c == 5:
                src = rng.pick(self.int_types() + ["bool"] + (list(FLOATS) if self.features.floats else []))
                return f"(({self.expr(src, d - 1)}) as {ty})"
            if c == 6:
                return f"(if {self.bool_expr(d - 1)} {{ {a()} }} else {{ {a()} }})"
            if c == 7:
                return self.match_expr(ty, d)
            if c == 8:
                call = self.call(ty, d)
                if call:
                    return call
            if c == 9 and self.features.panics and not self.no_panic:
                self.may_panic = True
                op = rng.pick(["+", "-", "*", "/", "%", "<<", ">>"])
                if op in ("<<", ">>"):
                    return f"(({a()}) {op} (({self.int_of_any(d - 1)}) as u32 % {bits + 2}))"
                return f"(({a()}) {op} ({a()}))"
            if c == 10:
                arrays = [v for v in self.visible() if kind_of(v.ty) == "arr" and v.ty[1] == ty]
                if arrays:
                    arr = rng.pick(arrays)
                    if self.features.panics and not self.no_panic and rng.chance(1, 4):
                        self.may_panic = True
                        return f"{arr.name}[({self.int_of_any(d - 1)}) as usize]"
                    return f"{arr.name}[(({self.int_of_any(d - 1)}) as usize) % {arr.ty[2]}]"
            if c == 11:
                field = self.field_of(ty)
                if field:
                    return field
            if c == 12:
                slices = [v for v in self.visible() if kind_of(v.ty) == "slice" and v.ty[1] == ty]
                if slices:
                    s = rng.pick(slices).name
                    k = rng.below(4)
                    if k == 0:
                        return f"({s}.len() as {ty})"
                    if k == 1:
                        return f"{s}.get(({self.int_of_any(d - 1)}) as usize).copied().unwrap_or({self.int_lit(ty)})"
                    if k == 2:
                        return f"{s}.iter().fold({self.int_lit(ty)}, |x, y| x.wrapping_add(*y))"
                    if self.features.panics and not self.no_panic:
                        self.may_panic = True
                        return f"{s}[(({self.int_of_any(d - 1)}) as usize) % {s}.len()]"
            if c == 13:
                return f"({a()}).overflowing_{rng.pick(['add', 'sub', 'mul'])}({a()}).0"
            if c == 14:
                return f"({a()}).wrapping_{rng.pick(['div', 'rem'])}(({a()}) | 1)"
            if c == 15:
                return f"({a()}).wrapping_pow({rng.range(0, 9)})"
            if c == 16 and self.features.simd:
                vecs = [v for v in self.visible() if kind_of(v.ty) == "simd" and SIMDS[v.ty][0] == ty]
                if vecs:
                    v = rng.pick(vecs)
                    m = rng.pick(["reduce_sum()", "reduce_max()", "reduce_min()", "reduce_xor()", f"to_array()[{rng.below(SIMDS[v.ty][1])}]"])
                    return f"{v.name}.{m}"
            if c == 17 and self.features.panics and signed and not self.no_panic:
                self.may_panic = True
                return f"({a()}).abs()"
            if c == 18:
                tups = [v for v in self.visible() if kind_of(v.ty) == "tup" and ty in v.ty[1:]]
                if tups:
                    t = rng.pick(tups)
                    return f"{t.name}.{1 if t.ty[1] != ty else 0}"
        return self.leaf(ty)

    def field_of(self, ty):
        options = []
        for v in self.visible():
            if kind_of(v.ty) == "st":
                for i, f in enumerate(self.structs[v.ty[1]][1]):
                    if f == ty:
                        options.append(f"{v.name}.f{i}")
        return self.rng.pick(options) if options else None

    def match_expr(self, ty, d: int) -> str:
        st = self.rng.pick(self.int_types())
        signed = INTS[st][1]
        arms = []
        lo = -3 if signed else 0
        for _ in range(self.rng.range(1, 4)):
            a = self.rng.range(lo, 6)
            if self.rng.chance(1, 2):
                arms.append(f"{a} => {self.expr(ty, d - 1)}")
            else:
                arms.append(f"{a}..={self.rng.range(a, 9)} => {self.expr(ty, d - 1)}")
        arms.append(f"_ => {self.expr(ty, d - 1)}")
        return f"(match ({self.expr(st, d - 1)}) {{ " + ", ".join(arms) + " })"

    def float_expr(self, ty: str, d: int) -> str:
        rng = self.rng
        a = lambda: self.expr(ty, d - 1)  # noqa: E731
        for _ in range(4):
            c = rng.below(9)
            if c <= 1:
                return f"(({a()}) {rng.pick(['+', '-', '*', '/', '%'])} ({a()}))"
            if c == 2:
                return f"(-({a()}))"
            if c == 3:
                return f"({a()}).abs()"
            if c == 4:
                src = rng.pick(self.int_types() + list(FLOATS))
                return f"(({self.expr(src, d - 1)}) as {ty})"
            if c == 5:
                return f"(if {self.bool_expr(d - 1)} {{ {a()} }} else {{ {a()} }})"
            if c == 6 and self.features.float_intrinsics:
                m = rng.pick(["sqrt()", "floor()", "ceil()", "trunc()", "round()"])
                if rng.chance(1, 4):
                    return f"({a()}).mul_add({a()}, {a()})"
                return f"({a()}).{m}"
            if c == 7:
                call = self.call(ty, d)
                if call:
                    return call
                field = self.field_of(ty)
                if field:
                    return field
            if c == 8:
                return self.match_expr(ty, d)
        return self.leaf(ty)

    def bool_expr(self, d: int) -> str:
        rng = self.rng
        if d <= 0:
            return self.leaf("bool")
        c = rng.below(8)
        if c <= 2:
            t = rng.pick(self.int_types() + (list(FLOATS) if self.features.floats else []))
            return f"(({self.expr(t, d - 1)}) {rng.pick(['<', '<=', '==', '!=', '>', '>='])} ({self.expr(t, d - 1)}))"
        if c == 3:
            return f"(!{self.expr('bool', d - 1)})"
        if c == 4:
            return f"({self.expr('bool', d - 1)} {rng.pick(['&&', '||'])} {self.expr('bool', d - 1)})"
        if c == 5 and self.features.floats:
            f = rng.pick(FLOATS)
            return f"({self.expr(f, d - 1)}).{rng.pick(['is_nan()', 'is_finite()', 'is_infinite()'])}"
        if c == 6:
            t = rng.pick(self.int_types())
            return f"({self.expr(t, d - 1)}).overflowing_{rng.pick(['add', 'sub', 'mul'])}({self.expr(t, d - 1)}).1"
        call = self.call("bool", d)
        return call or self.leaf("bool")

    def simd_expr(self, ty: str, d: int) -> str:
        rng = self.rng
        elem, lanes = SIMDS[ty]
        c = rng.below(5)
        a = lambda: self.expr(ty, d - 1)  # noqa: E731
        if c == 0:
            ops = ["+", "-", "*"] + (["&", "|", "^"] if elem != "f32" else ["/"])
            return f"(({a()}) {rng.pick(ops)} ({a()}))"
        if c == 1:
            return f"{ty}::splat({self.expr(elem, d - 1)})"
        if c == 2:
            return f"{ty}::from_array([" + ", ".join(self.expr(elem, d - 1) for _ in range(lanes)) + "])"
        if c == 3:
            return f"({a()}).rotate_elements_left::<{rng.below(lanes)}>()"
        call = self.call(ty, d)
        return call or self.leaf(ty)

    # Calls -------------------------------------------------------------------------------------------------------

    def call(self, ty, d: int):
        options = [f for f in self.funcs if f.ret == ty and (not self.no_panic or not f.may_panic)]
        options = [f for f in options if self.cost + self.mult * f.cost <= self.MAX_COST]
        if not options:
            return None
        f = self.rng.pick(options)
        self.cost += self.mult * f.cost
        self.deps.add(f.index)
        self.may_panic |= f.may_panic
        args = ", ".join(self.expr(p, d - 1) for p in f.params)
        return f"f{f.index}({args})"

    # Statements --------------------------------------------------------------------------------------------------

    def block(self, statements: int, d: int) -> None:
        self.env.append([])
        for _ in range(statements):
            self.statement(d)
        self.env.pop()

    def statement(self, d: int) -> None:
        rng = self.rng
        c = rng.below(12)
        mutables = [v for v in self.visible() if v.mutable]
        if c <= 2 or (c <= 4 and not mutables):
            ty = self.value_type() if rng.chance(1, 3) else self.scalar()
            name = self.fresh("v")
            self.emit(f"let mut {name}: {rs(ty)} = {self.expr(ty, 3)};")
            self.declare(name, ty, True)
        elif c <= 4:
            v = rng.pick(mutables)
            if kind_of(v.ty) == "arr":
                self.emit(f"{v.name}[(({self.int_of_any(2)}) as usize) % {v.ty[2]}] = {self.expr(v.ty[1], 3)};")
            elif kind_of(v.ty) == "st" and rng.chance(1, 2):
                fields = self.structs[v.ty[1]][1]
                i = rng.below(len(fields))
                self.emit(f"{v.name}.f{i} = {self.expr(fields[i], 3)};")
            else:
                self.emit(f"{v.name} = {self.expr(v.ty, 3)};")
        elif c == 5 and self.depth < 3:
            trip = rng.range(0, 8)
            name = self.fresh("k")
            self.emit(f"for {name} in 0u32..{trip} {{")
            self.enter(trip)
            self.env.append([Var(name, "u32", False)])
            self.block(rng.range(1, 3), d)
            self.env.pop()
            self.leave(trip)
        elif c == 6 and self.depth < 3:
            self.emit(f"if {self.bool_expr(3)} {{")
            self.depth += 1
            self.block(rng.range(1, 3), d)
            self.depth -= 1
            self.emit("} else {")
            self.depth += 1
            self.block(rng.range(0, 2), d)
            self.depth -= 1
            self.emit("}")
        elif c == 7 and self.depth < 3:
            trip = rng.range(0, 6)
            w = self.fresh("w")
            self.emit(f"let mut {w} = 0u8;")
            self.emit(f"while {w} < {trip} {{")
            self.enter(trip)
            self.block(rng.range(1, 3), d)
            self.emit(f"{w} += 1;")
            self.leave(trip)
        elif c == 8 and self.depth < 3:
            ty = self.scalar()
            trip = rng.range(1, 6)
            counter, name = self.fresh("l"), self.fresh("v")
            self.emit(f"let mut {counter} = 0u8;")
            self.emit(f"let {name}: {rs(ty)} = loop {{")
            self.enter(trip)
            self.env.append([])
            self.emit(f"{counter} += 1;")
            self.emit(f"if {counter} > {trip} || {self.bool_expr(2)} {{ break {self.expr(ty, 2)}; }}")
            for _ in range(rng.range(0, 2)):
                self.statement(d)
            self.env.pop()
            self.mult //= max(trip, 1)
            self.depth -= 1
            self.emit("};")
            self.declare(name, ty, False)
        elif c == 9 and self.depth < 3:
            st = rng.pick(self.int_types())
            self.emit(f"match {self.expr(st, 2)} {{")
            self.depth += 1
            lo = -3 if INTS[st][1] else 0
            for pattern in [str(rng.range(lo, 4)), f"{rng.range(5, 7)}..={rng.range(8, 20)}", "_"]:
                self.emit(f"{pattern} => {{")
                self.depth += 1
                self.block(rng.range(0, 2), d)
                self.depth -= 1
                self.emit("}")
            self.depth -= 1
            self.emit("}")
        elif c == 10 and self.features.structs and self.structs:
            ty = struct_type(rng.below(len(self.structs)))
            name = self.fresh("s")
            self.emit(f"let mut {name}: {rs(ty)} = {self.expr(ty, 3)};")
            self.declare(name, ty, True)
        else:
            ty = ("arr", rng.pick(self.int_types()), rng.pick([2, 3, 4, 8]))
            name = self.fresh("a")
            self.emit(f"let mut {name}: {rs(ty)} = {self.expr(ty, 2)};")
            self.declare(name, ty, True)

    def enter(self, trip: int) -> None:
        self.mult *= max(trip, 1)
        self.depth += 1

    def leave(self, trip: int) -> None:
        self.mult //= max(trip, 1)
        self.depth -= 1
        self.emit("}")

    # Functions and the program -----------------------------------------------------------------------------------

    def function(self, index: int) -> Func:
        rng = self.rng
        c_abi = self.features.c_abi and rng.chance(1, 3)
        params = []
        for _ in range(rng.range(0, 12 if rng.chance(1, 3) else 4)):
            if not c_abi and self.features.slices and rng.chance(1, 6):
                params.append(("slice", rng.pick(self.int_types())))
            else:
                params.append(self.value_type(c_abi))
        ret = self.value_type(c_abi)
        self.no_panic = c_abi
        self.may_panic = False
        self.cost = 1
        self.mult = 1
        self.deps = set()
        self.lines = []
        self.depth = 0
        # A slice parameter is never assigned: two of them have unrelated lifetimes.
        self.env = [[Var(f"p{i}", t, kind_of(t) != "slice") for i, t in enumerate(params)]]
        self.block(rng.range(2, 9), 3)
        tail = self.expr(ret, 3)
        body = self.lines + [f"        {tail}"]
        return Func(index, params, ret, "C" if c_abi else "Rust", body, self.cost, self.may_panic, self.deps)

    def generate(self) -> "Program":
        self.make_structs()
        for i in range(self.n_functions):
            self.funcs.append(self.function(i))
        return Program(self)


class Program:
    """The text of a generated program, as items that can be left out one at a time."""

    def __init__(self, gen: Generator) -> None:
        self.gen = gen
        self.features = gen.features
        self.structs = gen.structs
        self.funcs = {f.index: f for f in gen.funcs}
        self.calls = {f.index: self.main_call(f) for f in gen.funcs}

    def main_call(self, f: Func) -> str:
        saved = self.gen.env, self.gen.no_panic, self.gen.funcs
        self.gen.env, self.gen.no_panic, self.gen.funcs = [[]], False, []
        args = ", ".join(self.gen.lit(p) for p in f.params)
        self.gen.env, self.gen.no_panic, self.gen.funcs = saved
        return (f"    match std::panic::catch_unwind(|| {{ let mut o = String::new(); f{f.index}({args}).out(&mut o); o }})"
                f" {{ Ok(o) => println!(\"f{f.index} = {{}}\", o), Err(_) => println!(\"f{f.index} panicked\") }}")

    def closure(self, roots) -> set:
        """The functions `roots` need, themselves included."""
        keep, todo = set(), list(roots)
        while todo:
            i = todo.pop()
            if i in keep:
                continue
            keep.add(i)
            todo.extend(self.funcs[i].deps)
        return keep

    def text(self, keep=None, header: str = "") -> str:
        keep = set(self.funcs) if keep is None else keep
        out = [header] if header else []
        if self.features.simd:
            out += ["#![feature(portable_simd)]"]
        out += ["#![allow(warnings)]"]
        if self.features.simd:
            out += ["use std::simd::prelude::*;"]
        out += [PRELUDE]
        if self.features.simd:
            out += [SIMD_PRELUDE]
        for i, (repr_c, fields) in enumerate(self.structs):
            out.append(("#[repr(C)]\n" if repr_c else "") + "#[derive(Clone, Copy)]")
            out.append(f"pub struct S{i} {{ " + ", ".join(f"pub f{j}: {rs(t)}" for j, t in enumerate(fields)) + " }")
            out.append(f"impl Out for S{i} {{ fn out(&self, s: &mut String) {{ "
                       + " ".join(f"self.f{j}.out(s);" for j in range(len(fields))) + " } }")
        for i in sorted(keep):
            f = self.funcs[i]
            params = ", ".join(f"mut p{j}: {rs(t)}" for j, t in enumerate(f.params))
            abi = 'extern "C" ' if f.abi == "C" else ""
            attr = "#[inline(never)]" if (i % 4) != 3 else "#[inline]"
            out.append(f"pub use m{i}::f{i};")
            out.append(f"mod m{i} {{")
            out.append("    use super::*;")
            out.append(f"    {attr}")
            out.append(f"    pub {abi}fn f{i}({params}) -> {rs(f.ret)} {{")
            out += ["    " + line for line in f.lines]
            out.append("    }")
            out.append("}")
        out.append("fn main() {")
        out.append("    std::panic::set_hook(Box::new(|i| { let l = i.location().unwrap(); "
                   "println!(\"panic at {}:{}: {}\", l.line(), l.column(), i.payload_as_str().unwrap_or(\"?\")); }));")
        out += [self.calls[i] for i in sorted(keep)]
        out.append("}")
        return "\n".join(out) + "\n"


PRELUDE = """pub trait Out { fn out(&self, s: &mut String); }
macro_rules! out_int { ($($t:ty),*) => { $(impl Out for $t { fn out(&self, s: &mut String) { s.push_str(&self.to_string()); s.push(' '); } })* } }
out_int!(i8, i16, i32, i64, i128, isize, u8, u16, u32, u64, u128, usize, bool);
// NaN payloads differ between hardware and constant folding; their bits say nothing about the compiler.
impl Out for f32 { fn out(&self, s: &mut String) { let b = if self.is_nan() { 0x7fc0_0000 } else { self.to_bits() }; s.push_str(&format!("{:08x} ", b)); } }
impl Out for f64 { fn out(&self, s: &mut String) { let b = if self.is_nan() { 0x7ff8_0000_0000_0000 } else { self.to_bits() }; s.push_str(&format!("{:016x} ", b)); } }
impl<T: Out, const N: usize> Out for [T; N] { fn out(&self, s: &mut String) { for x in self { x.out(s); } } }
impl<A: Out, B: Out> Out for (A, B) { fn out(&self, s: &mut String) { self.0.out(s); self.1.out(s); } }"""

SIMD_PRELUDE = """impl<T: Out + std::simd::SimdElement, const N: usize> Out for std::simd::Simd<T, N> { fn out(&self, s: &mut String) { self.to_array().out(s); } }"""


def generate(seed: int, index: int) -> Program:
    return Generator(program_seed(seed, index)).generate()


# Running ---------------------------------------------------------------------------------------------------------


@dataclasses.dataclass
class Config:
    name: str
    zrust: bool
    flags: list
    env: dict


CONFIGS = {
    "stock-O0": Config("stock-O0", False, [], {}),
    "stock-O2": Config("stock-O2", False, ["-C", "opt-level=2"], {}),
    "zjit-O0": Config("zjit-O0", True, [], {"ZRUST_BACKEND": "zjit"}),
    "zjit-O0-g": Config("zjit-O0-g", True, ["-g"], {"ZRUST_BACKEND": "zjit"}),
    "zjit-O0-mir2": Config("zjit-O0-mir2", True, ["-Zmir-opt-level=2"], {"ZRUST_BACKEND": "zjit"}),
    "auto-O0": Config("auto-O0", True, [], {"ZRUST_BACKEND": "auto", "ZRUST_ZJIT_VERBOSE": "1"}),
    "llvm-O0": Config("llvm-O0", True, [], {"ZRUST_BACKEND": "llvm"}),
    "llvm-O2": Config("llvm-O2", True, ["-C", "opt-level=2"], {"ZRUST_BACKEND": "llvm"}),
}
DEFAULT_CONFIGS = ["zjit-O0", "zjit-O0-g", "zjit-O0-mir2", "auto-O0", "llvm-O0", "llvm-O2"]

REFUSAL = re.compile(r"is not supported (?:by zjit|yet)")
UNIT_PREFIX = "zrust-codegen: "
FALLBACK = ": LLVM, zjit refused it: "


def zjit_units(log: str) -> int:
    """How many units `ZRUST_ZJIT_VERBOSE=1` says zjit compiled."""
    return sum(1 for line in log.splitlines() if line.startswith(UNIT_PREFIX) and line.endswith(": zjit"))


def fallback_reasons(log: str) -> list:
    """The reason of every unit `ZRUST_ZJIT_VERBOSE=1` says LLVM compiled after zjit refused it."""
    return [line.partition(FALLBACK)[2] for line in log.splitlines() if line.startswith(UNIT_PREFIX) and FALLBACK in line]


@dataclasses.dataclass
class Tools:
    rustc: str
    zrust: str
    timeout: float
    verify: str = "each"


def pinned_channel() -> str:
    text = (ROOT / "rust-toolchain.toml").read_text()
    return re.search(r'channel = "([^"]+)"', text)[1]


def find_tools(timeout: float) -> Tools:
    rustc = subprocess.run(["rustup", "which", "--toolchain", pinned_channel(), "rustc"],
                           capture_output=True, text=True, check=True).stdout.strip()
    zrust = ROOT / "zig-out" / "bin" / "zrust"
    if not zrust.exists():
        sys.exit(f"difftest: {zrust} is missing; run `mise run build` first")
    return Tools(rustc, str(zrust), timeout)


def run_with_rusage(argv, cwd, env, timeout):
    """Runs a process; its exit code (None on a timeout), output, wall time, and CPU time and peak RSS from wait4."""
    start = time.perf_counter()
    with tempfile.TemporaryFile() as fo, tempfile.TemporaryFile() as fe:
        proc = subprocess.Popen(argv, cwd=cwd, env=env, stdout=fo, stderr=fe)
        deadline = start + timeout
        status = rusage = None
        while True:
            pid, st, ru = os.wait4(proc.pid, os.WNOHANG)
            if pid:
                status, rusage = st, ru
                break
            if time.perf_counter() > deadline:
                proc.kill()
                _, st, ru = os.wait4(proc.pid, 0)
                status, rusage = None, ru
                break
            time.sleep(0.002)
        proc.returncode = 0  # reaped by hand; keep Popen from waiting again
        wall = time.perf_counter() - start
        fo.seek(0)
        fe.seek(0)
        out, err = fo.read(), fe.read()
    code = None if status is None else (os.waitstatus_to_exitcode(status))
    # ru_maxrss is in bytes on macOS and in KiB on Linux.
    rss = rusage.ru_maxrss * (1 if sys.platform == "darwin" else 1024)
    cpu = rusage.ru_utime + rusage.ru_stime
    return code, out, err, wall, {"cpu_s": round(cpu, 4), "max_rss_bytes": rss}


@dataclasses.dataclass
class Outcome:
    config: str
    result: str
    detail: str = ""
    compile: dict | None = None
    run_s: float | None = None
    zjit_units: int | None = None
    llvm_units: int | None = None
    # What kept each unit of `auto-O0` on LLVM: zjit's first refusal of the unit, with the names left in.
    fallback_reasons: list = dataclasses.field(default_factory=list)
    output: str = ""


def build_and_run(tools: Tools, config: Config, source: Path, work: Path) -> Outcome:
    exe = work / config.name
    env = dict(os.environ)
    for key in [k for k in env if k.startswith("ZRUST_")]:
        del env[key]
    if config.zrust:
        argv = [tools.zrust, "rustc", source.name, *COMMON_FLAGS, *config.flags, "-o", str(exe)]
        env.update(config.env)
        env["ZRUST_VERIFY_IR"] = tools.verify
    else:
        argv = [tools.rustc, source.name, *COMMON_FLAGS, *config.flags, "-o", str(exe)]
    code, out, err, wall, usage = run_with_rusage(argv, source.parent, env, 600)
    err_text = err.decode(errors="replace")
    compile_stats = {"wall_s": round(wall, 4), **(usage or {})}
    outcome = Outcome(config.name, "", compile=compile_stats)
    if config.name == "auto-O0":
        outcome.zjit_units = zjit_units(err_text)
        outcome.fallback_reasons = fallback_reasons(err_text)
        outcome.llvm_units = len(outcome.fallback_reasons)
        outcome.detail = "; ".join(sorted(set(outcome.fallback_reasons))[:3])
    if code != 0:
        if code is None:
            outcome.result = "timeout"
        elif REFUSAL.search(err_text):
            outcome.result = "refused"
        else:
            outcome.result = "error"
        # zrust-codegen's own line names the unit, the function and the statement; rustc's says only that it failed.
        lines = [line.strip() for line in err_text.splitlines() if line.strip().startswith("zrust-codegen: ")]
        lines += [line for line in err_text.splitlines() if "error" in line]
        outcome.detail = (lines[0] if lines else err_text.strip()[-300:])[:300]
        return outcome
    code, out, err, wall, _ = run_with_rusage([str(exe)], work, env, tools.timeout)
    outcome.run_s = round(wall, 4)
    if code is None:
        outcome.result = "timeout"
        return outcome
    outcome.output = f"{out.decode(errors='replace')}exit {code}\n"
    return outcome


def check_program(tools: Tools, program_text: str, configs: list, keep: Path | None = None) -> dict:
    """Builds and runs one program in every configuration; compares each with stock-O0."""
    with tempfile.TemporaryDirectory(prefix="difftest-") as tmp:
        work = keep if keep else Path(tmp)
        work.mkdir(parents=True, exist_ok=True)
        source = work / "p.rs"
        source.write_text(program_text)
        reference = build_and_run(tools, CONFIGS["stock-O0"], source, work)
        record = {"outcomes": {"stock-O0": dataclasses.asdict(reference)}}
        if reference.result:
            record["status"] = "generator-error"
            return record
        record["status"] = "ok"
        oracle = build_and_run(tools, CONFIGS["stock-O2"], source, work)
        if oracle.result or oracle.output != reference.output:
            record["status"] = "invalid"
            record["outcomes"]["stock-O2"] = dataclasses.asdict(oracle)
            return record
        record["outcomes"]["stock-O2"] = dataclasses.asdict(oracle)
        for name in configs:
            outcome = build_and_run(tools, CONFIGS[name], source, work)
            if not outcome.result:
                outcome.result = "match" if outcome.output == reference.output else "mismatch"
                if outcome.result == "mismatch":
                    outcome.detail = first_difference(reference.output, outcome.output)
            # `auto` gives LLVM a unit whatever stopped zjit, a bug of zjit's lowering as much as a refusal: only a
            # refusal is a known gap.
            failures = [reason for reason in outcome.fallback_reasons if not REFUSAL.search(reason)]
            if failures and outcome.result == "match":
                outcome.result = "error"
                outcome.detail = f"zjit failed on a unit without refusing it, and LLVM compiled it: {failures[0][:240]}"
            record["outcomes"][name] = dataclasses.asdict(outcome)
        return record


def first_difference(want: str, got: str) -> str:
    for a, b in zip(want.splitlines(), got.splitlines()):
        if a != b:
            return f"expected `{a[:120]}`, got `{b[:120]}`"
    return f"expected {len(want.splitlines())} lines, got {len(got.splitlines())}"


# Minimizing ------------------------------------------------------------------------------------------------------


def mismatched_function(record: dict, config: str):
    detail = record["outcomes"][config]["detail"]
    m = re.search(r"expected `f(\d+) ", detail)
    return int(m[1]) if m else None


def failure_signature(record: dict, config: str):
    """What a failure of `config` is, apart from what a reduction renames or renumbers: a mismatch and the function
    its first differing line names, or an error and its message without the unit, names and numbers. None for a
    valid program that matches, is refused or times out, and for a program that is not valid: no failure to keep."""
    if record.get("status") != "ok" or config not in record["outcomes"]:
        return None
    outcome = record["outcomes"][config]
    if outcome["result"] == "mismatch":
        return "mismatch", mismatched_function(record, config)
    if outcome["result"] == "error":
        message = outcome["detail"].split(".zrmir: ", 1)[-1]
        return "error", re.sub(r"\d+", "N", re.sub(r"`[^`]*`", "`_`", message))
    return None


def minimize(tools: Tools, program: Program, config: str, record: dict, log=print) -> str:
    """Leaves out functions, then lines of bodies, as long as `config` fails the same way (`failure_signature`): a
    mismatch never becomes an error, a refusal or another function's mismatch, nor an error another error."""
    wanted = failure_signature(record, config)

    def still_fails(text: str) -> bool:
        return wanted is not None and failure_signature(check_program(tools, text, [config]), config) == wanted

    root = mismatched_function(record, config)
    keep = program.closure([root]) if root is not None else set(program.funcs)
    text = program.text(keep)
    if not still_fails(text):
        keep = set(program.funcs)
        text = program.text(keep)
    for i in sorted(keep, reverse=True):
        if i == root:
            continue
        trial = keep - {i}
        if all(d in trial for f in trial for d in program.funcs[f].deps):
            candidate = program.text(trial)
            if still_fails(candidate):
                keep, text = trial, candidate
    lines = text.splitlines()
    chunk = max(len(lines) // 4, 1)
    while chunk >= 1:
        i = 0
        while i < len(lines):
            trial = lines[:i] + lines[i + chunk:]
            if still_fails("\n".join(trial) + "\n"):
                lines = trial
                log(f"difftest: minimized to {len(lines)} lines")
            else:
                i += chunk
        chunk //= 2
    return "\n".join(lines) + "\n"


def fixture(tools: Tools, text: str, name: str, strict: bool) -> str:
    """A `tests/run-pass` program with expectations from stock rustc."""
    if Path(name).name != name or not name.endswith(".rs"):
        raise ValueError(f"not a file name of a Rust source: {name}")
    flags = " ".join(COMMON_FLAGS[:-2])
    with tempfile.TemporaryDirectory(prefix="difftest-fixture-") as tmp:
        work = Path(tmp)
        source = work / name

        def stock_output(header_lines: int) -> tuple[list[str], str]:
            source.write_text("//\n" * header_lines + text)
            outcome = build_and_run(tools, CONFIGS["stock-O0"], source, work)
            lines = outcome.output.splitlines()
            if outcome.result or not lines or not re.fullmatch(r"exit -?\d+", lines[-1]):
                raise ValueError(f"stock fixture {outcome.result or 'has no exit status'}: {outcome.detail}")
            return lines[:-1], lines[-1].split()[-1]

        stdout, exit_code = stock_output(0)
        header_lines = len(stdout) + 1 + (exit_code != "0") + strict
        # Compile with the final header's line count to preserve caller and panic locations.
        shifted, shifted_exit = stock_output(header_lines)
        if (len(shifted), shifted_exit) != (len(stdout), exit_code):
            raise ValueError("stock fixture output shape changed after adding its header")
    header = [f"// expect-stdout: {line}" for line in shifted]
    if exit_code != "0":
        header.append(f"// expect-exit: {exit_code}")
    header.append(f"// rustc-flags: {flags}")
    if strict:
        header.append("// zjit: strict")
    return "\n".join(header) + "\n" + text


# Report ----------------------------------------------------------------------------------------------------------


def environment(tools: Tools) -> dict:
    def out(argv, cwd=ROOT):
        try:
            return subprocess.run(argv, capture_output=True, text=True, cwd=cwd, check=True).stdout.strip()
        except (OSError, subprocess.CalledProcessError):
            return ""

    zon = (ROOT / "build.zig.zon").read_text()
    pin = re.search(r'\.zjit = \.\{\s*\.url = "([^"]+)"', zon)
    return {
        "zrust_commit": out(["git", "rev-parse", "HEAD"]),
        "zrust_dirty": bool(out(["git", "status", "--porcelain", "--untracked-files=no"])),
        "zjit_pin": pin[1] if pin else "",
        "rustc": out([tools.rustc, "-vV"]),
        "host": f"{platform.system()} {platform.release()} {platform.machine()}",
        "cpu": out(["sysctl", "-n", "machdep.cpu.brand_string"]) if sys.platform == "darwin" else platform.processor(),
        "python": platform.python_version(),
        "common_flags": COMMON_FLAGS,
    }


def summarize(records: list, configs: list) -> dict:
    summary: dict = {"programs": len(records), "status": {}, "configs": {}}
    for r in records:
        summary["status"][r["status"]] = summary["status"].get(r["status"], 0) + 1
    for name in configs:
        counts: dict = {}
        zjit = llvm = 0
        for r in records:
            if r["status"] != "ok":
                continue
            o = r["outcomes"][name]
            counts[o["result"]] = counts.get(o["result"], 0) + 1
            zjit += o.get("zjit_units") or 0
            llvm += o.get("llvm_units") or 0
        entry = {"results": counts}
        if name == "auto-O0":
            entry["units"] = {"zjit": zjit, "llvm": llvm}
        summary["configs"][name] = entry
    return summary


def print_summary(summary: dict, records: list) -> None:
    print(f"programs: {summary['programs']}  " + "  ".join(f"{k}: {v}" for k, v in sorted(summary["status"].items())))
    for name, entry in summary["configs"].items():
        results = "  ".join(f"{k}: {v}" for k, v in sorted(entry["results"].items()))
        units = entry.get("units")
        extra = f"  units zjit {units['zjit']} / LLVM {units['llvm']}" if units else ""
        print(f"  {name:12} {results}{extra}")
    for r in records:
        for name, o in r["outcomes"].items():
            if o["result"] in ("mismatch", "error", "timeout") or r["status"] == "generator-error":
                print(f"  {r['program']} {name}: {o['result'] or r['status']}: {o['detail']}")


def output_dir(name: str) -> Path:
    """A directory given on the command line, made if it is missing; never an existing file or symlink."""
    path = Path(name).expanduser().absolute()
    if path.is_symlink() or (path.exists() and not path.is_dir()):
        sys.exit(f"difftest: {path} is not a directory")
    path.mkdir(parents=True, exist_ok=True)
    return path.resolve()


def output_file(name: str) -> Path:
    """A report file given on the command line: in an existing directory, never a directory or a symlink."""
    path = Path(name).expanduser().absolute()
    if path.is_symlink() or path.is_dir() or not path.parent.is_dir():
        sys.exit(f"difftest: cannot write the report to {path}")
    return path.parent.resolve() / path.name


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--count", type=int, default=20)
    parser.add_argument("--start", type=int, default=0, help="index of the first program")
    parser.add_argument("--program", help="SEED:INDEX of one program")
    parser.add_argument("--configs", default=",".join(DEFAULT_CONFIGS))
    parser.add_argument("--jobs", type=int, default=max((os.cpu_count() or 2) // 2, 1))
    parser.add_argument("--timeout", type=float, default=20.0, help="seconds a program may run")
    parser.add_argument("--verify", choices=("each", "1"), default="each",
                        help="ZRUST_VERIFY_IR of zrust's builds: after every pass (the default) or before the pipeline")
    parser.add_argument("--json", help="write the full report here")
    parser.add_argument("--keep", help="build in this directory and keep it (one program only)")
    parser.add_argument("--print", action="store_true", help="print the program and stop")
    parser.add_argument("--minimize", action="store_true", help="reduce every mismatch to a small program")
    parser.add_argument("--save-fixtures", help="write each minimized mismatch here as a run-pass program")
    args = parser.parse_args(argv)

    if args.program:
        seed, index = (int(x) for x in args.program.split(":"))
        indices = [index]
    else:
        seed, indices = args.seed, list(range(args.start, args.start + args.count))
    if args.keep and len(indices) != 1:
        parser.error("--keep takes one program: --program S:I or --count 1")
    if args.print:
        for i in indices:
            sys.stdout.write(generate(seed, i).text())
        return 0
    configs = [c for c in args.configs.split(",") if c]
    unknown = [c for c in configs if c not in CONFIGS or c.startswith("stock-")]
    if unknown:
        parser.error(f"unknown configurations: {', '.join(unknown)}")
    tools = find_tools(args.timeout)
    tools.verify = args.verify
    fixtures = output_dir(args.save_fixtures) if args.save_fixtures else None
    report = output_file(args.json) if args.json else None

    def one(i: int) -> dict:
        program = generate(seed, i)
        keep = output_dir(args.keep) if args.keep else None
        start = time.perf_counter()
        record = check_program(tools, program.text(), configs, keep)
        record["program"] = f"{seed}:{i}"
        record["features"] = program.features.describe()
        record["aggregate_joins"] = program.gen.aggregate_join_count
        record["functions"] = len(program.funcs)
        record["seconds"] = round(time.perf_counter() - start, 3)
        return record

    started = time.perf_counter()
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as pool:
        records = list(pool.map(one, indices))
    summary = summarize(records, configs)
    summary["seconds"] = round(time.perf_counter() - started, 2)
    print_summary(summary, records)

    failed = False
    for r in records:
        if r["status"] == "generator-error":
            failed = True
        if r["status"] != "ok":
            continue
        for name in configs:
            if r["outcomes"][name]["result"] in ("mismatch", "error", "timeout"):
                failed = True
                if args.minimize:
                    s, i = (int(x) for x in r["program"].split(":"))
                    text = minimize(tools, generate(s, i), name, r)
                    r["outcomes"][name]["minimized"] = text
                    # Only a reduced program that still fails the same way is a regression test.
                    again = failure_signature(check_program(tools, text, [name]), name)
                    r["outcomes"][name]["minimized_reproduces"] = again is not None and again == failure_signature(r, name)
                    if fixtures and not r["outcomes"][name]["minimized_reproduces"]:
                        print(f"difftest: {r['program']} {name}: the reduced program does not fail the same way, no fixture")
                    elif fixtures:
                        strict = check_program(tools, text, ["zjit-O0"])["outcomes"].get("zjit-O0", {}).get("result") != "refused"
                        file_name = f"difftest_{s}_{i}_{CONFIGS[name].name.replace('-', '_').lower()}.rs"
                        path = fixtures / file_name
                        path.write_text(fixture(tools, text, file_name, strict))
                        print(f"difftest: wrote {path}")
    if report:
        report.write_text(json.dumps({"environment": environment(tools), "seed": seed, "configs": configs,
                                               "verify": args.verify, "jobs": args.jobs,
                                               "summary": summary, "records": records}, indent=1) + "\n")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
