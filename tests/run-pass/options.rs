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

// Enums that keep the variant in the values a field cannot have.

use core::num::NonZero;

#[derive(Clone, Copy, PartialEq)]
enum Color {
    Red,
    Green,
    Blue,
}

// Three variants live in the values a `bool` cannot have.
#[derive(Clone, Copy, PartialEq)]
enum Token {
    Flag(bool),
    Open,
    Close,
    End,
}

enum List<'a> {
    Empty,
    Node(u32, &'a List<'a>),
}

#[derive(Clone, Copy)]
struct Named {
    id: u32,
    name: &'static str,
}

static SEVEN: u32 = 7;
static KNOWN: Option<&u32> = Some(&SEVEN);
static UNKNOWN: Option<&u32> = None;
static TOKENS: [Token; 4] = [Token::Open, Token::Flag(true), Token::Close, Token::End];

#[inline(never)]
fn first_even(values: &[u32]) -> Option<&u32> {
    let mut index = 0;
    while index < values.len() {
        if values[index] % 2 == 0 {
            return Some(&values[index]);
        }
        index += 1;
    }
    None
}

#[inline(never)]
fn divide(left: u32, right: u32) -> Option<u32> {
    if right == 0 { None } else { Some(left / right) }
}

#[inline(never)]
fn sum(left: Option<u32>, right: Option<u32>) -> Option<u32> {
    Some(left? + right?)
}

#[inline(never)]
fn or_zero(value: Option<u32>) -> u32 {
    if let Some(number) = value { number } else { 0 }
}

#[inline(never)]
fn answer(number: u32) -> Option<bool> {
    match number {
        0 => Some(false),
        1 => Some(true),
        _ => None,
    }
}

#[inline(never)]
fn nested(number: u32) -> Option<Option<bool>> {
    match number {
        0 => None,
        1 => Some(None),
        2 => Some(Some(false)),
        _ => Some(Some(true)),
    }
}

#[inline(never)]
fn rank(value: Option<Option<bool>>) -> u32 {
    match value {
        None => 10,
        Some(None) => 20,
        Some(Some(false)) => 30,
        Some(Some(true)) => 40,
    }
}

#[inline(never)]
fn letter(number: u32) -> Option<char> {
    if number < 26 { char::from_u32('a' as u32 + number) } else { None }
}

#[inline(never)]
fn color(number: u32) -> Option<Color> {
    match number {
        0 => Some(Color::Red),
        1 => Some(Color::Green),
        2 => Some(Color::Blue),
        _ => None,
    }
}

#[inline(never)]
fn token(number: u32) -> Token {
    match number {
        0 => Token::Flag(false),
        1 => Token::Flag(true),
        2 => Token::Open,
        3 => Token::Close,
        _ => Token::End,
    }
}

#[inline(never)]
fn depth(tokens: &[Token]) -> i32 {
    let mut depth = 0;
    let mut index = 0;
    while index < tokens.len() {
        match tokens[index] {
            Token::Flag(set) => depth += if set { 100 } else { 10 },
            Token::Open => depth += 1,
            Token::Close => depth -= 1,
            Token::End => return depth,
        }
        index += 1;
    }
    -1
}

#[inline(never)]
fn nonzero(number: u32) -> Option<NonZero<u32>> {
    NonZero::new(number)
}

#[inline(never)]
fn operation(double: bool) -> Option<fn(u32) -> u32> {
    fn twice(number: u32) -> u32 {
        number * 2
    }
    if double { Some(twice) } else { None }
}

#[inline(never)]
fn total(list: &List) -> u32 {
    match list {
        List::Empty => 0,
        List::Node(value, rest) => *value + total(rest),
    }
}

#[inline(never)]
fn parse(digit: u8) -> Result<u32, u8> {
    if digit >= b'0' && digit <= b'9' { Ok((digit - b'0') as u32) } else { Err(digit) }
}

#[inline(never)]
fn find<'a>(values: &'a [u32], wanted: u32) -> Result<&'a u32, ()> {
    let mut index = 0;
    while index < values.len() {
        if values[index] == wanted {
            return Ok(&values[index]);
        }
        index += 1;
    }
    Err(())
}

