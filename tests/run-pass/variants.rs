// expect-exit: 0
// rustc-flags: -C panic=abort -C default-linker-libraries
// zjit: strict

#![no_std]
#![no_main]

use core::panic::PanicInfo;

unsafe extern "C" {
    fn abort() -> !;
}

// A check that panics is a failed test, not one that hangs.
#[panic_handler]
fn panic(_info: &PanicInfo) -> ! {
    unsafe { abort() }
}

// libcore is compiled to unwind, and on Linux its unwind tables name this function even where panics abort. `std`
// defines it; a `no_std` program that reaches libcore's panic functions has to.
#[unsafe(no_mangle)]
pub extern "C" fn rust_eh_personality() {}

// Enums whose tag holds the discriminant, and the ones that need no tag at all.

#[derive(Clone, Copy, PartialEq)]
enum Color {
    Red,
    Green,
    Blue,
}

#[derive(Clone, Copy)]
#[repr(u8)]
enum Level {
    Low = 1,
    Middle = 5,
    High = 200,
}

#[derive(Clone, Copy)]
#[repr(i16)]
enum Signed {
    Below = -300,
    Zero = 0,
    Above = 300,
}

// Without a `repr` the discriminant is an `isize`, which is too narrow for `Large` on a 32-bit target.
#[derive(Clone, Copy)]
#[repr(u64)]
enum Wide {
    Small = 1,
    Large = 0x1_0000_0000,
}

#[derive(Clone, Copy, PartialEq)]
struct Corner {
    x: i32,
    y: i32,
}

#[derive(PartialEq)]
enum Shape {
    Circle { radius: u32 },
    Rectangle(u32, u32),
    Dot,
    Segment(Corner, Corner),
}

// The tag is the first byte, as in C.
#[repr(u8)]
enum Packed {
    Byte(u8),
    Word(u32),
    Pair(u8, u16),
}

// Too large for registers: passed and returned in memory.
enum Big {
    Bytes([u8; 24]),
    Words([u64; 3]),
    Nothing,
}

enum Only {
    One(u32, u8),
}

enum Never {}

struct Painted {
    color: Color,
    shape: Shape,
}

#[inline(never)]
fn next(color: Color) -> Color {
    match color {
        Color::Red => Color::Green,
        Color::Green => Color::Blue,
        Color::Blue => Color::Red,
    }
}

#[inline(never)]
fn code(color: Color) -> u32 {
    color as u32
}

#[inline(never)]
fn level(number: u32) -> Level {
    if number < 10 {
        Level::Low
    } else if number < 100 {
        Level::Middle
    } else {
        Level::High
    }
}

#[inline(never)]
fn signed(number: i32) -> Signed {
    if number < 0 {
        Signed::Below
    } else if number == 0 {
        Signed::Zero
    } else {
        Signed::Above
    }
}

#[inline(never)]
fn wide(large: bool) -> Wide {
    if large { Wide::Large } else { Wide::Small }
}

#[inline(never)]
fn make(kind: u32, size: u32) -> Shape {
    match kind {
        0 => Shape::Circle { radius: size },
        1 => Shape::Rectangle(size, size + 1),
        2 => Shape::Segment(Corner { x: 0, y: 0 }, Corner { x: size as i32, y: -(size as i32) }),
        _ => Shape::Dot,
    }
}

#[inline(never)]
fn area(shape: &Shape) -> u32 {
    match shape {
        Shape::Circle { radius } => 3 * *radius * *radius,
        Shape::Rectangle(width, height) => *width * *height,
        Shape::Dot => 0,
        Shape::Segment(from, to) => ((to.x - from.x) - (to.y - from.y)) as u32,
    }
}

#[inline(never)]
fn grow(shape: &mut Shape) {
    match shape {
        Shape::Circle { radius } => *radius += 1,
        Shape::Rectangle(width, _) => *width *= 2,
        Shape::Dot => *shape = Shape::Circle { radius: 1 },
        Shape::Segment(_, to) => to.x += 10,
    }
}

#[inline(never)]
fn packed(kind: u32) -> Packed {
    match kind {
        0 => Packed::Byte(7),
        1 => Packed::Word(0x0102_0304),
        _ => Packed::Pair(9, 1000),
    }
}

