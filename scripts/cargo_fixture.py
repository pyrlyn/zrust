"""Deterministic workload generator. All edits are inside the disposable project."""

from pathlib import Path

MANIFEST = """[package]
name = "probe"
edition = "2021"
version = "0.1.0"

[features]
extra = []
"""

MAIN = """#[inline(never)]
pub fn value(x: u64) -> u64 {
    x.wrapping_add(1)
}

fn main() {
    let n: u64 = std::env::args().nth(1).unwrap().parse().unwrap();
    let mut result = n;
    for _ in 0..1000000 {
        result = value(std::hint::black_box(result));
    }
    println!("{}", result + u64::from(cfg!(feature = "extra")));
}

#[test]
fn unwind() {
    use std::cell::Cell;
    struct Guard<'a>(&'a Cell<bool>);
    impl Drop for Guard<'_> {
        fn drop(&mut self) { self.0.set(true); }
    }
    let dropped = Cell::new(false);
    assert!(std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let _g = Guard(&dropped);
        panic!("expected");
    })).is_err());
    assert!(dropped.get());
}
"""

BUILD = """fn main() {
    println!("cargo:rerun-if-changed=input");
    println!("cargo:rustc-env=OFFSET={}", std::fs::read_to_string("input").unwrap());
}
"""


def create(root: Path, case: str):
    (root / "src").mkdir(parents=True)
    src = MAIN
    manifest = MANIFEST
    if case == "workspace":
        manifest += """
[workspace]
members = ["derive"]
[dependencies]
derive = { path = "derive" }
"""
        (root / "derive/src").mkdir(parents=True)
        (root / "derive/Cargo.toml").write_text(
            '[package]\nname="derive"\nversion="0.1.0"\nedition="2021"\n[lib]\nproc-macro=true\n')
        (root / "derive/src/lib.rs").write_text(
            'use proc_macro::TokenStream;\n#[proc_macro]\npub fn number(_: TokenStream) -> TokenStream { "2u64".parse().unwrap() }\n')
        (root / "build.rs").write_text(BUILD)
        (root / "input").write_text("3")
        src = src.replace("= n;", '= n + derive::number!() + env!("OFFSET").parse::<u64>().unwrap();')
    elif case == "tokio":
        manifest += '\n[dependencies]\ntokio = { version = "=1.48.0", features = ["rt"] }\n'
        src = src.replace("= n;", """= tokio::runtime::Builder::new_current_thread().build().unwrap()
        .block_on(async { tokio::task::yield_now().await; n });""")
    elif case == "large":
        # Independent modules give incremental compilation many unchanged units.
        for i in range(128):
            name = f"part{i}"
            src = f"mod {name};\n" + src.replace("= n;", f"= n;\n    result = {name}::run(result);")
            body = "".join(f"    x = std::hint::black_box(x ^ {i * 128 + j});\n" for j in range(128))
            (root / f"src/{name}.rs").write_text("pub fn run(mut x: u64) -> u64 {\n" + body + "    x\n}\n")
    (root / "Cargo.toml").write_text(manifest)
    (root / "src/main.rs").write_text(src)
    if case == "tokio":
        (root / "Cargo.lock").write_bytes(Path(__file__).with_name("tokio.lock").read_bytes())


def breakpoint(root: Path):
    """Resolve the executable value line after the fixture has added its modules."""
    source = root / "src/main.rs"
    lines = [number for number, line in enumerate(source.read_text().splitlines(), 1)
             if line.strip().startswith("x.wrapping_add(")]
    if len(lines) != 1:
        raise ValueError(f"{source}: expected exactly one fixture value expression")
    return source.name, lines[0], None


def sequence(root, case):
    src = root / "src/main.rs"
    original = src.read_text()
    start = 7 + (5 if case == "workspace" else 0)
    yield "clean", start + 1000000, []
    yield "noop", start + 1000000, []
    src.write_text(original.replace("wrapping_add(1)", "wrapping_add(2)"))
    yield "body", start + 2000000, []
    src.write_text(original)
    yield "revert", start + 1000000, []
    if case == "workspace":
        (root / "input").write_text("4")
        start += 1
        yield "input", start + 1000000, []
    yield "feature", start + 1000001, ["--features", "extra"]
    yield "consumer", start + 1000000, []
