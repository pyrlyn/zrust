// expect-stdout: SIMD lanes ok
// zjit: strict

// Every SIMD intrinsic the code generator builds from scalar operations, on vectors of each lane size and of several
// lane counts, against the same operation done on arrays: vectors of several registers, of one, and of less than one,
// which is where an operation on a register of lanes at a time has to stop short. A vector stays inside the function
// that makes it: only arrays cross a call, so no vector ABI is involved.
//
// The lane counts that are no power of two (3, 5, 6, 7, 12, 63) are the vectors rustc does not lay out as vectors:
// `Simd` is `#[repr(simd, packed)]`, so such a vector is its lanes without padding, an aggregate as large as the array
// (which is why `transmute` still fits), and its lanes are known from its type alone. The indices of their shuffles
// are a plain `#[repr(simd)]` vector, which is padded to a power of two.

#![allow(internal_features)]
#![feature(core_intrinsics, portable_simd, repr_simd)]

use std::hint::black_box;
use std::mem::transmute;
use std::simd::Simd;

/// The indices of a shuffle are passed as a vector of `u32`.
#[repr(simd)]
struct Indices<const N: usize>([u32; N]);

/// Lanes of both vectors, out of order: lane `i` of the result is lane `3 * i + 1` of the two end to end.
const fn mixed<const N: usize>() -> Indices<N> {
    let mut indices = [0u32; N];
    let mut lane = 0;
    while lane < N {
        indices[lane] = ((3 * lane + 1) % (2 * N)) as u32;
        lane += 1;
    }
    Indices(indices)
}

struct Random(u64);

impl Random {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0
    }
}

macro_rules! unary {
    ($name:ident, $intrinsic:ident, $from:ty, $from_array:ty, $to:ty, $to_array:ty) => {
        #[inline(never)]
        pub fn $name(x: &$from_array) -> $to_array {
            unsafe {
                let x: $from = transmute(*x);
                let out: $to = $intrinsic(x);
                transmute(out)
            }
        }
    };
}

macro_rules! binary {
    ($name:ident, $intrinsic:ident, $from:ty, $from_array:ty, $to:ty, $to_array:ty) => {
        #[inline(never)]
        pub fn $name(x: &$from_array, y: &$from_array) -> $to_array {
            unsafe {
                let x: $from = transmute(*x);
                let y: $from = transmute(*y);
                let out: $to = $intrinsic(x, y);
                transmute(out)
            }
        }
    };
}

