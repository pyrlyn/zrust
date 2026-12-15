// expect-stdout: neon ok 6
// zjit: strict

// The 64-bit NEON vectors that `core::arch` takes directly (`int32x2_t`, `uint32x2_t`, `uint16x4_t`) and the saturating
// doubling multiply `sqdmulh` in its four shapes, as zmij uses them to write the digits of a float. Each result is
// checked against the same arithmetic done one lane at a time.

fn doubling_high(x: i64, y: i64, bits: u32) -> i64 {
    ((x * y) >> (bits - 1)).min((1 << (bits - 1)) - 1)
}

#[cfg(target_arch = "aarch64")]
fn checked() -> usize {
    use std::arch::aarch64::*;
    use std::mem::transmute;
    let edges32 = [i32::MIN, i32::MIN + 1, -1, 0, 1, 1374389535, i32::MAX];
    let edges16 = [i16::MIN, i16::MIN + 1, -2, 0, 3, 0x0ce0, i16::MAX];
    let mut cases = 0;
    unsafe {
        for &x in &edges32 {
            for &y in &edges32 {
                let narrow: [i32; 2] = transmute(vqdmulh_s32(vdup_n_s32(x), transmute::<[i32; 2], int32x2_t>([y, x])));
                let wide: [i32; 4] = transmute(vqdmulhq_s32(vdupq_n_s32(x), transmute::<[i32; 4], int32x4_t>([y, x, y.wrapping_neg(), 7])));
                let want = |b: i32| doubling_high(x as i64, b as i64, 32) as i32;
                assert_eq!(narrow, [want(y), want(x)]);
                assert_eq!(wide, [want(y), want(x), want(y.wrapping_neg()), want(7)]);
            }
        }
        cases += 2;
        for &x in &edges16 {
            for &y in &edges16 {
                let narrow: [i16; 4] = transmute(vqdmulh_s16(vdup_n_s16(x), transmute::<[i16; 4], int16x4_t>([y, x, 1, -1])));
                let wide: [i16; 8] = transmute(vqdmulhq_s16(vdupq_n_s16(x), vdupq_n_s16(y)));
                let want = |b: i16| doubling_high(x as i64, b as i64, 16) as i16;
                assert_eq!(narrow, [want(y), want(x), want(1), want(-1)]);
                assert_eq!(wide, [want(y); 8]);
            }
        }
        cases += 2;
        // zmij's split of eight digits into pairs: shifts, multiply-adds and widening of 64-bit vectors.
        for value in [0u64, 12345678_87654321, 99999999_99999999, 10000000_00000001] {
            let (high, low) = (value / 100_000_000, value % 100_000_000);
            let both: int32x2_t = vreinterpret_s32_u64(transmute::<u64, uint64x1_t>((high << 32) | low));
            let quotient = vreinterpret_s32_u32(vshr_n_u32(vreinterpret_u32_s32(vqdmulh_n_s32(both, 1374389535)), 9));
            let parts: [i32; 2] = transmute(vmla_n_s32(both, quotient, -10000));
            let widened: [u32; 4] = transmute(vshll_n_u16(transmute::<[i32; 2], uint16x4_t>(parts), 0));
            let lanes = |v: u64| {
                let q = (doubling_high(v as i64, 1374389535, 32) as u32 >> 9) as i64;
                (v as i64 - q * 10000) as i32
            };
            assert_eq!(parts, [lanes(low), lanes(high)]);
            let halves: [u16; 4] = transmute(parts);
            assert_eq!(widened, halves.map(u32::from));
        }
        cases += 2;
    }
    cases
}

#[cfg(not(target_arch = "aarch64"))]
fn checked() -> usize {
    assert_eq!(doubling_high(i32::MIN as i64, i32::MIN as i64, 32), i32::MAX as i64);
    6
}

fn main() {
    println!("neon ok {}", checked());
}
