// expect-stdout: plain 7
// expect-stdout: generic 3
// expect-stdout: generic 4
// expect-stdout: inlined 10
// expect-stdout: unmangled 42
// rustc-flags: -g -C symbol-mangling-version=v0

// The names debug info gives functions. A function with code of its own has a symbol, and its description refers to
// that symbol for the mangled name; a function that is only ever inlined has none, and its description spells the
// name out; a function that is not mangled has one name. `zig build test` reads the debug info of this program's
// objects, its dump and the stream of its build (`addLinkageNameTests` in `build.zig`), on top of running it.

// Each of the three prints, so that an optimizer has to keep its code: one that only computed a value would be
// folded into `main` and deleted, whatever `inline(never)` says.
#[inline(never)]
fn plain(x: u32) {
    println!("plain {}", x + 1);
}

#[inline(never)]
fn generic<T: std::fmt::Display>(value: T) {
    println!("generic {value}");
}

#[unsafe(no_mangle)]
#[inline(never)]
pub extern "C" fn zrust_test_unmangled(x: u32) {
    println!("unmangled {}", x + 40);
}

#[inline(always)]
fn inlined(x: u32) -> u32 {
    x * 2
}

fn main() {
    // Known only when the program runs, so that no call is folded to a constant.
    let one = std::env::args().count() as u32;
    plain(one + 5);
    generic(one as u8 + 2);
    generic(one as u64 + 3);
    println!("inlined {}", inlined(one + 4));
    zrust_test_unmangled(one + 1);
}
