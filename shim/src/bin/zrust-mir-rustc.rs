//! Private rustc entry point for one fixed MIR request. No filenames, flags
//! or environment updates are accepted over the session pipe.
#![feature(rustc_private)]

extern crate rustc_driver;
extern crate rustc_interface;
extern crate rustc_middle;

use rustc_driver::{Callbacks, Compilation};
use rustc_interface::interface::{Compiler, Config};
use rustc_middle::ty::TyCtxt;
use std::io::{self, Read, Write};
use std::path::PathBuf;
use std::process::ExitCode;

// A repeat loads the primed graph. No edit becomes a new incremental
// baseline. In particular a rejected edit can never supply queries.
struct Repeat {
    scratch: Option<PathBuf>,
    reuse_export: bool,
}

impl Callbacks for Repeat {
    fn config(&mut self, config: &mut Config) {
        rustc_driver::TimePassesCallbacks::default().config(config);
        config.override_queries = Some(|_, providers| {
            // Keep red/green validation. Skip promotion and serialization of
            // query results only for the generation we are discarding.
            providers.hooks.save_dep_graph = |_| {};
        });
    }

    fn after_analysis<'tcx>(&mut self, compiler: &Compiler, tcx: TyCtxt<'tcx>) -> Compilation {
        // Dropping the linker here is valid only for our synchronous
        // dump mode. A native backend would have outstanding jobs.
        if compiler.codegen_backend.name() != "zrust"
            || ["ZRUST_ZRMIR_ONLY", "ZRUST_RUN_MIR", "ZRUST_MIR_ROOT"]
                .iter()
                .any(|name| std::env::var_os(name).is_none_or(|v| v.is_empty()))
        {
            tcx.dcx().fatal("expected the ZRust MIR library backend");
        }
        let session = tcx.incr_comp_session.expect("resident incremental session");
        self.scratch = Some(session.new_session_directory.to_path_buf());
        // This callback runs after full_analysis and dep-info emission.
        // The parent verifies the new dep-info against the exact inputs
        // of a previous successful export before using its bytes.
        if !self.reuse_export {
            let metadata = rustc_interface::passes::finish_and_emit_metadata(tcx);
            if let Some(error) = tcx.dcx().has_errors_or_delayed_bugs() {
                error.raise_fatal();
            }
            // Keep metadata queries, monomorphization and all late diagnostics.
            let _linker = rustc_interface::Linker::codegen_and_build_linker(
                tcx,
                &*compiler.codegen_backend,
                metadata,
            );
        }
        tcx.report_unused_features();
        if let Some(error) = tcx.dcx().has_errors_or_delayed_bugs() {
            error.raise_fatal();
        }
        Compilation::Stop
    }
}

fn main() -> io::Result<ExitCode> {
    let mut args: Vec<_> = std::env::args().collect();
    let mut request = [0];
    let mut first = true;
    while io::stdin().read(&mut request)? == 1 {
        if request != [1] && (first || request != [2]) {
            return Ok(ExitCode::FAILURE);
        }
        let mut repeat = Repeat {
            scratch: None,
            reuse_export: request == [2],
        };
        let result = rustc_driver::catch_fatal_errors(|| {
            if first {
                rustc_driver::compiler_entrypoint(
                    &args,
                    &mut rustc_driver::TimePassesCallbacks::default(),
                )
            } else {
                rustc_driver::compiler_entrypoint(&args, &mut repeat)
            }
        });
        if result.is_err() {
            return Ok(ExitCode::FAILURE);
        }
        if first {
            // The pinned nightly diagnoses a missing or rejected dependency graph.
            args.push("-Zassert-incr-state=loaded".into());
            first = false;
        } else {
            // The pinned compiler names the working directory and lock
            // from the same session id. Never remove the primed directory.
            let scratch = repeat.scratch.ok_or(io::ErrorKind::InvalidData)?;
            let name = scratch
                .file_name()
                .and_then(|s| s.to_str())
                .and_then(|s| s.strip_suffix("-working"))
                .ok_or(io::ErrorKind::InvalidData)?;
            std::fs::remove_dir_all(&scratch)?;
            std::fs::remove_file(scratch.with_file_name(format!("{name}.lock")))?;
        }
        // The shim emits ASCII. Only acknowledge after late diagnostics,
        // compiler context destruction and incremental directory cleanup.
        let mut output = io::stdout().lock();
        output.write_all(&[0])?;
        output.flush()?;
    }
    Ok(ExitCode::SUCCESS)
}
