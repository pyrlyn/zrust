//! The two native returns after the threshold feed different branches.
extern "C" fn step(x: i32) -> i32 {
    if x < 0 { x - 1 } else { x + 1 }
}

fn main() {
    let first = step(0);
    let second = step(i32::MAX);
    let third = step(second);
    if first == 1 && second == i32::MIN && third == i32::MAX {
        std::process::exit(57);
    }
    std::process::exit(91);
}
