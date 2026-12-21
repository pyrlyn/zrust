//! The rustc codegen backend of ZRust: the only Rust code in the project.
//!
//! It stays thin on purpose. rustc loads this dylib through `-Zcodegen-backend`;
//! real code generation happens in the Zig `zrust-codegen` process.

#![feature(rustc_private)]

extern crate rustc_abi;
extern crate rustc_ast;
extern crate rustc_attr_ir;
extern crate rustc_codegen_ssa;
extern crate rustc_data_structures;
// Not used by name, but the dylib must link against rustc's own driver library
// to resolve compiler symbols once rustc loads it.
extern crate rustc_driver;
extern crate rustc_errors;
extern crate rustc_fs_util;
extern crate rustc_incremental;
extern crate rustc_hir;
extern crate rustc_interface;
extern crate rustc_lint_defs;
extern crate rustc_metadata;
extern crate rustc_middle;
extern crate rustc_public;
extern crate rustc_public_bridge;
extern crate rustc_serialize;
extern crate rustc_session;
extern crate rustc_span;
extern crate rustc_structures;
extern crate rustc_symbol_mangling;
extern crate rustc_target;
extern crate rustc_type_ir;
extern crate serde;
extern crate serde_json;
extern crate smallvec;

mod backend;
mod binary;
mod collect_ahead;
mod deferred_names;
mod early_metadata;
mod encode;
mod interface_digest;
mod interface_hash;
mod stale_objects;
mod zrmir;

use rustc_codegen_ssa::traits::CodegenBackend;

/// The symbol rustc looks up after loading a `-Zcodegen-backend` dylib.
#[unsafe(no_mangle)]
pub fn __rustc_codegen_backend() -> Box<dyn CodegenBackend> {
    Box::new(backend::ZrustBackend)
}
