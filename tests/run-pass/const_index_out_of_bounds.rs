// expect-stdout: 2
// expect-stdout: panicked
// rustc-flags: -Zmir-opt-level=2
// zjit: strict
#![allow(unconditional_panic)]

// rustc's MIR optimizer (`-O`, or the MIR level above) makes the index a constant: the access becomes element 2^64 - 3 of
// an array of two, behind the bounds check that always fails. It never runs, but it has to be compiled. Found by
// `scripts/difftest.py --program 1:2` (llvm-O2).
#[inline(never)]
fn element(a: [i64; 2], out_of_bounds: bool) -> i64 {
    if out_of_bounds { a[(-3isize) as usize] } else { a[1] }
}

fn main() {
    // The panic is expected; its message would only be noise in the test output.
    std::panic::set_hook(Box::new(|_| {}));
    println!("{}", element([1, 2], false));
    let result = std::panic::catch_unwind(|| element([1, 2], true));
    println!("{}", if result.is_err() { "panicked" } else { "returned" });
}