/// The operations that only move the bits of a lane, so they are the same for integers and floats.
macro_rules! moves {
    ($lane:ty, $mask:ty, $count:literal) => {
        pub const N: usize = $count;
        pub type Array = [$lane; N];
        pub type Vector = Simd<$lane, N>;
        pub type MaskArray = [$mask; N];
        pub type MaskVector = Simd<$mask, N>;

        #[inline(never)]
        pub fn splat(value: $lane) -> Array {
            unsafe {
                let out: Vector = simd_splat(value);
                transmute(out)
            }
        }

        #[inline(never)]
        pub fn first(x: &Array) -> $lane {
            unsafe {
                let x: Vector = transmute(*x);
                simd_extract(x, 0)
            }
        }

        #[inline(never)]
        pub fn last(x: &Array) -> $lane {
            unsafe {
                let x: Vector = transmute(*x);
                simd_extract(x, const { (N - 1) as u32 })
            }
        }

        #[inline(never)]
        pub fn with_last(x: &Array, value: $lane) -> Array {
            unsafe {
                let x: Vector = transmute(*x);
                let out: Vector = simd_insert(x, const { (N - 1) as u32 }, value);
                transmute(out)
            }
        }

        #[inline(never)]
        pub fn shuffle(x: &Array, y: &Array) -> Array {
            unsafe {
                let x: Vector = transmute(*x);
                let y: Vector = transmute(*y);
                let out: Vector = simd_shuffle(x, y, const { mixed::<N>() });
                transmute(out)
            }
        }

        #[inline(never)]
        pub fn select(mask: &MaskArray, x: &Array, y: &Array) -> Array {
            unsafe {
                let mask: MaskVector = transmute(*mask);
                let x: Vector = transmute(*x);
                let y: Vector = transmute(*y);
                let out: Vector = simd_select(mask, x, y);
                transmute(out)
            }
        }

        /// A mask whose lanes are true and false in no order.
        pub fn mask(random: &mut Random) -> MaskArray {
            let mut mask = [0; N];
            for lane in 0..N {
                mask[lane] = if random.next() % 2 == 0 { -1 } else { 0 };
            }
            black_box(mask)
        }

        pub fn check_moves(random: &mut Random, x: &Array, y: &Array) {
            let value = black_box(y[0]);
            let all = splat(value);
            for lane in 0..N {
                assert!(all[lane].to_bits() == value.to_bits());
            }
            assert!(first(x).to_bits() == x[0].to_bits());
            assert!(last(x).to_bits() == x[N - 1].to_bits());
            let put = with_last(x, value);
            for lane in 0..N {
                let expected = if lane == N - 1 { value } else { x[lane] };
                assert!(put[lane].to_bits() == expected.to_bits());
            }
            let shuffled = shuffle(x, y);
            for lane in 0..N {
                let from = (3 * lane + 1) % (2 * N);
                let expected = if from < N { x[from] } else { y[from - N] };
                assert!(shuffled[lane].to_bits() == expected.to_bits());
            }
            let mask = mask(random);
            let selected = select(&mask, x, y);
            for lane in 0..N {
                let expected = if mask[lane] < 0 { x[lane] } else { y[lane] };
                assert!(selected[lane].to_bits() == expected.to_bits());
            }
        }
    };
}

/// An integer is its own bits; a float has `to_bits` already.
trait Bits: Copy {
    fn to_bits(self) -> Self {
        self
    }
}

/// rustc rejects `simd_neg` on unsigned lanes. Signed modules compare it with wrapping negation.
/// The names are arguments so they resolve in the module that asks, not where these macros are written.
macro_rules! define_neg {
    (i8, $vec:ident, $arr:ident, $intrinsic:ident) => { unary!(negated, $intrinsic, $vec, $arr, $vec, $arr); };
    (i16, $vec:ident, $arr:ident, $intrinsic:ident) => { unary!(negated, $intrinsic, $vec, $arr, $vec, $arr); };
    (i32, $vec:ident, $arr:ident, $intrinsic:ident) => { unary!(negated, $intrinsic, $vec, $arr, $vec, $arr); };
    (i64, $vec:ident, $arr:ident, $intrinsic:ident) => { unary!(negated, $intrinsic, $vec, $arr, $vec, $arr); };
    (isize, $vec:ident, $arr:ident, $intrinsic:ident) => { unary!(negated, $intrinsic, $vec, $arr, $vec, $arr); };
    ($other:ty, $vec:ident, $arr:ident, $intrinsic:ident) => {};
}

macro_rules! check_neg {
    (i8, $x:ident, $n:ident, $neg:ident) => { check_neg!(@go $x, $n, $neg); };
    (i16, $x:ident, $n:ident, $neg:ident) => { check_neg!(@go $x, $n, $neg); };
    (i32, $x:ident, $n:ident, $neg:ident) => { check_neg!(@go $x, $n, $neg); };
    (i64, $x:ident, $n:ident, $neg:ident) => { check_neg!(@go $x, $n, $neg); };
    (isize, $x:ident, $n:ident, $neg:ident) => { check_neg!(@go $x, $n, $neg); };
    (@go $x:ident, $n:ident, $neg:ident) => {{
        let flipped = $neg(&$x);
        for lane in 0..$n {
            assert!(flipped[lane] == $x[lane].wrapping_neg());
        }
    }};
    ($other:ty, $x:ident, $n:ident, $neg:ident) => {};
}

