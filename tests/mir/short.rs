//! The same edit must reach the exit status even below the default threshold.
extern "C" fn step(x: i32) -> i32 {
    x + 17
}

fn main() {
    std::process::exit(step(25));
}
