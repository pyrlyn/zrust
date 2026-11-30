// expect-stdout: frame_lines::leaf +8
// expect-stdout: frame_lines::outer +24
// expect-stdout: frame_lines::main +30
// expect-stdout: outer
// rustc-flags: -g
// zjit: strict

// Line tables of zjit: a backtrace finds the line of every frame of this file in the debug info. zjit's line tables
// have no columns, so only the lines are compared.

use std::backtrace::Backtrace;

/// The line the others are counted from: the lines in front of the program are not a part of what it does.
const FIRST: u32 = line!();

/// The frames of this file in a backtrace taken here, innermost first: the function and the line the frame is at.
#[inline(never)]
fn leaf() -> Vec<String> {
    let mut frames = Vec::new();
    let mut function = "";
    // The backtrace is taken on a line of its own, which the first frame is at.
    let trace = Backtrace::force_capture().to_string();
    for line in trace.lines() {
        let line = line.trim();
        if let Some((_, place)) = line.rsplit_once("frame_lines.rs:") {
            let row = place.split(':').next().unwrap().parse::<u32>().unwrap() - FIRST;
            frames.push(format!("{function} +{row}"));
        } else if let Some((_, name)) = line.split_once(": ") {
            function = name;
        }
    }
    frames
}

// Every function does something with what its callee returns: a call a function ends with may leave no frame.
#[inline(never)]
fn outer() -> Vec<String> {
    let mut frames = leaf();
    frames.push(String::from("outer"));
    frames
}

fn main() {
    let frames = outer();
    for frame in frames {
        println!("{frame}");
    }
}