macro_rules! integers {
    ($name:ident, $lane:ident, $mask:ty, $count:literal, $bitmask:ty, $other:ty) => {
        mod $name {
            use super::*;
            use std::intrinsics::simd::*;

            moves!($lane, $mask, $count);

            pub type OtherArray = [$other; N];
            pub type OtherVector = Simd<$other, N>;

            binary!(eq, simd_eq, Vector, Array, MaskVector, MaskArray);
            binary!(ne, simd_ne, Vector, Array, MaskVector, MaskArray);
            binary!(lt, simd_lt, Vector, Array, MaskVector, MaskArray);
            binary!(le, simd_le, Vector, Array, MaskVector, MaskArray);
            binary!(gt, simd_gt, Vector, Array, MaskVector, MaskArray);
            binary!(ge, simd_ge, Vector, Array, MaskVector, MaskArray);
            binary!(and, simd_and, Vector, Array, Vector, Array);
            binary!(or, simd_or, Vector, Array, Vector, Array);
            binary!(xor, simd_xor, Vector, Array, Vector, Array);
            binary!(add, simd_add, Vector, Array, Vector, Array);
            binary!(sub, simd_sub, Vector, Array, Vector, Array);
            binary!(mul, simd_mul, Vector, Array, Vector, Array);
            binary!(shl, simd_shl, Vector, Array, Vector, Array);
            binary!(shr, simd_shr, Vector, Array, Vector, Array);
            binary!(divided, simd_div, Vector, Array, Vector, Array);
            binary!(remained, simd_rem, Vector, Array, Vector, Array);
            binary!(sat_add, simd_saturating_add, Vector, Array, Vector, Array);
            binary!(sat_sub, simd_saturating_sub, Vector, Array, Vector, Array);
            // `simd_neg` of an unsigned lane is rejected by rustc, so only the signed modules get it.
            define_neg!($lane, Vector, Array, simd_neg);
            unary!(cast, simd_cast, Vector, Array, OtherVector, OtherArray);
            unary!(as_other, simd_as, Vector, Array, OtherVector, OtherArray);
            unary!(bitmask, simd_bitmask, MaskVector, MaskArray, $bitmask, $bitmask);

            #[inline(never)]
            pub fn all(mask: &MaskArray) -> bool {
                unsafe {
                    let mask: MaskVector = transmute(*mask);
                    simd_reduce_all(mask)
                }
            }

            #[inline(never)]
            pub fn any(mask: &MaskArray) -> bool {
                unsafe {
                    let mask: MaskVector = transmute(*mask);
                    simd_reduce_any(mask)
                }
            }

            #[inline(never)]
            pub fn sum(x: &Array) -> $lane {
                unsafe { simd_reduce_add_ordered::<Vector, $lane>(transmute(*x), 0) }
            }
            #[inline(never)]
            pub fn product(x: &Array) -> $lane {
                unsafe { simd_reduce_mul_unordered::<Vector, $lane>(transmute(*x)) }
            }
            #[inline(never)]
            pub fn least(x: &Array) -> $lane {
                unsafe { simd_reduce_min::<Vector, $lane>(transmute(*x)) }
            }
            #[inline(never)]
            pub fn greatest(x: &Array) -> $lane {
                unsafe { simd_reduce_max::<Vector, $lane>(transmute(*x)) }
            }
            #[inline(never)]
            pub fn bits_xor(x: &Array) -> $lane {
                unsafe { simd_reduce_xor::<Vector, $lane>(transmute(*x)) }
            }

            /// Lanes that are often the ends of the type and often the same in both vectors, since those are where
            /// a comparison goes wrong.
            fn lanes(random: &mut Random, like: Option<&Array>) -> Array {
                let mut lanes = [0; N];
                for lane in 0..N {
                    lanes[lane] = match random.next() % 8 {
                        0 => <$lane>::MIN,
                        1 => <$lane>::MAX,
                        2 => 0,
                        3 | 4 => match like {
                            Some(like) => like[lane],
                            None => 1,
                        },
                        _ => random.next() as $lane,
                    };
                }
                black_box(lanes)
            }

            fn check_mask(mask: &MaskArray, expected: impl Fn(usize) -> bool) {
                let mut bits: u64 = 0;
                let mut every = true;
                let mut some = false;
                for lane in 0..N {
                    let yes = expected(lane);
                    assert!(mask[lane] == if yes { -1 } else { 0 });
                    bits |= (yes as u64) << lane;
                    every &= yes;
                    some |= yes;
                }
                assert!(bitmask(mask) as u64 == bits);
                assert!(all(mask) == every);
                assert!(any(mask) == some);
            }

            pub fn check(random: &mut Random) {
                let x = lanes(random, None);
                let y = lanes(random, Some(&x));
                check_moves(random, &x, &y);

                check_mask(&eq(&x, &y), |lane| x[lane] == y[lane]);
                check_mask(&ne(&x, &y), |lane| x[lane] != y[lane]);
                check_mask(&lt(&x, &y), |lane| x[lane] < y[lane]);
                check_mask(&le(&x, &y), |lane| x[lane] <= y[lane]);
                check_mask(&gt(&x, &y), |lane| x[lane] > y[lane]);
                check_mask(&ge(&x, &y), |lane| x[lane] >= y[lane]);
                check_mask(&eq(&x, &x), |_| true);
                check_mask(&ne(&x, &x), |_| false);

                let (anded, ored, xored) = (and(&x, &y), or(&x, &y), xor(&x, &y));
                let (added, subbed, mulled) = (add(&x, &y), sub(&x, &y), mul(&x, &y));
                let mut by = [0; N];
                for lane in 0..N {
                    by[lane] = (y[lane] as u64 % <$lane>::BITS as u64) as $lane;
                }
                let by = black_box(by);
                let (left, right) = (shl(&x, &by), shr(&x, &by));
                let (casted, other) = (cast(&x), as_other(&x));
                for lane in 0..N {
                    assert!(anded[lane] == x[lane] & y[lane]);
                    assert!(ored[lane] == x[lane] | y[lane]);
                    assert!(xored[lane] == x[lane] ^ y[lane]);
                    assert!(added[lane] == x[lane].wrapping_add(y[lane]));
                    assert!(subbed[lane] == x[lane].wrapping_sub(y[lane]));
                    assert!(mulled[lane] == x[lane].wrapping_mul(y[lane]));
                    assert!(left[lane] == x[lane] << by[lane]);
                    assert!(right[lane] == x[lane] >> by[lane]);
                    assert!(casted[lane] == x[lane] as $other);
                    assert!(other[lane] == x[lane] as $other);
                }
                let (saturated_add, saturated_sub) = (sat_add(&x, &y), sat_sub(&x, &y));
                let mut by_three = [0; N];
                for lane in 0..N {
                    by_three[lane] = 3;
                }
                let by_three = black_box(by_three);
                let (quot, remainder) = (divided(&x, &by_three), remained(&x, &by_three));
                check_neg!($lane, x, N, negated);
                let mut folded: $lane = 0;
                let mut prod: $lane = 1;
                let mut low = x[0];
                let mut high = x[0];
                let mut xored: $lane = 0;
                for lane in 0..N {
                    assert!(saturated_add[lane] == x[lane].saturating_add(y[lane]));
                    assert!(saturated_sub[lane] == x[lane].saturating_sub(y[lane]));
                    assert!(quot[lane] == x[lane] / by_three[lane]);
                    assert!(remainder[lane] == x[lane] % by_three[lane]);
                    folded = folded.wrapping_add(x[lane]);
                    prod = prod.wrapping_mul(x[lane]);
                    if x[lane] < low {
                        low = x[lane];
                    }
                    if x[lane] > high {
                        high = x[lane];
                    }
                    xored ^= x[lane];
                }
                assert!(sum(&x) == folded);
                assert!(product(&x) == prod);
                assert!(least(&x) == low);
                assert!(greatest(&x) == high);
                assert!(bits_xor(&x) == xored);
            }
        }
    };
}

