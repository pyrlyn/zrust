// Keep the hot caller's symbol identifiable while letting the optimizer inline the leaf.
mod caller {
    #[inline(never)]
    #[unsafe(no_mangle)]
    pub extern "C" fn cgu_probe_hot(steps: u64) -> u64 {
        (0..steps).fold(0, |acc, n| super::leaf::cgu_probe_leaf(acc ^ n, 7))
    }
}

mod leaf {
    #[unsafe(no_mangle)]
    pub extern "C" fn cgu_probe_leaf(mut x: u64, round: u64) -> u64 {
        for k in 0..round {
            x = x.wrapping_mul(3).rotate_left(7);
            x ^= k.wrapping_mul(11);
        }
        x ^ 42
    }
}

fn main() {
    println!("{:016x}", caller::cgu_probe_hot(std::hint::black_box(512)));
}
