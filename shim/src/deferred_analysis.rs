//! Lets a debug library's metadata leave before every body is borrow-checked.
//!
//! rustc's `required_analysis` type-checks the crate and then loops over every body (`MIR_checking`): unsafety,
//! borrow checking, transmutes, liveness and the MIR that codegen will use. Cargo starts the crates above when the
//! metadata is there, so that loop is on the chain of frontends. Type checking still has to finish before the
//! metadata (`check_crate` freezes coroutine-closure bodies). The body loop does not: metadata encoding asks for the
//! MIR of what other crates can inline, and those bodies are checked then. The rest of the loop runs at the start of
//! `codegen_crate`, beside the crates above. An error in a body that metadata did not need appears after they have
//! started; Cargo still fails the build.
//!
//! A crate with an `#[expect]` keeps rustc's own order: the loop emits lints (`unused_variables`, `unused_mut`,
//! `unused_unsafe`), and rustc decides which expectations were fulfilled before `codegen_crate`. Deferred, a fulfilled
//! `#[expect(unused_variables)]` would be reported as unfulfilled.
//!
//! Off when `ZRUST_MIR_CHECK_AFTER_METADATA` is `0`/`off`/`false`, when `ZRUST_BACKEND` is not `zjit-debug`, when the
//! crate is not a strict-debug rlib, when the compilation does not generate code (`cargo check` has no `codegen_crate`
//! to finish the loop), or when `ZRUST_RUN_MIR` is set (the MIR runner dumps bodies and keeps rustc's own order).

use std::sync::atomic::{AtomicBool, Ordering};

use rustc_data_structures::sync::par_fns;
use rustc_hir::def_id::LOCAL_CRATE;
use rustc_interface::DEFAULT_QUERY_PROVIDERS;
use rustc_metadata::creader::CStore;
use rustc_middle::ty::{self, TyCtxt};
use rustc_middle::util::Providers;
use rustc_structures::CrateType;

/// `0`/`off`/`false`: rustc's own order (borrow check every body before the metadata). Unset is the deferred order.
const AFTER_METADATA_ENV: &str = "ZRUST_MIR_CHECK_AFTER_METADATA";

/// Set while this compilation skipped the body loop in `required_analysis`, so `codegen_crate` still runs it.
static PENDING: AtomicBool = AtomicBool::new(false);

pub fn provide(providers: &mut Providers) {
    // Only replace rustc's provider when this compilation can defer. A dump-only MIR run
    // (`ZRUST_RUN_MIR`) and any other backend keep rustc's own `required_analysis`.
    if after_metadata_enabled()
        && std::env::var("ZRUST_BACKEND").is_ok_and(|value| value == "zjit-debug")
        && std::env::var_os("ZRUST_RUN_MIR").is_none()
    {
        providers.queries.required_analysis = required_analysis;
    }
}

fn after_metadata_enabled() -> bool {
    match std::env::var(AFTER_METADATA_ENV) {
        Ok(value) if matches!(value.as_str(), "0" | "off" | "false") => false,
        _ => true,
    }
}

fn should_defer(tcx: TyCtxt<'_>) -> bool {
    after_metadata_enabled()
        && crate::backend::zjit_debug(tcx.sess)
        && tcx.sess.opts.output_types.should_codegen()
        && tcx.crate_types().iter().all(|kind| *kind == CrateType::Rlib)
}

fn required_analysis(tcx: TyCtxt<'_>, (): ()) {
    if !should_defer(tcx) {
        (DEFAULT_QUERY_PROVIDERS.queries.required_analysis)(tcx, ());
        return;
    }
    analysis_before_bodies(tcx);
    if tcx.lint_expectations(()).is_empty() {
        PENDING.store(true, Ordering::Relaxed);
    } else {
        check_bodies(tcx);
    }
}

