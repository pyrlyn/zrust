// Hot calls between modules: rustc puts each module in a codegen unit of its own, so inlining across them needs
// cross-unit optimization (stock rustc's crate-local ThinLTO at -O, or one unit).
use std::hint::black_box;

mod hash {
    pub fn mix(mut x: u64) -> u64 {
        for k in 0..3u32 {
            x ^= x >> (29 + k);
            x = x.wrapping_mul(0xbf58_476d_1ce4_e5b9);
            x ^= x >> 32;
        }
        x
    }
}

mod table {
    pub struct Table { pub slots: Vec<u64> }
    impl Table {
        pub fn insert(&mut self, key: u64) -> bool {
            let mask = self.slots.len() as u64 - 1;
            let mut at = crate::hash::mix(key) & mask;
            loop {
                let slot = &mut self.slots[at as usize];
                if *slot == 0 { *slot = key; return true; }
                if *slot == key { return false; }
                at = (at + 1) & mask;
            }
        }
    }
}

mod stats {
    pub fn fold(acc: u64, x: u64) -> u64 {
        let y = crate::hash::mix(x ^ acc);
        acc.rotate_left(5) ^ y ^ (y >> 17)
    }
}

fn main() {
    let n = black_box(4_000_000u64);
    let mut t = table::Table { slots: vec![0; 1 << 23] };
    let mut acc = 0u64;
    let mut fresh = 0u64;
    for i in 1..=n {
        let key = hash::mix(i) | 1;
        fresh += t.insert(key) as u64;
        acc = stats::fold(acc, key);
    }
    println!("{acc:x} {fresh}");
}
