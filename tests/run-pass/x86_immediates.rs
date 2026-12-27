// expect-stdout: low 5
// expect-stdout: high 15
// expect-stdout: prefetched 7

// LLVM intrinsics that take an immediate, `llvm.x86.pclmulqdq` and `llvm.prefetch`: core's wrappers compute it from a
// const generic into locals, and an unoptimized build has to pass the constant, not what it loads from them. Elsewhere
// than on x86-64 the same products are computed bit by bit.
use std::hint::black_box;

/// The product of two polynomials over GF(2) that fits 64 bits.
fn bit_by_bit(x: u64, y: u64) -> u64 {
    let mut product = 0;
    let mut bit = 0;
    while bit < 32 {
        if y >> bit & 1 == 1 {
            product ^= x << bit;
        }
        bit += 1;
    }
    product
}

#[cfg(target_arch = "x86_64")]
mod x86 {
    use std::arch::x86_64::*;

    #[target_feature(enable = "pclmulqdq")]
    pub fn products(a: [u64; 2], b: [u64; 2]) -> (u64, u64) {
        let a = _mm_set_epi64x(a[1] as i64, a[0] as i64);
        let b = _mm_set_epi64x(b[1] as i64, b[0] as i64);
        let low = _mm_clmulepi64_si128::<0x00>(a, b);
        let high = _mm_clmulepi64_si128::<0x11>(a, b);
        (_mm_cvtsi128_si64(low) as u64, _mm_cvtsi128_si64(high) as u64)
    }

    pub fn prefetch(value: &u32) {
        let at = (value as *const u32).cast();
        unsafe {
            _mm_prefetch::<_MM_HINT_T0>(at);
            _mm_prefetch::<_MM_HINT_NTA>(at);
        }
    }
}

fn products(a: [u64; 2], b: [u64; 2]) -> (u64, u64) {
    #[cfg(target_arch = "x86_64")]
    if std::is_x86_feature_detected!("pclmulqdq") {
        return unsafe { x86::products(a, b) };
    }
    (bit_by_bit(a[0], b[0]), bit_by_bit(a[1], b[1]))
}

fn main() {
    // 3 * 3 without carries is 5, and 5 * 3 is 15.
    let (low, high) = products(black_box([3, 5]), black_box([3, 3]));
    println!("low {low}");
    println!("high {high}");
    let value = black_box(7u32);
    #[cfg(target_arch = "x86_64")]
    x86::prefetch(&value);
    println!("prefetched {value}");
}