#[inline(never)]
fn unpacked(value: Packed) -> u32 {
    match value {
        Packed::Byte(byte) => byte as u32,
        Packed::Word(word) => word,
        Packed::Pair(byte, half) => byte as u32 + half as u32,
    }
}

#[inline(never)]
fn big(kind: u32) -> Big {
    match kind {
        0 => Big::Bytes([3; 24]),
        1 => Big::Words([1, 2, 1 << 40]),
        _ => Big::Nothing,
    }
}

#[inline(never)]
fn weigh(value: Big) -> u64 {
    match value {
        Big::Bytes(bytes) => {
            let mut sum = 0;
            let mut index = 0;
            while index < bytes.len() {
                sum += bytes[index] as u64;
                index += 1;
            }
            sum
        }
        Big::Words(words) => words[0] + words[1] + (words[2] >> 40),
        Big::Nothing => 0,
    }
}

#[inline(never)]
fn only(value: Only) -> u32 {
    let Only::One(number, byte) = value;
    number + byte as u32
}

#[inline(never)]
fn certain(result: Result<u32, Never>) -> u32 {
    match result {
        Ok(number) => number,
        Err(never) => match never {},
    }
}

#[inline(never)]
fn count(colors: &[Color], wanted: Color) -> u32 {
    let mut found = 0;
    let mut index = 0;
    while index < colors.len() {
        if colors[index] == wanted {
            found += 1;
        }
        index += 1;
    }
    found
}

#[inline(never)]
fn repaint(painted: &mut Painted) {
    painted.color = next(painted.color);
    grow(&mut painted.shape);
}

#[unsafe(no_mangle)]
pub extern "C" fn main(one: i32, _arguments: *const *const u8) -> i32 {
    let one = one as u32;
    if code(next(Color::Red)) != 1 || code(next(next(Color::Green))) != 0 {
        return 1;
    }
    if level(one) as u8 != 1 || level(one + 50) as u8 != 5 || level(one + 500) as u8 != 200 {
        return 2;
    }
    if signed(-(one as i32)) as i16 != -300 || signed(0) as i32 != 0 || signed(one as i32) as i64 != 300 {
        return 3;
    }
    if wide(one == 1) as i64 != 0x1_0000_0000 || wide(one == 2) as u8 != 1 {
        return 4;
    }
    if area(&make(0, one + 1)) != 12 || area(&make(1, one + 2)) != 12 || area(&make(2, one + 3)) != 8 || area(&make(3, one)) != 0 {
        return 5;
    }
    let mut shape = make(3, one);
    grow(&mut shape);
    if shape != (Shape::Circle { radius: 1 }) {
        return 6;
    }
    grow(&mut shape);
    if area(&shape) != 12 || shape == Shape::Dot {
        return 7;
    }
    let mut segment = make(2, one);
    grow(&mut segment);
    if segment != Shape::Segment(Corner { x: 0, y: 0 }, Corner { x: 11, y: -1 }) {
        return 8;
    }
    if !matches!(make(1, one), Shape::Rectangle(1, 2)) || matches!(make(1, one), Shape::Rectangle(2, _)) {
        return 9;
    }
    if unpacked(packed(one - 1)) != 7 || unpacked(packed(one)) != 0x0102_0304 || unpacked(packed(one + 1)) != 1009 {
        return 10;
    }
    if weigh(big(one - 1)) != 72 || weigh(big(one)) != 4 || weigh(big(one + 1)) != 0 {
        return 11;
    }
    if only(Only::One(one + 40, 2)) != 43 {
        return 12;
    }
    if certain(Ok(one + 6)) != 7 {
        return 13;
    }
    let colors = [Color::Blue, next(Color::Green), Color::Red, next(Color::Blue)];
    if count(&colors, Color::Blue) != 2 || count(&colors, Color::Red) != 2 || count(&colors, Color::Green) != 0 {
        return 14;
    }
    let mut painted = Painted { color: Color::Blue, shape: make(1, one + 2) };
    repaint(&mut painted);
    if painted.color != Color::Red || area(&painted.shape) != 24 {
        return 15;
    }
    if core::mem::discriminant(&make(0, 1)) != core::mem::discriminant(&make(0, 2)) || core::mem::discriminant(&make(0, 1)) == core::mem::discriminant(&make(3, 1)) {
        return 16;
    }
    0
}
