// expect-stdout: line_tables::leaf +19:17
// expect-stdout: line_tables::middle::<core::option::Option<u8>> +37:22
// expect-stdout: line_tables::outer +45:22
// expect-stdout: <line_tables::shapes::Square>::frames +8:30
// expect-stdout: line_tables::main::{closure#0} +51:52
// expect-stdout: line_tables::main +52:18
// expect-stdout: middle Some(7)
// expect-stdout: outer
// expect-stdout: square 4
// rustc-flags: -g
// zjit: strict

// Line tables: a backtrace finds the line of every call it passes through in the debug info, also of a call that
// is inlined, which has no frame of its own.

use std::backtrace::Backtrace;

/// The line the others are counted from: the lines in front of the program are not a part of what it does.
const FIRST: u32 = line!();

mod shapes {
    pub struct Square(pub u32);

    impl Square {
        #[inline(never)]
        pub fn frames(&self) -> Vec<String> {
            let mut frames = super::outer();
            frames.push(format!("square {}", self.0));
            frames
        }
    }
}

/// The frames of this file in a backtrace taken here, innermost first: the function, and the line and the column the
/// frame is at.
#[inline(never)]
fn leaf() -> Vec<String> {
    let trace = Backtrace::force_capture().to_string();
    let mut frames = Vec::new();
    let mut function = "";
    for line in trace.lines() {
        let line = line.trim();
        if let Some((_, place)) = line.rsplit_once("line_tables.rs:") {
            let (row, column) = place.split_once(':').unwrap();
            let row = row.parse::<u32>().unwrap() - FIRST;
            frames.push(format!("{function} +{row}:{column}"));
        } else if let Some((_, name)) = line.split_once(": ") {
            function = name;
        }
    }
    frames
}

#[inline(always)]
fn middle<T: std::fmt::Debug>(value: T) -> Vec<String> {
    let mut frames = leaf();
    frames.push(format!("middle {value:?}"));
    frames
}

// Every function does something with what its callee returns: a call a function ends with may leave no frame.
#[inline(never)]
fn outer() -> Vec<String> {
    let mut frames = middle(Some(7u8));
    frames.push(String::from("outer"));
    frames
}

fn main() {
    let closure = |square: &shapes::Square| square.frames();
    let frames = closure(&shapes::Square(4));
    for frame in frames {
        println!("{frame}");
    }
}