macro_rules! floats {
    ($name:ident, $lane:ty, $mask:ty, $count:literal) => {
        mod $name {
            use super::*;
            use std::intrinsics::simd::*;

            moves!($lane, $mask, $count);

            binary!(added, simd_add, Vector, Array, Vector, Array);
            binary!(subbed, simd_sub, Vector, Array, Vector, Array);
            binary!(mulled, simd_mul, Vector, Array, Vector, Array);
            binary!(divided, simd_div, Vector, Array, Vector, Array);
            binary!(eq, simd_eq, Vector, Array, MaskVector, MaskArray);
            binary!(lt, simd_lt, Vector, Array, MaskVector, MaskArray);
            binary!(least, simd_minimum_number_nsz, Vector, Array, Vector, Array);
            binary!(greatest, simd_maximum_number_nsz, Vector, Array, Vector, Array);
            unary!(negated, simd_neg, Vector, Array, Vector, Array);
            unary!(absd, simd_fabs, Vector, Array, Vector, Array);

            #[inline(never)]
            pub fn sum(x: &Array, start: $lane) -> $lane {
                unsafe { simd_reduce_add_ordered::<Vector, $lane>(transmute(*x), start) }
            }

            /// `minimumNumber`: a NaN loses, and equal values keep the second, including opposite zeros.
            fn minimum_number(x: $lane, y: $lane) -> $lane {
                if x.is_nan() {
                    y
                } else if y.is_nan() {
                    x
                } else if x < y {
                    x
                } else {
                    y
                }
            }
            fn maximum_number(x: $lane, y: $lane) -> $lane {
                if x.is_nan() {
                    y
                } else if y.is_nan() {
                    x
                } else if x < y {
                    y
                } else {
                    x
                }
            }

            pub fn check(random: &mut Random) {
                let mut x = [0.0; N];
                let mut y = [0.0; N];
                for lane in 0..N {
                    // Any bits, the ones of a NaN among them: a move must not change a bit, and arithmetic is
                    // compared with the scalar operator on the same bits.
                    x[lane] = <$lane>::from_bits(random.next() as _);
                    y[lane] = <$lane>::from_bits(random.next() as _);
                }
                let x = black_box(x);
                let y = black_box(y);
                check_moves(random, &x, &y);
                let (added, subbed, mulled, divided) = (added(&x, &y), subbed(&x, &y), mulled(&x, &y), divided(&x, &y));
                let (eqm, ltm) = (eq(&x, &y), lt(&x, &y));
                let (low, high) = (least(&x, &y), greatest(&x, &y));
                let (flipped, absd) = (negated(&x), absd(&x));
                let mut folded: $lane = 0.5;
                for lane in 0..N {
                    assert!(added[lane].to_bits() == (x[lane] + y[lane]).to_bits());
                    assert!(subbed[lane].to_bits() == (x[lane] - y[lane]).to_bits());
                    assert!(mulled[lane].to_bits() == (x[lane] * y[lane]).to_bits());
                    assert!(divided[lane].to_bits() == (x[lane] / y[lane]).to_bits());
                    assert!(eqm[lane] == if x[lane] == y[lane] { -1 } else { 0 });
                    assert!(ltm[lane] == if x[lane] < y[lane] { -1 } else { 0 });
                    assert!(low[lane].to_bits() == minimum_number(x[lane], y[lane]).to_bits());
                    assert!(high[lane].to_bits() == maximum_number(x[lane], y[lane]).to_bits());
                    assert!(flipped[lane].to_bits() == (-x[lane]).to_bits());
                    assert!(absd[lane].to_bits() == x[lane].abs().to_bits());
                    folded += x[lane];
                }
                // A NaN's payload and the sign of zero are not fixed across targets. The value is.
                let got = sum(&x, 0.5);
                if folded.is_nan() {
                    assert!(got.is_nan());
                } else {
                    assert!(got == folded);
                }
            }
        }
    };
}

