//! Rust ABI and two arguments are intentionally outside the native entry contract.
fn step(x: i32, y: i32) -> i32 {
    x - y
}

fn main() {
    std::process::exit(step(step(step(61, 3), 5), 7));
}
