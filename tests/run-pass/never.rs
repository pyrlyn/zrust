// expect-stdout: 7
// rustc-flags: -C panic=abort

// An enum with a variant no value can be of: rustc lays out only the other one, and the code that names the variant
// still has to be made.

use std::hint::black_box;

enum Never {}

#[inline(never)]
fn wrap(never: Never) -> Result<u32, Never> {
    Err(never)
}

#[inline(never)]
fn unwrap(result: Result<u32, Never>) -> u32 {
    match result {
        Ok(value) => value,
        Err(never) => match never {},
    }
}

fn main() {
    // Nothing can call it, but a pointer to it asks for its code.
    let wrapper: fn(Never) -> Result<u32, Never> = wrap;
    black_box(wrapper);
    println!("{}", unwrap(black_box(Ok(7))));
}
