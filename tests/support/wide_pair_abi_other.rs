use std::hint::black_box;
#[derive(Copy, Clone)]
struct Other { signal: u32, action: u128 }
#[inline(never)]
fn other(id: Other) -> u64 { id.signal as u64 ^ id.action as u64 ^ (id.action >> 64) as u64 }
fn main() {
    let id = Other { signal: black_box(17), action: (3u128 << 64) | 2 };
    assert!(other(id) == 16);
    println!("wide pair shape control ok");
}
