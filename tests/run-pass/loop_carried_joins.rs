// expect-stdout: 00000000 00000001 0000000000000000 9
// expect-stdout: 3fffffe8 00000800 00000400c200087f f
// expect-stdout: e37a1472 64178f5a 99d8e4b028cd5053 f
// expect-stdout: 00000000 d97cb415 1251aa2900000000 f
// expect-stdout: 00000000 8000010d 000000f500000000 f
// rustc-flags: -C overflow-checks=on
// zjit: strict

// Each successor uses the old values, and all three results feed the next switch.
// The printed path mask also checks that the edge cases exercise all four predecessors.
#[inline(never)]
fn run(mut a: u32, mut b: u32, mut c: u64) -> (u32, u32, u64, u8) {
    let mut visited = 0u8;
    for step in 0..16 {
        let selector = (a ^ c as u32 ^ step) & 3;
        visited |= 1 << selector;
        (a, b, c) = match selector {
            0 => (b, c as u32, c.wrapping_add(u64::from(a))),
            1 => (b.rotate_left(3), a, c.wrapping_sub(u64::from(b))),
            2 => (
                a.wrapping_add(b.rotate_right(5)),
                b ^ c as u32,
                c.rotate_left(7),
            ),
            _ => (
                c as u32 ^ a,
                a.wrapping_sub(b),
                c ^ ((u64::from(b) << 32) | u64::from(a)),
            ),
        };
    }
    (a, b, c, visited)
}

fn main() {
    for (a, b, c) in [
        (0, 1, 0),
        (0, 1, 1),
        (u32::MAX, 2, u64::MAX),
        (0x1357_9bdf, 0x2468_ace0, 0x0123_4567_89ab_cdef),
        (0x8000_0000, 0x7fff_ffff, 0x8000_0000_0000_0000),
    ] {
        let (a, b, c) = std::hint::black_box((a, b, c));
        let (a, b, c, visited) = run(a, b, c);
        println!("{a:08x} {b:08x} {c:016x} {visited:x}");
    }
}
