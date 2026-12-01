#!/usr/bin/env python3
"""Generates one test crate that holds every integration test of tokio, for the opt-in single-harness benchmark.

    scripts/single_harness.py --tokio <clone> --out <dir> [--shards <n>]

tokio has one crate per file of `tokio/tests`: 144 test executables on macOS, each compiled, and linked with its own
copy of tokio and its dependencies. The package written to `<dir>` compiles all of them as modules of one test crate
(`tests/all.rs`), linked once; or as `--shards` such crates (`tests/all_<k>.rs`, the files spread by size), whose
frontends run in parallel: one crate of everything is one rustc, and its frontend alone takes longer than the whole
build of 144 crates on many cores. tokio's repository is not touched: the test files are copied, and `crate::` in them is
made `crate::<module>::`, since the root of the crate is no longer the file. The package depends on the clone's tokio
with the features a build of tokio's tests resolves (`cargo tree`), mirrors those features as its own, empty ones (the
files test `cfg(feature = ...)`), and has tokio's dev-dependencies, patches and `Cargo.lock`.

What it does not keep: a test file is no longer a process of its own, so tests that rely on that (global state, signal
handlers, `std::process::exit`, a panic hook) run next to the others when the tests are run; the build is what this
measures. See docs/BENCH_TOKIO.md, "Single harness".
"""
import argparse
import re
import shutil
import subprocess
import sys
import tomllib
from pathlib import Path

TOOLCHAIN = "1.100.0"
TEST_DIR = "tests"
HARNESS_TEST = "all"
DEFAULT_SHARDS = 8
LIB_TEST = "tokio_lib"
CRATE_PATH = re.compile(r"\bcrate::")


def toml_value(value) -> str:
    """A TOML value as text: what the tables copied from tokio's manifests hold (strings, booleans, lists, tables)."""
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, str):
        return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'
    if isinstance(value, list):
        return "[" + ", ".join(toml_value(item) for item in value) + "]"
    if isinstance(value, dict):
        return "{ " + ", ".join(f"{key} = {toml_value(item)}" for key, item in value.items()) + " }"
    return str(value)


def table(name: str, entries: dict) -> str:
    lines = [f"[{name}]"] + [f'"{key}" = {toml_value(value)}' for key, value in entries.items()]
    return "\n".join(lines) + "\n"


def resolved_features(tokio: Path) -> list[str]:
    """The features of tokio in a build of its tests (`cargo test -p tokio --features full`)."""
    output = subprocess.run(
        ["rustup", "run", TOOLCHAIN, "cargo", "tree", "-p", "tokio", "--features", "full", "-e", "features", "-i", "tokio"],
        cwd=tokio, text=True, capture_output=True, check=True,
    ).stdout
    return sorted(set(re.findall(r'tokio feature "([^"]+)"', output)))


def absolute_paths(dependencies: dict, root: Path) -> dict:
    """Path dependencies of tokio's manifests made absolute, for a package elsewhere."""
    fixed = {}
    for name, spec in dependencies.items():
        if isinstance(spec, dict) and "path" in spec:
            spec = dict(spec, path=str((root / spec["path"]).resolve()))
        fixed[name] = spec
    return fixed


def dependency_features(manifest: dict, features: list[str]) -> dict[str, list[str]]:
    """What the resolved features of tokio turn on in its dependencies (`mio/os-poll`, ...), by dependency."""
    wanted: dict[str, list[str]] = {}
    for feature in features:
        for item in manifest["features"].get(feature, []):
            if "/" in item:
                dependency, sub = item.split("/", 1)
                wanted.setdefault(dependency.rstrip("?"), []).append(sub)
    return wanted


