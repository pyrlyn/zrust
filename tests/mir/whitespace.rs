// Independent stock oracle, linked against Cargo's unmodified parser library.
use std::io::{self, Write};

fn main() {
    let mut answers = ('\0'..=char::MAX).map(|c| u8::from(parser::is_rust_whitespace(c)));
    let first = answers.next().unwrap();
    eprintln!("stock first_result value={first}");
    let bytes: Vec<_> = std::iter::once(first).chain(answers).collect();
    io::stdout().write_all(&bytes).unwrap();
}
