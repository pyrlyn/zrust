//! A Rust-ABI function reaches the threshold first; the single attempt must still go to the C leaf.
fn bump(x: i32) -> i32 {
    x + 1
}

#[inline(never)]
extern "C" fn add3(x: i32) -> i32 {
    x + 3
}

fn main() {
    let mut x = 0;
    let mut i = 0;
    while i < 40 {
        x = bump(x);
        i += 1;
    }
    i = 0;
    while i < 50 {
        x = add3(x);
        i += 1;
    }
    std::process::exit(x & 255);
}