def usable(dependencies: dict, features: list[str], crate: Path, wanted: dict[str, list[str]]) -> dict:
    """tokio's own dependencies that its integration tests may use as well: the ones that are not optional, and the
    optional ones the resolved features turn on."""
    kept = {}
    for name, spec in absolute_paths(dependencies, crate).items():
        if isinstance(spec, dict) and spec.get("optional"):
            if name not in features:
                continue
            spec = {key: value for key, value in spec.items() if key != "optional"}
        if wanted.get(name):
            spec = dict(spec) if isinstance(spec, dict) else {"version": spec}
            spec["features"] = sorted(set(spec.get("features", [])) | set(wanted[name]))
        kept[name] = spec
    return kept


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--tokio", type=Path, required=True, help="a clone of tokio")
    parser.add_argument("--out", type=Path, required=True, help="where to write the package (replaced)")
    parser.add_argument("--shards", type=int, default=DEFAULT_SHARDS, help="test crates to spread the files over")
    args = parser.parse_args()
    root = args.tokio.expanduser().resolve()
    crate = root / "tokio"
    out = args.out.expanduser().resolve()
    workspace = tomllib.loads((root / "Cargo.toml").read_text())
    manifest = tomllib.loads((crate / "Cargo.toml").read_text())

    features = resolved_features(root)
    own = set(manifest["features"])
    # A feature of tokio's table is asked for by name; one named after an optional dependency comes with those.
    asked = [name for name in features if name in own and name != "default"]
    wanted = dependency_features(manifest, features)

    shutil.rmtree(out, ignore_errors=True)
    (out / TEST_DIR).mkdir(parents=True)
    modules = []
    for source in sorted((crate / TEST_DIR).rglob("*")):
        relative = source.relative_to(crate / TEST_DIR)
        target = out / TEST_DIR / relative
        if source.is_dir():
            target.mkdir(parents=True, exist_ok=True)
            continue
        text = source.read_text()
        if source.parent == crate / TEST_DIR and source.suffix == ".rs":
            module = source.stem
            text = CRATE_PATH.sub(f"crate::{module}::", text)
            modules.append(module)
        target.write_text(text)

    # The largest file first, each to the shard with the fewest bytes so far.
    shards: list[list[str]] = [[] for _ in range(max(args.shards, 1))]
    loads = [0] * len(shards)
    for module in sorted(modules, key=lambda name: -(crate / TEST_DIR / f"{name}.rs").stat().st_size):
        least = loads.index(min(loads))
        shards[least].append(module)
        loads[least] += (crate / TEST_DIR / f"{module}.rs").stat().st_size
    names = [HARNESS_TEST] if len(shards) == 1 else [f"{HARNESS_TEST}_{index}" for index in range(len(shards))]
    for name, members in zip(names, shards):
        with (out / TEST_DIR / f"{name}.rs").open("w") as harness:
            harness.write("// Integration tests of tokio as modules of one crate (scripts/single_harness.py).\n")
            for module in sorted(members):
                # Loaded with `path`, a file is a `mod.rs` of its own directory: its inline `mod support { pub mod
                # x; }` finds `tests/support/x.rs`, as it did as a crate root.
                harness.write(f'#[path = "{module}.rs"]\nmod {module};\n')

    parts = [
        "[package]\n"
        'name = "tokio-single-harness"\n'
        'version = "0.0.0"\n'
        f'edition = "{manifest["package"]["edition"]}"\n'
        "publish = false\n"
        "autotests = false\n",
        "[workspace]\n",
        table("dependencies", {"tokio": {"path": str(crate), "features": asked}}),
        table("dev-dependencies", {**usable(manifest.get("dependencies", {}), features, crate, wanted), **manifest.get("dev-dependencies", {})}),
    ]
    for cfg, entries in manifest.get("target", {}).items():
        merged = {**usable(entries.get("dependencies", {}), features, crate, wanted), **entries.get("dev-dependencies", {})}
        if merged:
            parts.append(table(f"target.'{cfg}'.dev-dependencies", merged))
    parts.append(table("features", {"default": [name for name in features if name != "default"], **{name: [] for name in features if name != "default"}}))
    parts.extend(f'[[test]]\nname = "{name}"\npath = "{TEST_DIR}/{name}.rs"\n' for name in names)
    # tokio's unit tests (`cargo test -p tokio --lib`) as one more test crate of the package, built from tokio's own
    # `src/lib.rs` with its dependencies and features, so that one Cargo builds them alongside the others.
    parts.append(f'[[test]]\nname = "{LIB_TEST}"\npath = "{crate / "src" / "lib.rs"}"\n')
    parts.append(table("patch.crates-io", absolute_paths(workspace.get("patch", {}).get("crates-io", {}), root)))
    lints = workspace.get("workspace", {}).get("lints", {}).get("rust")
    if lints:
        parts.append(table("lints.rust", lints))
    (out / "Cargo.toml").write_text("\n".join(parts))
    shutil.copy(root / "Cargo.lock", out / "Cargo.lock")
    print(f"{out}: {len(modules)} test files in {len(names)} crates, tokio features {', '.join(asked)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
