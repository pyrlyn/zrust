#!/usr/bin/env python3
"""The stored image of a JIT program (docs/ZJIT.md, "The stored image"): after every kind of edit a start from the
image has to do what a full link of the same inputs does, down to the panic messages and backtraces.

Usage: jit-image.py <zrust> edits|random|faults|cargo [seed] [rounds]

The parts are independent, each with its own programs, so that they can run side by side."""

import os
import random
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

driver = os.path.abspath(sys.argv[1])
part = sys.argv[2]
seed = int(sys.argv[3]) if len(sys.argv) > 3 else 1
rounds = int(sys.argv[4]) if len(sys.argv) > 4 else 12
bin_dir = os.path.dirname(driver)
work = tempfile.mkdtemp()

LEAF = """
#[inline(never)] pub fn base() -> u32 { 5 }
pub static CALLS: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
#[inline(never)] pub fn apply(f: fn(u32) -> u32, n: u32) -> u32 { CALLS.fetch_add(1, std::sync::atomic::Ordering::Relaxed); f(n) }
"""

DEP = """
use std::cell::{Cell, RefCell};
use std::sync::atomic::{AtomicU32, Ordering::Relaxed};
thread_local!(pub static SEEN: Cell<u32> = const { Cell::new(3) });
thread_local!(static ZERO: Cell<u64> = const { Cell::new(0) });
pub struct Noisy(pub u32);
impl Drop for Noisy { fn drop(&mut self) { println!("drop {}", self.0); } }
thread_local!(static NOISY: RefCell<Option<Noisy>> = const { RefCell::new(None) });
thread_local!(static WORD: Cell<&'static str> = const { Cell::new("word") });
#[inline(never)] pub fn word() -> &'static str { CALLS.fetch_add(1, Relaxed); WORD.with(|w| w.get()) }
pub static CALLS: AtomicU32 = AtomicU32::new(0);
pub static TABLE: [u32; 4] = [1, 2, 3, 4];
pub static NAMES: [&str; 2] = ["one", "two"];
pub static STEP: fn(u32) -> u32 = private;
pub const LIMIT: u32 = 10;
#[macro_export] macro_rules! twice { ($e:expr) => { $e * 2 } }
#[inline(never)] fn private(n: u32) -> u32 { n + 1 }
#[inline] pub fn inlined(n: u32) -> u32 { n + 20 }
#[inline(never)] pub fn generic<T: Into<u64>>(n: T) -> u64 { n.into() + 30 }
#[inline(never)] pub fn body(n: u32) -> u32 {
    SEEN.with(|s| s.set(s.get() + n));
    ZERO.with(|z| z.set(z.get() + 1));
    private(n) * 2 + leaf::base() + leaf::apply(private, n) + STEP(n)
}
#[inline(never)] pub fn seen() -> (u32, u64) { (SEEN.with(|s| s.get()), ZERO.with(|z| z.get())) }
#[inline(never)] pub fn keep(n: u32) { NOISY.with(|k| *k.borrow_mut() = Some(Noisy(n))); }
// panics below
#[inline(never)] pub fn fails(n: u32) -> u32 {
    let _held = Noisy(n);
    if n > 1 { panic!("no {n}") }
    n
}
// constructors below
extern "C" fn first() { STARTED.store(STARTED.load(Relaxed) * 10 + 1, Relaxed); }
#[used] #[link_section = "__DATA,__mod_init_func,mod_init_funcs"] static FIRST: extern "C" fn() = first;
pub static STARTED: AtomicU32 = AtomicU32::new(0);
pub trait Shape { fn area(&self) -> u32; fn name(&self) -> String { "shape".into() } }
pub struct Square(pub u32);
impl Shape for Square { fn area(&self) -> u32 { self.0 * self.0 } }
pub struct Line;
impl Shape for Line { fn area(&self) -> u32 { 0 } fn name(&self) -> String { "line".into() } }
pub fn shapes() -> Vec<Box<dyn Shape>> { vec![Box::new(Square(3)), Box::new(Line)] }
"""

