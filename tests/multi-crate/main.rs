// Two crates built by one compiler, compared with stock rustc (build.zig, addMultiCrateTests): calls, inlining and
// generics across the crate boundary and across modules, a static and an exported symbol of the library, and a
// panic of the library caught here.
use std::hint::black_box;
mod a { pub fn step(x: u64) -> u64 { dep::plain(x).wrapping_add(super::b::step(x)) } }
mod b { pub fn step(x: u64) -> u64 { dep::generic(x as u32) } }
fn main() {
    let mut acc = 0u64;
    for i in 0..black_box(300_000u64) { acc = acc.wrapping_add(a::step(i ^ acc)); }
    println!("{acc:x} {} {}", dep::scale(black_box(9)), dep::dep_exported(black_box(3)));
    std::panic::set_hook(Box::new(|_| {}));
    println!("{:?} {:?}", std::panic::catch_unwind(|| dep::checked(black_box(4))), std::panic::catch_unwind(|| dep::checked(black_box(13))).is_err());
}
