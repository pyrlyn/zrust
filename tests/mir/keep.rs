// Mirror the whitespace filter in analysis-stats without pulling its String and iterator machinery into MIR.
pub fn keep(c: char) -> bool {
    !parser::is_rust_whitespace(c)
}