MAIN = """
mod own {
    #[inline(never)] pub fn first(n: u32) -> u32 { super::other::second(n) + 1 }
}
mod other {
    pub static COUNT: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(8);
    #[inline(never)] pub fn second(n: u32) -> u32 {
        COUNT.fetch_add(n, std::sync::atomic::Ordering::Relaxed) + dep::private_sum(n)
    }
}
fn main() {
    println!("{} {:?} {:?} {:?}", dep::body(4), dep::seen(), dep::TABLE, dep::NAMES);
    println!("{} {} {} {}", dep::LIMIT, dep::twice!(7), dep::inlined(1), dep::generic(2u32));
    for s in dep::shapes() { println!("{} {}", s.name(), s.area()); }
    println!("{} {}", dep::word(), std::thread::spawn(dep::word).join().unwrap());
    println!("started {}", dep::STARTED.load(std::sync::atomic::Ordering::Relaxed));
    println!("{} {}", own::first(2), other::COUNT.load(std::sync::atomic::Ordering::Relaxed));
    let other = std::thread::spawn(|| { dep::keep(77); dep::body(1); dep::seen() }).join().unwrap();
    println!("{other:?} {:?}", dep::seen());
    println!("{}", std::panic::catch_unwind(|| dep::fails(2)).is_err());
    dep::fails(3);
}
"""
DEP += "pub fn private_sum(n: u32) -> u32 { private(n) + TABLE[1] }\n"

source = {"leaf": LEAF, "dep": DEP, "main": MAIN}
env = {k: v for k, v in os.environ.items() if not k.startswith("ZRUST_")}
env |= {"ZRUST_BACKEND": "zjit-debug", "RUST_BACKTRACE": "1"}


def fail(what):
    print(what, file=sys.stderr)
    shutil.rmtree(work, ignore_errors=True)
    sys.exit(1)


def rustc(name, *args):
    flags = "--edition=2021 -Cdebuginfo=2 -Csplit-debuginfo=unpacked -Cprefer-dynamic -Ccodegen-units=4 -Cincremental=inc"
    r = subprocess.run([driver, "rustc", f"{name}.rs", *flags.split(), "--crate-name", name, "-L", ".", *args], cwd=work, env=env, capture_output=True, text=True)
    if r.returncode:
        fail(f"{name} does not build:\n{r.stderr}")


built = {}


def build():
    """What Cargo would run: a changed crate and all that depend on it."""
    dirty = False
    for name, args in [
        ("leaf", ["--crate-type=rlib"]),
        ("dep", ["--crate-type=rlib", "--extern", "leaf=libleaf.rlib"]),
        ("main", ["--extern", "dep=libdep.rlib", f"-Clinker={bin_dir}/zrust-jit-ld", "-o", "main"]),
    ]:
        dirty = dirty or built.get(name) != source[name]
        if dirty:
            with open(f"{work}/{name}.rs", "w") as f:
                f.write(source[name])
            rustc(name, *args)
            built[name] = source[name]


def run(image):
    r = subprocess.run([f"{work}/main"], env=env | {"ZRUST_JIT_IMAGE": image}, capture_output=True, text=True, timeout=60)
    notes = re.findall(r"^zrust-jit: image: (.*)\n", r.stderr, re.M)
    err = re.sub(r"^zrust-jit: image: .*\n", "", r.stderr, flags=re.M)
    err = re.sub(r"0x[0-9a-f]+", "ADDRESS", re.sub(r"thread '(.*)' \(\d+\)", r"thread '\1'", err))
    # Where the runner starts the program from is all that may differ below the program's own frames.
    err = re.sub(r"jit_main\.zig:\d+:\d+", "jit_main.zig", err)
    return notes, (r.returncode, r.stdout, err)


def check(what, first, then="loaded"):
    """Starts as after a build, then again: `first` and `then` are what the runner has to say about its image."""
    wanted = run("off")[1]
    if "panicked at dep.rs" not in wanted[2]:
        fail(f"{what}: the program itself fails:\n{wanted}")
    said = []
    for expected in [first, then]:
        notes, got = run("always,explain")
        said.append("; ".join(notes))
        if got != wanted:
            fail(f"{what}: {notes}\na full link gives\n{wanted}\nthe image gives\n{got}")
        if expected and not re.search(expected, said[-1]):
            fail(f"{what}: expected `{expected}`, the runner says {notes}")
    return said


