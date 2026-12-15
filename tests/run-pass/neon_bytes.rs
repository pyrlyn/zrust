// expect-stdout: NEON bytes ok
// zjit: strict

// The two NEON operations on sixteen bytes that reach the code generator as LLVM intrinsics and are built from the
// bytes: the pairwise maximum (`vpmaxq_u8`) and the table lookup (`vqtbl1q_u8`). They are declared here as the
// standard library declares them and called on local vectors, so no vector crosses a call.

#![allow(internal_features)]
#![cfg_attr(target_arch = "aarch64", feature(link_llvm_intrinsics, simd_ffi))]

#[cfg(target_arch = "aarch64")]
mod neon {
    use std::arch::aarch64::uint8x16_t;
    use std::hint::black_box;
    use std::mem::transmute;

    unsafe extern "llvm-intrinsic" {
        #[link_name = "llvm.aarch64.neon.umaxp.v16i8"]
        fn umaxp(x: uint8x16_t, y: uint8x16_t) -> uint8x16_t;
        #[link_name = "llvm.aarch64.neon.tbl1.v16i8"]
        fn tbl1(table: uint8x16_t, indices: uint8x16_t) -> uint8x16_t;
    }

    #[inline(never)]
    fn pairwise_max(x: &[u8; 16], y: &[u8; 16]) -> [u8; 16] {
        unsafe { transmute(umaxp(transmute(*x), transmute(*y))) }
    }

    #[inline(never)]
    fn lookup(table: &[u8; 16], indices: &[u8; 16]) -> [u8; 16] {
        unsafe { transmute(tbl1(transmute(*table), transmute(*indices))) }
    }

    pub fn check() {
        let mut state: u64 = 0x9e37_79b9_7f4a_7c15;
        let mut next = move || {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            state
        };
        for _ in 0..2000 {
            let mut x = [0u8; 16];
            let mut y = [0u8; 16];
            let mut indices = [0u8; 16];
            for lane in 0..16 {
                x[lane] = next() as u8;
                y[lane] = next() as u8;
                // Half of them inside the table, the others anywhere in a byte: past the table the result is 0.
                indices[lane] = if next() % 2 == 0 { (next() % 16) as u8 } else { next() as u8 };
            }
            let (x, y, indices) = (black_box(x), black_box(y), black_box(indices));

            let max = pairwise_max(&x, &y);
            for lane in 0..8 {
                assert!(max[lane] == x[2 * lane].max(x[2 * lane + 1]));
                assert!(max[lane + 8] == y[2 * lane].max(y[2 * lane + 1]));
            }

            let found = lookup(&x, &indices);
            for lane in 0..16 {
                let index = indices[lane] as usize;
                assert!(found[lane] == if index < 16 { x[index] } else { 0 });
            }
        }
    }
}

fn main() {
    #[cfg(target_arch = "aarch64")]
    neon::check();
    println!("NEON bytes ok");
}