#[inline(never)]
fn bump(slot: Option<&mut u32>) -> bool {
    match slot {
        Some(number) => {
            *number += 1;
            true
        }
        None => false,
    }
}

#[inline(never)]
fn named(id: u32) -> Option<Named> {
    if id == 0 { None } else { Some(Named { id, name: "someone" }) }
}

#[inline(never)]
fn pair(number: u32) -> Option<(u32, u8)> {
    if number > 100 { None } else { Some((number, number as u8 + 1)) }
}

#[inline(never)]
fn taken(slot: &mut Option<u32>) -> Option<u32> {
    slot.take()
}

#[unsafe(no_mangle)]
pub extern "C" fn main(one: i32, _arguments: *const *const u8) -> i32 {
    let one = one as u32;
    let values = [one, one + 2, one + 5, one + 7];
    match first_even(&values) {
        Some(even) if *even == 6 => {}
        _ => return 1,
    }
    if first_even(&[one, one + 2]).is_some() || first_even(&[]).is_some() {
        return 2;
    }
    if divide(one + 20, 3) != Some(7) || divide(one, 0).is_some() || or_zero(divide(9, one)) != 9 || or_zero(divide(9, one - 1)) != 0 {
        return 3;
    }
    if sum(Some(one), Some(2)) != Some(3) || sum(None, Some(one)).is_some() || sum(Some(one), None).is_some() {
        return 4;
    }
    if answer(one - 1) != Some(false) || answer(one) != Some(true) || answer(one + 1) != None {
        return 5;
    }
    if rank(nested(one - 1)) != 10 || rank(nested(one)) != 20 || rank(nested(one + 1)) != 30 || rank(nested(one + 2)) != 40 {
        return 6;
    }
    if letter(one) != Some('b') || letter(one + 25).is_some() {
        return 7;
    }
    if color(one) != Some(Color::Green) || color(one + 1) != Some(Color::Blue) || color(one + 2).is_some() {
        return 8;
    }
    let tokens = [token(one + 1), token(one), token(one + 1), token(one - 1), token(one + 2), token(one + 3), token(one + 1)];
    if depth(&tokens) != 111 || depth(&[token(one + 1), token(one)]) != -1 || depth(&TOKENS) != 100 {
        return 9;
    }
    if token(one + 2) != Token::Close || token(one) != Token::Flag(true) || token(one) == Token::Flag(false) {
        return 10;
    }
    match nonzero(one + 4) {
        Some(number) if number.get() == 5 => {}
        _ => return 11,
    }
    if nonzero(one - 1).is_some() {
        return 12;
    }
    match operation(one == 1) {
        Some(function) if function(21) == 42 => {}
        _ => return 13,
    }
    if operation(one == 2).is_some() {
        return 14;
    }
    let last = List::Node(one + 2, &List::Empty);
    let middle = List::Node(one + 1, &last);
    if total(&List::Node(one, &middle)) != 6 || total(&List::Empty) != 0 {
        return 15;
    }
    if parse(b'7') != Ok(7) || parse(b'x') != Err(b'x') {
        return 16;
    }
    match find(&values, one + 5) {
        Ok(found) if core::ptr::eq(found, &values[2]) => {}
        _ => return 17,
    }
    if find(&values, 100).is_ok() {
        return 18;
    }
    let mut counter = one + 9;
    if !bump(Some(&mut counter)) || bump(None) || counter != 11 {
        return 19;
    }
    match named(one + 3) {
        Some(Named { id: 4, name }) if name.len() == 7 => {}
        _ => return 20,
    }
    if named(one - 1).is_some() {
        return 21;
    }
    if pair(one) != Some((1, 2)) || pair(one + 100).is_some() {
        return 22;
    }
    let mut slot = Some(one + 4);
    if taken(&mut slot) != Some(5) || slot.is_some() || taken(&mut slot).is_some() {
        return 23;
    }
    match (KNOWN, UNKNOWN) {
        (Some(seven), None) if *seven == 7 && core::ptr::eq(seven, &SEVEN) => {}
        _ => return 24,
    }
    0
}