def edit(crate, old, new):
    if source[crate].count(old) != 1:
        fail(f"{old!r} is {source[crate].count(old)} times in {crate}")
    source[crate] = source[crate].replace(old, new)


patched = "^patched"
image = f"{work}/main.jit/image"
patch = f"{work}/main.jit/patch"

build()
check("the first start", "there is no image yet; stored")

EDITS = [
    ("a private body", patched, [("dep", "{ n + 1 }", "{ n + 2 }")]),
    ("the same again", patched, [("dep", "{ n + 2 }", "{ n + 9 }")]),
    ("an inline body", patched, [("dep", "n + 20", "n + 21")]),
    ("a generic body", patched, [("dep", "n.into() + 30", "n.into() * 3")]),
    ("a constant", patched, [("dep", "LIMIT: u32 = 10", "LIMIT: u32 = 11")]),
    ("a static", patched, [("dep", "[1, 2, 3, 4]", "[1, 20, 3, 4]")]),
    ("a static with addresses", patched, [("dep", '["one", "two"]', '["one", "three"]')]),
    ("a trait impl", patched, [("dep", "self.0 * self.0", "self.0 * 4")]),
    ("a new trait method", patched, [("dep", "impl Shape for Square {", 'impl Shape for Square { fn name(&self) -> String { "square".into() }')]),
    ("a macro", patched, [("dep", "$e * 2", "$e * 3")]),
    ("a signature", patched, [("dep", "pub fn private_sum(n: u32) -> u32 { private(n)", "pub fn private_sum(n: u32, m: u32) -> u32 { m + private(n)"), ("main", "private_sum(n)", "private_sum(n, 5)")]),
    ("a line above a panic", patched, [("dep", "// panics below", "// panics below\n")]),
    ("a line in a function that panics", patched, [("dep", "    let _held", "\n    let _more = Noisy(50);\n    let _held")]),
    ("a body of the program", patched, [("main", "super::other::second(n) + 1", "super::other::second(n) + 100")]),
    ("a static of the program", patched, [("main", "AtomicU32::new(8)", "AtomicU32::new(80)")]),
    ("a crate below", patched, [("leaf", "{ 5 }", "{ 6 }")]),
    ("a crate that calls back", patched, [("leaf", "Relaxed); f(n) }", "Relaxed); f(n) + f(1) }")]),
    ("a new function", patched, [("dep", "fn private(n: u32) -> u32 { n + 9 }", "fn private(n: u32) -> u32 { added(n) }\n#[inline(never)] fn added(n: u32) -> u32 { n + 3 }")]),
    ("a function less", patched, [("dep", "{ added(n) }\n#[inline(never)] fn added(n: u32) -> u32 { n + 3 }", "{ n + 1 }")]),
    ("a static constructor", patched, [("dep", "* 10 + 1,", "* 10 + 2,")]),
    ("one more static constructor", patched, [("dep", "// constructors below", 'extern "C" fn second() { STARTED.store(STARTED.load(Relaxed) * 10 + 7, Relaxed); }\n#[used] #[link_section = "__DATA,__mod_init_func,mod_init_funcs"] static SECOND: extern "C" fn() = second;\n')]),
    ("the first static constructor of a crate", "a full link: a changed input has its first static constructor", [("leaf", "#[inline(never)] pub fn base()", 'extern "C" fn early() { println!("early"); }\n#[used] #[link_section = "__DATA,__mod_init_func,mod_init_funcs"] static EARLY: extern "C" fn() = early;\n#[inline(never)] pub fn base()')]),
    ("the first value of a thread-local", patched, [("dep", "Cell::new(3)", "Cell::new(4)")]),
    ("a thread-local that starts as an address", patched, [("dep", 'Cell::new("word")', 'Cell::new("other word")')]),
    ("one more thread-local", "a full link: the thread-locals of a changed input do not fit", [("dep", "// panics below", "thread_local!(pub static MORE: Cell<[u64; 9]> = const { Cell::new([1; 9]) });\n"), ("dep", "pub fn seen() -> (u32, u64) { (", "pub fn seen() -> (u32, u64) { (MORE.with(|m| m.get()[8]) as u32 + ")]),
    ("three crates at once", patched, [("leaf", "{ 6 }", "{ 7 }"), ("dep", "n + 21", "n + 22"), ("main", "second(n) + 100", "second(n) + 101")]),
]


