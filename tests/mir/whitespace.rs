// The stock oracle always calls the public function from Cargo's selected library.
#[cfg(parser)]
use parser::is_rust_whitespace as predicate;
use std::io::{self, Write};
#[cfg(stdx)]
use stdx::char_has_case as predicate;
#[cfg(t63_probe)]
use t63_probe::keep as predicate;

fn main() {
    // Invoked separately, outside both measured commands, to check short-circuiting.
    #[cfg(stdx)]
    if std::env::args().nth(1).as_deref() == Some("--lower-count") {
        println!("{}", ('\0'..=char::MAX).filter(|c| c.is_lowercase()).count());
        return;
    }
    let mut answers = ('\0'..=char::MAX).map(|c| u8::from(predicate(c)));
    let first = answers.next().unwrap();
    eprintln!("stock first_result value={first}");
    let bytes: Vec<_> = std::iter::once(first).chain(answers).collect();
    io::stdout().write_all(&bytes).unwrap();
}