/// rustc's `required_analysis` up to freezing the definitions, without the loop over bodies.
fn analysis_before_bodies(tcx: TyCtxt<'_>) {
    if tcx.sess.opts.unstable_opts.input_stats {
        rustc_passes::input_stats::print_hir_stats(tcx);
    }
    tcx.ensure_done().hir_crate_items(());
    tcx.untracked().definitions.write().commit_end_of_determinism();
    rustc_passes::delegation::check_glob_and_list_delegations_target_expr(tcx);

    let sess = tcx.sess;
    sess.time("misc_checking_1", || {
        par_fns(&mut [
            &mut || {
                sess.time("looking_for_entry_point", || tcx.ensure_ok().entry_fn(()));
                sess.time("check_externally_implementable_items", || {
                    tcx.ensure_ok().check_externally_implementable_items(())
                });
                sess.time("looking_for_derive_registrar", || tcx.ensure_ok().proc_macro_decls_static(()));
                CStore::from_tcx(tcx).report_unused_deps(tcx);
            },
            &mut || {
                tcx.ensure_ok().exportable_items(LOCAL_CRATE);
                tcx.ensure_ok().stable_order_of_exportable_impls(LOCAL_CRATE);
                tcx.par_hir_for_each_module(|module| {
                    tcx.ensure_ok().check_mod_attrs(module);
                    tcx.ensure_ok().check_mod_unstable_api_usage(module);
                });
            },
        ]);
    });

    sess.time("emit_ast_lowering_delayed_lints", || {
        rustc_interface::passes::emit_delayed_lints(tcx);
    });

    rustc_hir_analysis::check_crate(tcx);
    // Freeze definitions as we don't add new ones at this point.
    // We need to wait until now since we synthesize a by-move body
    // for all coroutine-closures.
    tcx.untracked().definitions.freeze();
}

/// The loop `required_analysis` skipped, if this compilation skipped it.
pub fn finish(tcx: TyCtxt<'_>) {
    if !PENDING.swap(false, Ordering::Relaxed) {
        return;
    }
    check_bodies(tcx);
    // As after rustc's own loop: a body with an error must not reach collection and codegen.
    if let Some(guar) = tcx.sess.dcx().has_errors_excluding_lint_errors() {
        guar.raise_fatal();
    }
}

/// The end of rustc's `required_analysis`: `MIR_checking` over every body, plus the layout of coroutines and the
/// layout and ABI tests.
fn check_bodies(tcx: TyCtxt<'_>) {
    tcx.sess.time("MIR_checking", || {
        tcx.par_hir_body_owners(|def_id| {
            let not_typeck_child = !tcx.is_typeck_child(def_id.to_def_id());
            if not_typeck_child {
                tcx.ensure_ok().check_unsafety(def_id);
            }
            if tcx.is_trivial_const(def_id) {
                return;
            }
            if not_typeck_child {
                tcx.ensure_ok().mir_borrowck(def_id);
                tcx.ensure_ok().check_transmutes(def_id);
                if !tcx.sess.opts.unstable_opts.offload.is_empty() {
                    tcx.ensure_ok().check_offloads(def_id);
                }
            }
            tcx.ensure_ok().has_ffi_unwind_calls(def_id);
            tcx.ensure_ok().check_liveness(def_id);

            if tcx.sess.opts.output_types.should_codegen() || tcx.hir_body_const_context(def_id).is_some() {
                tcx.ensure_ok().mir_drops_elaborated_and_const_checked(def_id);
            }
            if tcx.is_coroutine(def_id.to_def_id()) && (!tcx.is_async_drop_in_place_coroutine(def_id.to_def_id())) {
                tcx.ensure_ok().layout_of(
                    ty::TypingEnv::codegen(tcx, def_id.to_def_id())
                        .as_query_input(tcx.type_of(def_id).instantiate_identity().skip_norm_wip()),
                );
            }
        });
    });
    tcx.sess.time("layout_testing", || rustc_passes::layout_test::test_layout(tcx));
    tcx.sess.time("abi_testing", || rustc_passes::abi_test::test_abi(tcx));
}