def edits():
    for what, expected, changes in EDITS:
        for change in changes:
            edit(*change)
        build()
        check(what, expected)

    # Built again without a change: other files with the same bytes.
    built.clear()
    build()
    check("a build that changes nothing", "^loaded")


def random_edits():
    # Several edits between two starts, and room taken and freed many times over.
    for n in range(rounds):
        for crate, pattern in rng.sample([("leaf", r"\{ (\d+) \}"), ("dep", r"n \+ (\d+) \}"), ("dep", r"\[1, (\d+), 3, 4\]"), ("main", r"second\(n\) \+ (\d+)"), ("dep", r"Square\((\d+)\)\)")], rng.randint(1, 4)):
            at = re.search(pattern, source[crate])
            source[crate] = source[crate][: at.start(1)] + str(rng.randint(1, 4000)) + source[crate][at.end(1) :]
            if rng.random() < 0.3:
                build()
        padding = "".join(f"#[inline(never)] pub fn pad{i}(n: u32) -> u32 {{ n ^ {rng.randint(1, 99)} }}\n" for i in range(rng.randint(0, 300)))
        source["dep"] = source["dep"].split("// padding")[0] + "// padding\n" + padding
        build()
        # A full link stores an image with new room; without the room running out, most have to be patches.
        check(f"random edits {n} of seed {seed}", "^patched|a full link: no room is left")


