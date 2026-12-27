"""Time how cold and edited debug builds grow with the number of crates, on Apple Silicon.

The workspaces are generated, and every row checks what the built program prints. See docs/perf/growth.md."""
import argparse
import json
import os
from pathlib import Path
import shutil
import statistics
import subprocess
import time

import backend_audit
import bench_cold
import bench_lsp

FUNCTIONS = 60
ARGUMENT = 5
# The set has every library, and the program's session. The program is the one package it leaves out.
SETS = {"crates": []}
# What each row edits, and whether it starts from the target the row before left or from an empty one and the set.
# The order matters in place: `noop` follows the build from sources, so that nothing is left to compile.
IN_PLACE = {"noop": None, "program": "program", "body": "body", "line": "line"}
STORED = {"stored-program": "program", "stored-body": "body", "stored-line": "line"}


def dependencies(shape, crates):
    """The libraries each library uses. `deep` is one chain. In `wide` a quarter of the libraries use none, and each
    of the others uses the first one and at most one more of that quarter."""
    if shape == "deep":
        return [[index - 1] if index else [] for index in range(crates)]
    bottom = max(1, crates // 4)
    return [sorted({0, index % bottom}) if index >= bottom else [] for index in range(crates)]


def library(index, uses, salt=1000, line=False, *, extra=""):
    """One library. Its only private function comes first, so an added line moves everything below it."""
    functions = "".join(f"""
pub fn f{f}(x: u64) -> u64 {{
    let mut m: HashMap<u64, S{index}> = HashMap::new();
    for k in 0..(x % 7 + 1) {{
        m.insert(k, S{index} {{ a: k ^ {f}, b: format!("{{}}-{f}", k), c: vec![k as u32; 3] }});
    }}
    let mut t = hidden(x);
    for (k, v) in &m {{
        t = t.wrapping_add(*k + v.a + v.b.len() as u64 + v.c.iter().map(|z| *z as u64).sum::<u64>());
        if v.clone() != *v {{
            t += 1;
        }}
    }}
    t
}}
""" for f in range(FUNCTIONS))
    calls = "".join(f".wrapping_add(c{used}::f1(x))" for used in uses)
    return f"""use std::collections::HashMap;
#[derive(Clone, Debug, PartialEq)]
pub struct S{index} {{
    pub a: u64,
    pub b: String,
    pub c: Vec<u32>,
}}
fn hidden(x: u64) -> u64 {{
{"    // One more line." + chr(10) if line else ""}    x.wrapping_mul(3) ^ {salt}
}}
{functions}
pub fn run(x: u64) -> u64 {{
    f0(x){calls}{extra}
}}
"""


def program(crates, mark):
    calls = "".join(f"    t = t.wrapping_add(c{index}::run({ARGUMENT}));\n" for index in range(crates))
    return f'const MARK: &str = "{mark}";\nfn main() {{\n    let mut t = 0u64;\n{calls}    println!("{{MARK}} {{t}}");\n}}\n'


def manifest(name, uses):
    return (f'[package]\nname = "{name}"\nversion = "0.1.0"\nedition = "2021"\n[dependencies]\n'
            + "".join(f'c{used} = {{ path = "../c{used}" }}\n' for used in uses))


def answer(uses, salt, mark, *, overrides=None):
    """What the program prints when the bottom library has `salt`. A dependent that was wrongly left alone shows."""
    salts = {0: salt, **(overrides or {})}

    def value(function, index):
        steps = range(ARGUMENT % 7 + 1)
        return (ARGUMENT * 3 ^ salts.get(index, 1000)) + sum(
            k + (k ^ function) + len(f"{k}-{function}") + 3 * k for k in steps)
    total = sum(value(0, index) + sum(value(1, below) for below in used) for index, used in enumerate(uses))
    return f"{mark} {total}\n"


def generate(root, shape, crates):
    uses = dependencies(shape, crates)
    packages = [(f"c{index}", "lib.rs", library(index, used), used) for index, used in enumerate(uses)]
    packages.append(("app", "main.rs", program(crates, "m0"), range(crates)))
    for name, file, source, used in packages:
        (root / name / "src").mkdir(parents=True)
        (root / name / "src" / file).write_text(source)
        (root / name / "Cargo.toml").write_text(manifest(name, used))
    (root / "Cargo.toml").write_text('[workspace]\nresolver = "2"\nmembers = ["app", "c*"]\n[profile.dev]\ndebug = 1\n')


def edit(root, uses, state, kind, number):
    """Makes an edit no earlier row of this target had, on top of those in `state`, and returns what the program has to
    print after it."""
    if kind == "program":
        state["mark"] = f"m{number}"
        (root / "app/src/main.rs").write_text(program(len(uses), state["mark"]))
    elif kind:
        state["salt"] = 1000 + number
        (root / "c0/src/lib.rs").write_text(library(0, uses[0], state["salt"], kind == "line"))
    return answer(uses, **state)


def build(root, config, log, expected, *, require_audit=True):
    cmd, env, pattern = config
    with log.open("wb") as stream:
        start = time.perf_counter()
        subprocess.run(cmd, cwd=root, env=env, stdout=stream, stderr=stream, check=True)
        built = time.perf_counter()
    binary, = root.glob(str(pattern.relative_to(root)))
    launches = []
    for _ in range(4):
        launched = time.perf_counter()
        printed = subprocess.run([binary], stdout=subprocess.PIPE, check=True).stdout.decode()
        launches.append(time.perf_counter() - launched)
        if printed != expected:
            raise RuntimeError(f"wrong answer {printed!r} instead of {expected!r}, see {log}")
    text = log.read_text(errors="replace")
    # Cargo repeats what a fresh unit printed, so this covers the units in place too and is no count of this build.
    audit = backend_audit.read(text.splitlines())
    if require_audit and not audit:
        raise RuntimeError(f"missing backend audit, see {log}")
    if not all(backend_audit.native_invocation(entry) for entry in audit):
        raise RuntimeError(f"work outside the native backend, see {log}")
    # The first launch after a build pays macOS a constant price, which would hide what grows.
    return dict(build=built - start, launch=launches[0], relaunch=statistics.median(launches[1:]),
                total=built - start + launches[0], rustc=text.count("   Compiling "), install=bench_cold.installed(text))


def rows(out, mode, shape, index, config):
    """Every scenario once: from sources, then edits in that target, then edits in empty targets with the set."""
    uses = dependencies(*shape)
    _, env, _ = config
    number = index * 10
    for scenario, kind in {"sources": None, **IN_PLACE, **STORED}.items():
        stored = scenario in STORED
        if stored or scenario == "sources":
            root = bench_cold.checkout(out, mode)
            state = dict(salt=1000, mark="m0")
        number += 1
        expected = edit(root, uses, state, kind, number)
        sets = {"ZRUST_CARGO_SETS": str(out / f"{mode}-sets-crates")} if stored else {}
        row = build(root, (config[0], env | sets, config[2]), out / f"{mode}-{scenario}-{index}", expected,
                    require_audit=scenario != "noop")
        if (row["install"] is not None) != stored or scenario == "noop" and row["rustc"]:
            raise RuntimeError(f"{shape} {mode} {scenario}: not the state this row is about: {row}")
        yield dict(shape=shape[0], crates=shape[1], mode=mode, scenario=scenario, round=index, **row,
                   target=target_bytes(root) if scenario == "sources" else "", load=round(os.getloadavg()[0], 1))
    shutil.rmtree(root)


def target_bytes(root):
    """Bytes of the target's files, each file once however many names it has."""
    return sum({(s.st_dev, s.st_ino): s.st_size for path in (root / "target").rglob("*")
                if path.is_file() and (s := path.stat())}.values())


def summarize(found):
    groups = {}
    for row in found:
        groups.setdefault((row["shape"], row["crates"], row["mode"], row["scenario"]), []).append(row)
    return [dict(zip(("shape", "crates", "mode", "scenario"), key), runs=len(group),
                 rustc=" ".join(map(str, sorted({row["rustc"] for row in group}))),
                 **{f"{name}_{label}": round(value, 3) for name in ("build", "relaunch", "total")
                    for label, value in (("median", statistics.median(row[name] for row in group)),
                                         ("p95", bench_cold.percentile([row[name] for row in group], 95)))})
            for key, group in groups.items()]


def shapes(text):
    found = [(name, int(crates)) for name, crates in (item.split(":") for item in text.split(","))]
    if any(name not in ("wide", "deep") or crates < 1 for name, crates in found):
        raise ValueError(text)
    return found


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--prefix", type=Path, default=Path("zig-out"), help="the ZRust installation to measure")
    parser.add_argument("--base", type=Path, help="another ZRust installation to alternate with")
    parser.add_argument("--out", type=Path, required=True, help="a directory to create")
    parser.add_argument("--rounds", type=int, default=10)
    parser.add_argument("--shapes", type=shapes, default="wide:50,wide:200,wide:800,deep:50,deep:200")
    args = parser.parse_args()
    out = args.out.resolve()
    out.mkdir()
    modes = [*(["current"] if args.base else []), "jit"]
    configs, prepared, found = {}, [], []
    for shape in args.shapes:
        place = out / "{}-{}".format(*shape)
        generate(place / "snapshot", *shape)
        bench_lsp.install(place / "native", args.prefix)
        if args.base:
            bench_lsp.install(place / "base", args.base)
        for mode in modes:
            cmd, env, binary = bench_lsp.config(place, mode, native=True, package="app", binary="app")
            # The wrapper counts compilations with a shell for each, which a long chain of crates would pay for.
            del env["RUSTC_WRAPPER"]
            configs[shape, mode] = cmd, env, binary
            if not (place / "snapshot/Cargo.lock").exists():
                subprocess.run([Path(env["ZRUST_RUSTC"]).with_name("cargo"), "generate-lockfile", "--offline"],
                               cwd=place / "snapshot", env=env, check=True)
            prepared += [dict(shape=shape[0], crates=shape[1], **row)
                         for row in bench_cold.prepare_sets(place, mode, configs[shape, mode], SETS)]
            bench_cold.write(out / "prepared.csv", prepared)
    for index in range(1, args.rounds + 1):
        for shape, mode in bench_cold.order(list(configs), index - 1):
            for row in rows(out / "{}-{}".format(*shape), mode, shape, index, configs[shape, mode]):
                found.append({name: round(value, 3) if isinstance(value, float) else value for name, value in row.items()})
                bench_cold.write(out / "growth.csv", found)
                print(*shape, mode, row["scenario"], index, round(row["total"], 3), row["rustc"], flush=True)
    bench_cold.write(out / "summary.csv", summarize(found))
    print(json.dumps(summarize(found), indent=2))


if __name__ == "__main__":
    main()
