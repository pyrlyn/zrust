// expect-stdout: -1 1 18446744073709551617 -170141183460469231731687303715884105728
// expect-stdout: Discriminant(-1) Discriminant(18446744073709551617)
// expect-stdout: Discriminant(340282366920938463463374607431768211455) Discriminant(5)
// expect-stdout: wide discriminants ok
// zjit: strict

use std::hint::black_box;
use std::mem::{Discriminant, discriminant};

// `Low` and `High` differ only above the 64 bits a register holds.
#[repr(i128)]
#[derive(Clone, Copy)]
enum Signed {
    Negative = -1,
    Low = 1,
    High = (1 << 64) + 1,
    Min = i128::MIN,
}

#[repr(u128)]
enum Carrying {
    Max(u8) = u128::MAX,
    Same { word: u64 } = 1 << 127,
    Empty = 0,
}

#[repr(u128)]
enum Alone {
    Only = 5,
}

#[inline(never)]
fn of<T>(value: &T) -> Discriminant<T> {
    discriminant(black_box(value))
}

#[inline(never)]
fn narrowed(value: Signed) -> (i64, u8) {
    (value as i64, value as u8)
}

fn main() {
    let all = black_box([Signed::Negative, Signed::Low, Signed::High, Signed::Min]);
    println!("{} {} {} {}", all[0] as i128, all[1] as i128, all[2] as i128, all[3] as i128);
    println!("{:?} {:?}", of(&Signed::Negative), of(&Signed::High));
    println!("{:?} {:?}", of(&Carrying::Max(3)), of(&Alone::Only));

    assert!(of(&Signed::Low) != of(&Signed::High));
    assert!(of(&Signed::Low) == of(&Signed::Low));
    for (i, x) in all.iter().enumerate() {
        for (j, y) in all.iter().enumerate() {
            assert!((of(x) == of(y)) == (i == j));
        }
    }
    assert!(narrowed(Signed::High) == (1, 1) && narrowed(Signed::Negative) == (-1, 255));

    assert!(of(&Carrying::Max(1)) == of(&Carrying::Max(2)));
    assert!(of(&Carrying::Same { word: 0 }) != of(&Carrying::Empty));
    match black_box(Carrying::Same { word: 7 }) {
        Carrying::Same { word } => assert_eq!(word, 7),
        Carrying::Max(byte) => panic!("{}", byte),
        Carrying::Empty => unreachable!(),
    }
    println!("wide discriminants ok");
}
