//! Private rustc entry point for one fixed MIR request. No filenames, flags
//! or environment updates are accepted over the session pipe.
#![feature(rustc_private)]

extern crate rustc_driver;

use std::io::{self, Read, Write};
use std::process::ExitCode;

fn main() -> io::Result<ExitCode> {
    let mut args: Vec<_> = std::env::args().collect();
    let mut request = [0];
    let mut first = true;
    while io::stdin().read(&mut request)? == 1 {
        if request != [1] {
            return Ok(ExitCode::FAILURE);
        }
        let result = rustc_driver::catch_fatal_errors(|| {
            rustc_driver::compiler_entrypoint(&args, &mut rustc_driver::TimePassesCallbacks::default())
        });
        if result.is_err() {
            return Ok(ExitCode::FAILURE);
        }
        if first {
            // The pinned nightly diagnoses a missing or rejected dependency graph.
            args.push("-Zassert-incr-state=loaded".into());
            first = false;
        }
        // The shim emits ASCII. Only acknowledge after late diagnostics,
        // incremental finalization and destruction of the compiler context.
        let mut output = io::stdout().lock();
        output.write_all(&[0])?;
        output.flush()?;
    }
    Ok(ExitCode::SUCCESS)
}
