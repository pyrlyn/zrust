use std::hint::black_box;
// A float beside a 128-bit integer: the float half would go in a floating-point register, which zjit does not do.
#[derive(Copy, Clone)]
struct Other { signal: f64, action: u128 }
#[inline(never)]
fn other(id: Other) -> u64 { id.signal as u64 ^ id.action as u64 ^ (id.action >> 64) as u64 }
fn main() {
    let id = Other { signal: black_box(17.0), action: (3u128 << 64) | 2 };
    assert!(other(id) == 16);
    println!("wide pair shape control ok");
}
