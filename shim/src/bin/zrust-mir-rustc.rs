//! Private rustc entry point for one fixed MIR request. No filenames, flags
//! or environment updates are accepted over the session pipe.
#![feature(rustc_private)]

extern crate rustc_codegen_ssa;
extern crate rustc_driver;
extern crate rustc_interface;
extern crate rustc_middle;
extern crate rustc_symbol_mangling;

use rustc_driver::{Callbacks, Compilation};
use rustc_interface::interface::{Compiler, Config};
use rustc_middle::ty::TyCtxt;
use std::io::{self, Read, Write};
use std::path::PathBuf;
use std::process::ExitCode;

// The snapshot and query graph always describe the first successful
// compilation. Rejected edits cannot supply facts for later requests.
#[derive(Default)]
struct Session {
    primed: bool,
    scratch: Option<PathBuf>,
    reuse_export: bool,
    checked_leaf: bool,
}

impl Callbacks for Session {
    fn config(&mut self, config: &mut Config) {
        rustc_driver::TimePassesCallbacks::default().config(config);
        if !self.primed {
            return;
        }
        config.override_queries = Some(|_, providers| {
            // Keep red/green validation. Skip promotion and serialization of
            // query results only for the generation we are discarding.
            providers.hooks.save_dep_graph = |_| {};
        });
    }

    fn after_analysis<'tcx>(&mut self, compiler: &Compiler, tcx: TyCtxt<'tcx>) -> Compilation {
        if !self.primed {
            return Compilation::Continue;
        }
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
            // Only the synchronous backend can certify that a fresh
            // export has no new mono edges. Keep metadata queries for
            // every other edit and acknowledge only after late errors.
            let backend = &*compiler.codegen_backend;
            rustc_symbol_mangling::test::dump_symbol_names_and_def_paths(tcx);
            if let Some(error) = tcx.dcx().has_errors_or_delayed_bugs() {
                error.raise_fatal();
            }
            let dump = backend.codegen_crate(tcx);
            self.checked_leaf = dump.downcast_ref::<&str>() == Some(&"zrust-checked-leaf");
            if !self.checked_leaf {
                let _metadata = rustc_interface::passes::finish_and_emit_metadata(tcx);
            }
            let _info = rustc_codegen_ssa::CrateInfo::new(tcx, backend.target_cpu(tcx.sess));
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
    let mut session = Session::default();
    while io::stdin().read(&mut request)? == 1 {
        if request != [1] && (!session.primed || request != [2]) {
            return Ok(ExitCode::FAILURE);
        }
        session.reuse_export = request == [2];
        session.checked_leaf = false;
        let result = rustc_driver::catch_fatal_errors(|| {
            rustc_driver::compiler_entrypoint(&args, &mut session)
        });
        if result.is_err() {
            return Ok(ExitCode::FAILURE);
        }
        if session.primed {
            discard(session.scratch.take().ok_or(io::ErrorKind::InvalidData)?)?;
        } else {
            args.push("-Zassert-incr-state=loaded".into());
            session.primed = true;
        }
        acknowledge(session.checked_leaf)?;
    }
    Ok(ExitCode::SUCCESS)
}

fn discard(scratch: PathBuf) -> io::Result<()> {
    // The pinned compiler names the working directory and lock
    // from the same session id. Never remove the primed directory.
    let name = scratch
        .file_name()
        .and_then(|s| s.to_str())
        .and_then(|s| s.strip_suffix("-working"))
        .ok_or(io::ErrorKind::InvalidData)?;
    std::fs::remove_dir_all(&scratch)?;
    std::fs::remove_file(scratch.with_file_name(format!("{name}.lock")))
}

// The shim emits ASCII. Only acknowledge after late diagnostics,
// compiler context destruction and incremental directory cleanup.
fn acknowledge(leaf: bool) -> io::Result<()> {
    let mut output = io::stdout().lock();
    output.write_all(if leaf { &[2, 0] } else { &[0] })?;
    output.flush()
}
