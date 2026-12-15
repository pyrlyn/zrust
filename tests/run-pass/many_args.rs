// expect-stdout: many args 3
// zjit: strict

// Signatures and calls past 16 registers' worth of arguments, all of which go on the stack beyond the first eight of
// each class: rust-analyzer's `gen_lsp_types` has constructors of up to 36 `Option` fields.
use std::hint::black_box;

#[derive(Debug, Default, PartialEq)]
pub struct Caps {
    a: Option<bool>, b: Option<u8>, c: Option<String>, d: Option<u32>, e: Option<i64>, f: Option<f32>,
    g: Option<f64>, h: Option<Vec<u16>>, i: Option<char>, j: Option<bool>, k: Option<&'static str>, l: Option<u16>,
    m: Option<i8>, n: Option<(u8, u16)>, o: Option<u64>, p: Option<bool>, q: Option<u32>, r: Option<String>,
}

impl Caps {
    #[allow(clippy::too_many_arguments)]
    #[inline(never)]
    pub fn new(
        a: Option<bool>, b: Option<u8>, c: Option<String>, d: Option<u32>, e: Option<i64>, f: Option<f32>,
        g: Option<f64>, h: Option<Vec<u16>>, i: Option<char>, j: Option<bool>, k: Option<&'static str>, l: Option<u16>,
        m: Option<i8>, n: Option<(u8, u16)>, o: Option<u64>, p: Option<bool>, q: Option<u32>, r: Option<String>,
    ) -> Self {
        Self { a, b, c, d, e, f, g, h, i, j, k, l, m, n, o, p, q, r }
    }
}

/// Twenty scalars of both classes and several widths: every narrow one past x7/d7 is packed on Apple's AArch64.
#[allow(clippy::too_many_arguments)]
#[inline(never)]
fn mixed(
    a: u64, b: i8, c: f64, d: u16, e: i32, f: f32, g: u64, h: bool, i: f64, j: i64,
    k: u8, l: f32, m: i16, n: f64, o: u32, p: f32, q: u64, r: i8, s: f64, t: u16,
) -> f64 {
    let ints = [a as i64, b as i64, d as i64, e as i64, g as i64, h as i64, j, k as i64, m as i64, o as i64, q as i64, r as i64, t as i64];
    let floats = [c, f as f64, i, l as f64, n, p as f64, s];
    let mut total = 0.0;
    for (index, x) in ints.iter().enumerate() {
        total += (*x as f64) * (index as f64 + 1.0);
    }
    for (index, x) in floats.iter().enumerate() {
        total += x * (index as f64 + 101.0);
    }
    total
}

#[unsafe(no_mangle)]
pub extern "C" fn c_wide(
    a: i64, b: i64, c: i64, d: i64, e: i64, f: i64, g: i64, h: i64, i: i64, j: i64,
    k: i32, l: u8, m: i16, n: u32, o: i64, p: u16, q: i8, r: u64, s: i32, t: i64,
) -> i64 {
    [a, b, c, d, e, f, g, h, i, j, k as i64, l as i64, m as i64, n as i64, o, p as i64, q as i64, r as i64, s as i64, t]
        .iter()
        .enumerate()
        .map(|(index, x)| x.wrapping_mul(index as i64 * 2 + 1))
        .fold(0i64, i64::wrapping_add)
}

type Wide = extern "C" fn(i64, i64, i64, i64, i64, i64, i64, i64, i64, i64, i32, u8, i16, u32, i64, u16, i8, u64, i32, i64) -> i64;

fn main() {
    let caps = Caps::new(
        black_box(Some(true)), Some(7), Some("c".to_string()), None, Some(-5), Some(1.5), Some(2.25), Some(vec![1, 2, 3]),
        Some('ж'), Some(false), Some("k"), Some(12), Some(-13), Some((14, 1500)), Some(u64::MAX - 15), None, Some(17),
        Some("r".repeat(3)),
    );
    let same = Caps::new(
        Some(true), Some(7), Some("c".into()), None, Some(-5), Some(1.5), Some(2.25), Some(vec![1, 2, 3]), Some('ж'),
        Some(false), Some("k"), Some(12), Some(-13), Some((14, 1500)), Some(u64::MAX - 15), None, Some(17), Some("rrr".into()),
    );
    assert_eq!(caps, same);
    assert_eq!(format!("{caps:?}").len(), format!("{same:?}").len());
    let defaults = Caps::new(None, None, None, None, None, None, None, None, None, None, None, None, None, None, None, None, None, None);
    assert_eq!(defaults, Caps::default());

    let got = mixed(
        black_box(1), -2, 3.5, 40_000, -5, 6.25, 1 << 40, true, -9.5, -10, 255, 12.5, -13, 14.75, 4_000_000_000,
        -16.5, 17, -128, 19.125, 65_535,
    );
    let want = {
        let ints = [1i64, -2, 40_000, -5, 1 << 40, 1, -10, 255, -13, 4_000_000_000, 17, -128, 65_535];
        let floats = [3.5, 6.25, -9.5, 12.5, 14.75, -16.5, 19.125];
        ints.iter().enumerate().map(|(i, x)| *x as f64 * (i as f64 + 1.0)).sum::<f64>()
            + floats.iter().enumerate().map(|(i, x)| x * (i as f64 + 101.0)).sum::<f64>()
    };
    assert_eq!(got, want);

    let args = (1, -2, 3, i64::MAX, 5, -6, 7, 8, 9, 10, -11, 200, -300, 4_000_000_000, 15, 60_000, -17, u64::MAX, -19, 20);
    let direct = c_wide(args.0, args.1, args.2, args.3, args.4, args.5, args.6, args.7, args.8, args.9, args.10, args.11, args.12, args.13, args.14, args.15, args.16, args.17, args.18, args.19);
    let pointer: Wide = black_box(c_wide);
    let indirect = pointer(args.0, args.1, args.2, args.3, args.4, args.5, args.6, args.7, args.8, args.9, args.10, args.11, args.12, args.13, args.14, args.15, args.16, args.17, args.18, args.19);
    assert_eq!(direct, indirect);
    println!("many args {}", [caps == same, got == want, direct == indirect].iter().filter(|x| **x).count());
}