impl Bits for u8 {}
impl Bits for i8 {}
impl Bits for u16 {}
impl Bits for i16 {}
impl Bits for u32 {}
impl Bits for i32 {}
impl Bits for u64 {}
impl Bits for i64 {}
impl Bits for usize {}

integers!(u8x16, u8, i8, 16, u16, i32);
integers!(i8x16, i8, i8, 16, u16, u64);
integers!(u8x8, u8, i8, 8, u8, i16);
integers!(u8x32, u8, i8, 32, u32, u16);
integers!(i8x64, i8, i8, 64, u64, i16);
integers!(u16x8, u16, i16, 8, u8, i8);
integers!(i16x8, i16, i16, 8, u8, u32);
integers!(u32x4, u32, i32, 4, u8, i64);
integers!(i32x4, i32, i32, 4, u8, u8);
integers!(i32x8, i32, i32, 8, u8, i64);
integers!(u64x2, u64, i64, 2, u8, i16);
integers!(i64x2, i64, i64, 2, u8, u32);
integers!(u64x4, u64, i64, 4, u8, u8);
integers!(usizex2, usize, isize, 2, u8, u32);
integers!(u32x2, u32, i32, 2, u8, u16);
integers!(u8x1, u8, i8, 1, u8, u64);
integers!(u8x2, u8, i8, 2, u8, i16);
integers!(i8x4, i8, i8, 4, u8, u16);
integers!(u16x2, u16, i16, 2, u8, u8);
floats!(f32x4, f32, i32, 4);
floats!(f64x2, f64, i64, 2);
floats!(f32x8, f32, i32, 8);

