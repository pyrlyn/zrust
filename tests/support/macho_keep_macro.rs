// A real proc macro: rustc generates the linker-kept registration static itself.
extern crate proc_macro;
use proc_macro::TokenStream;

#[proc_macro]
pub fn identity(input: TokenStream) -> TokenStream { input }