def faults():
    # A file that is not one, or not of this program, is made again; nothing it holds is run.
    # The program's own edit is in the patch: a start that leaves the patch out has that input to link too.
    edit("main", "super::other::second(n) + 1", "super::other::second(n) + 3")
    build()
    check("an edit to damage", patched)
    whole = {name: open(name, "rb").read() for name in [image, patch]}
    # With an edit on top, so that a start has to read all there is, the tables of names too.
    edit("leaf", "{ 5 }", "{ 6 }")
    build()
    intact = check("an edit on top", patched)[0]
    for name in whole:
        size = len(whole[name])
        places = [3, 40, 100, *(16384 + (size - 16384) * n // 20 for n in range(20)), size - 1]
        noticed = 0
        for what, bytes_ in [
            ("an empty file", b""),
            ("a header alone", whole[name][:16384]),
            ("half of it", whole[name][: size // 2]),
            ("all but its end", whole[name][:-1000]),
            ("more than it", whole[name] + b"more"),
            ("another file", b"zrust" * 100000),
            *((f"byte {at}", whole[name][:at] + bytes([whole[name][at] ^ 1]) + whole[name][at + 1 :]) for at in places),
        ]:
            # Both files: the start before this may have made an image that the patch is not of.
            for path in whole:
                with open(path, "wb") as f:
                    f.write(bytes_ if path == name else whole[path])
            # Without a patch that can be read, one is made from the image alone.
            said = check(f"{os.path.basename(name)}: {what}", "a full link: the file is damaged; stored|^patched")
            if said[0] != intact:
                noticed += what.startswith("byte")
            elif not what.startswith("byte"):
                fail(f"{name}: {what} was not noticed")
        # The others are where nothing is, between two tables.
        if noticed < len(places) - 2:
            fail(f"damage to {name} was noticed {noticed} times of {len(places)}")

    # A directory that cannot be written to costs a full link each time, and nothing else.
    os.unlink(image)
    os.unlink(patch)
    os.chmod(f"{work}/main.jit", 0o555)
    check("no place for an image", "not stored", "not stored")
    os.chmod(f"{work}/main.jit", 0o755)
    check("a place again", "stored")

    # Many starts at once after an edit: each does what a full link does, whoever writes the image.
    for value in [400, 500, 600]:
        source["leaf"] = re.sub(r"\{ \d+ \}", f"{{ {value} }}", source["leaf"])
        build()
        wanted = run("off")[1]
        starts = [subprocess.Popen([f"{work}/main"], env=env | {"ZRUST_JIT_IMAGE": "always"}, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True) for _ in range(8)]
        for p in starts:
            if p.communicate(timeout=60)[0] != wanted[1] or p.returncode != wanted[0]:
                fail(f"a start among eight differs after the edit to {value}")
        check(f"after eight starts with {value}", None)

    # Starts killed at any point, whether they store or patch, leave an image the next one can trust.
    for n in range(24):
        if n % 3 == 0 and os.path.exists(image):
            os.unlink(image)
        source["leaf"] = re.sub(r"\{ \d+ \}", f"{{ {1000 + n} }}", source["leaf"])
        if n % 6 == 1:
            build()
        p = subprocess.Popen([f"{work}/main"], env=env | {"ZRUST_JIT_IMAGE": "always"}, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(rng.random() * 0.02)
        p.send_signal(signal.SIGKILL)
        p.wait()
        check(f"after a killed start {n}", None)
    left = sorted(set(os.listdir(f"{work}/main.jit")) - {"manifest", "image", "image.new", "patch", "patch.new"})
    if [name for name in left if not name.endswith(".o")]:
        fail(f"files are left over: {left}")

    # Without `always` a small program has no image: its link is as fast.
    for path in [image, patch]:
        if os.path.exists(path):
            os.unlink(path)
    for _ in range(3):
        run("")
    if os.path.exists(image):
        fail("a small program was stored")


def cargo():
    """Edits as Cargo builds them: it empties the program's directory before each build, and rustc names the objects of
    an incremental build anew. Neither may cost the image."""
    dirs = {"CARGO_HOME": f"{work}/home", "CARGO_TARGET_DIR": f"{work}/target", "ZRUST_OBJECT_CACHE": f"{work}/cache"}
    clean = {k: v for k, v in env.items() if not k.startswith("CARGO") and k not in ("RUSTFLAGS", "RUSTC_WRAPPER")}
    files = {
        "Cargo.toml": '[package]\nname = "probe"\nversion = "0.1.0"\nedition = "2024"\n',
        "src/lib.rs": "pub fn value() -> i32 { 42 }\n",
        "src/main.rs": 'mod other { pub fn more() -> i32 { 1 } }\nfn main() { println!("{}", probe::value() + other::more()) }\n',
    }
    os.mkdir(f"{work}/src")
    for what, name, old, new, expected, out in [
        ("the first run", None, "", "", "a full link: there is no image yet; stored", 43),
        ("nothing", None, "", "", "loaded", 43),
        ("the library", "src/lib.rs", "42", "43", patched, 44),
        ("the program", "src/main.rs", "{ 1 }", "{ 2 }", patched, 45),
        ("the program again", "src/main.rs", "{ 2 }", "{ 3 }", patched, 46),
        ("nothing again", None, "", "", "loaded", 46),
    ]:
        if name:
            files[name] = files[name].replace(old, new)
        for path, text in files.items():
            if not os.path.exists(f"{work}/{path}") or open(f"{work}/{path}").read() != text:
                with open(f"{work}/{path}", "w") as f:
                    f.write(text)
        r = subprocess.run([driver, "cargo", "run", "--offline"], cwd=work, env=clean | dirs | {"CARGO_INCREMENTAL": "1", "ZRUST_JIT_IMAGE": "always,explain"}, capture_output=True, text=True)
        notes = "; ".join(re.findall(r"^zrust-jit: image: (.*)\n", r.stderr, re.M))
        if r.returncode or r.stdout != f"{out}\n" or not re.search(expected, notes):
            fail(f"Cargo, {what}: expected {out} and `{expected}`, got {r.stdout!r} and `{notes}`:\n{r.stderr}")

rng = random.Random(seed)
{"edits": edits, "random": random_edits, "faults": faults, "cargo": cargo}[part]()
shutil.rmtree(work)
print(f"jit image {part} ok")