// Lane counts that are no power of two.
integers!(u8x3, u8, i8, 3, u8, i32);
integers!(i8x5, i8, i8, 5, u8, u64);
integers!(u8x6, u8, i8, 6, u8, i16);
integers!(i8x7, i8, i8, 7, u8, u16);
integers!(u8x12, u8, i8, 12, u16, i64);
integers!(i8x63, i8, i8, 63, u64, i16);
integers!(u16x3, u16, i16, 3, u8, i8);
integers!(i16x5, i16, i16, 5, u8, u32);
integers!(u32x3, u32, i32, 3, u8, i64);
integers!(i32x7, i32, i32, 7, u8, u8);
integers!(u64x3, u64, i64, 3, u8, i16);
integers!(i64x5, i64, i64, 5, u8, u32);
integers!(usizex3, usize, isize, 3, u8, u8);
integers!(u16x5, u16, i16, 5, u8, u64);
integers!(i64x3, i64, i64, 3, u8, u16);
floats!(f32x3, f32, i32, 3);
floats!(f64x3, f64, i64, 3);
floats!(f32x5, f32, i32, 5);
floats!(f64x7, f64, i64, 7);
floats!(f64x5, f64, i64, 5);

fn main() {
    let mut random = Random(0x9e37_79b9_7f4a_7c15);
    for _ in 0..200 {
        u8x16::check(&mut random);
        i8x16::check(&mut random);
        u8x8::check(&mut random);
        u8x32::check(&mut random);
        i8x64::check(&mut random);
        u16x8::check(&mut random);
        i16x8::check(&mut random);
        u32x4::check(&mut random);
        i32x4::check(&mut random);
        i32x8::check(&mut random);
        u64x2::check(&mut random);
        i64x2::check(&mut random);
        u64x4::check(&mut random);
        usizex2::check(&mut random);
        u32x2::check(&mut random);
        u8x1::check(&mut random);
        u8x2::check(&mut random);
        i8x4::check(&mut random);
        u16x2::check(&mut random);
        f32x4::check(&mut random);
        f64x2::check(&mut random);
        f32x8::check(&mut random);
        u8x3::check(&mut random);
        i8x5::check(&mut random);
        u8x6::check(&mut random);
        i8x7::check(&mut random);
        u8x12::check(&mut random);
        i8x63::check(&mut random);
        u16x3::check(&mut random);
        i16x5::check(&mut random);
        u32x3::check(&mut random);
        i32x7::check(&mut random);
        u64x3::check(&mut random);
        i64x5::check(&mut random);
        usizex3::check(&mut random);
        u16x5::check(&mut random);
        i64x3::check(&mut random);
        f32x3::check(&mut random);
        f64x3::check(&mut random);
        f32x5::check(&mut random);
        f64x7::check(&mut random);
        f64x5::check(&mut random);
    }
    println!("SIMD lanes ok");
}
