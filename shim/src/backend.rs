use std::any::Any;
use std::ffi::OsStr;
use std::fs::File;
use std::io::{BufWriter, Write};
use std::path::{Path, PathBuf};
use std::process::Command;

use rustc_codegen_ssa::back::archive::ArArchiveBuilderBuilder;
use rustc_codegen_ssa::back::link::link_binary;
use rustc_codegen_ssa::base::{allocator_kind_for_codegen, allocator_shim_contents};
use rustc_codegen_ssa::target_features::internal_target_features;
use rustc_codegen_ssa::traits::CodegenBackend;
use rustc_codegen_ssa::{CompiledModule, CompiledModules, CrateInfo, ModuleKind, TargetConfig};
use rustc_data_structures::jobserver::{self, Acquired};
use rustc_metadata::EncodedMetadata;
use rustc_middle::dep_graph::WorkProductMap;
use rustc_middle::mono::{CodegenUnitNameBuilder, MonoItemPartitions};
use rustc_middle::ty::TyCtxt;
use rustc_session::config::OutputFilenames;
use rustc_session::output::OutputType;
use rustc_session::{EarlySession, IncrCompSession, Session};
use rustc_span::def_id::LOCAL_CRATE;
use smallvec::{SmallVec, smallvec};

use crate::{encode, zrmir};

/// Path of the `zrust-codegen` executable; the `zrust` driver sets it.
const CODEGEN_ENV: &str = "ZRUST_CODEGEN";
/// When set, the ZRMIR files outlive the compilation.
const KEEP_ENV: &str = "ZRUST_KEEP_ZRMIR";
/// When set, the ZRMIR files are all the compilation produces: no code is generated and nothing is linked.
const ZRMIR_ONLY_ENV: &str = "ZRUST_ZRMIR_ONLY";
/// When set, the number of threads `zrust-codegen` gets, instead of what the jobserver lets the crate have.
const THREADS_ENV: &str = "ZRUST_CODEGEN_THREADS";

pub struct ZrustBackend;

impl CodegenBackend for ZrustBackend {
    fn name(&self) -> &'static str {
        "zrust"
    }

    fn target_config(&self, sess: &EarlySession) -> TargetConfig {
        // Which features the target CPU implies is LLVM's knowledge, and LLVM lives in
        // `zrust-codegen`. Until the shim can ask it, report only what the target's ABI mandates
        // (plus `-Ctarget-feature`): rustc rejects a backend that lacks those, and under-reporting
        // the rest only hides `cfg(target_feature)` fast paths.
        let abi_required = sess.target.abi_required_features().required;
        let internal_target_features = internal_target_features(
            sess,
            |feature| -> SmallVec<[&str; 1]> { smallvec![feature] },
            |feature| {
                abi_required.contains(&feature)
                    // rustc's ABI constraints name only `neon` on hard-float AArch64, but LLVM
                    // always pairs it with `fp-armv8`, and the prebuilt std records `fp-armv8` as
                    // enabled. Crates that disagree on it get an ABI-mismatch warning per dependency.
                    || (feature == "fp-armv8" && abi_required.contains(&"neon"))
            },
        );

        TargetConfig {
            internal_target_features,
            // The code generator refuses the `f16b` format and has never compiled an operation on the others.
            has_reliable_f16: false,
            has_reliable_f16_math: false,
            has_reliable_f16b: false,
            has_reliable_f128: false,
            has_reliable_f128_math: false,
        }
    }

    fn target_cpu(&self, sess: &Session) -> String {
        match sess.opts.cg.target_cpu {
            Some(ref name) => name,
            None => sess.target.cpu.as_ref(),
        }
        .to_owned()
    }

    fn codegen_crate<'tcx>(&self, tcx: TyCtxt<'tcx>) -> Box<dyn Any> {
        // rustc's own target-feature bookkeeping accepts the flag (see `target_config`), but the features never reach
        // LLVM, so code compiled as if they were on would run without them.
        if !tcx.sess.opts.cg.target_feature.is_empty() {
            tcx.dcx().fatal("zrust: `-C target-feature` is not supported yet");
        }

        let MonoItemPartitions { codegen_units, .. } = tcx.collect_and_partition_mono_items(());
        let outputs = tcx.output_filenames(());
        let cpu = self.target_cpu(tcx.sess);

        // One `run` for the whole crate: rustc_public's handles are only valid inside it.
        let encoded = rustc_public::rustc_internal::run(tcx, || {
            let mut cache = encode::CrateCache::default();
            let mut units = Vec::with_capacity(codegen_units.len() + 1);
            let mut add = |name: String, kind: ModuleKind, module: zrmir::Module| {
                let zrmir = outputs.temp_path_ext_for_cgu("zrmir", &name);
                if let Err(error) = write_module(&zrmir, &module) {
                    tcx.dcx().fatal(format!("zrust: cannot write {}: {error}", zrmir.display()));
                }
                let object = outputs.temp_path_for_cgu(OutputType::Object, &name);
                units.push(Unit { name, kind, zrmir, object });
            };
            for cgu in codegen_units {
                add(cgu.name().to_string(), ModuleKind::Regular, encode::encode_cgu(tcx, cgu, cpu.clone(), &mut cache));
            }
            // rustc decides whether this crate is the one to route the allocator's calls, and names the module as its
            // own code generators do.
            if let Some(kind) = allocator_kind_for_codegen(tcx) {
                let name = CodegenUnitNameBuilder::new(tcx).build_cgu_name(LOCAL_CRATE, &["crate"], Some("allocator"));
                let methods = allocator_shim_contents(tcx, kind);
                let module = encode::encode_allocator(tcx, name.to_string(), cpu.clone(), &methods, &mut cache);
                add(name.to_string(), ModuleKind::Allocator, module);
            }
            units
        });
        let units = encoded.unwrap_or_else(|error| tcx.dcx().fatal(format!("zrust: {error}")));

        let zrmir_only = is_set(ZRMIR_ONLY_ENV);
        let keep = zrmir_only || is_set(KEEP_ENV);
        let Some(codegen) = std::env::var_os(CODEGEN_ENV) else {
            tcx.dcx().fatal(format!("zrust: {CODEGEN_ENV} is not set; run rustc through the `zrust` driver"))
        };

        // One process for the whole crate: it compiles the modules in parallel and reports on each of them, on as
        // many threads as the jobserver has tokens for. The tokens go back when `threads` is dropped, after it exits.
        let threads = codegen_threads(tcx.sess, units.len()).unwrap_or_else(|error| tcx.dcx().fatal(error));
        let count = threads.count.to_string();
        let zrmirs = units.iter().map(|unit| &unit.zrmir);
        let failure = if zrmir_only {
            run_codegen(&codegen, |command| command.arg("--threads").arg(&count).arg("--check").arg("--in").args(zrmirs))
                .err()
                .map(|output| format!("zrust: {} rejected the ZRMIR{output}", codegen.display()))
        } else {
            let objects = units.iter().map(|unit| &unit.object);
            run_codegen(&codegen, |command| {
                command.arg("--threads").arg(&count).arg("--in").args(zrmirs).arg("--out").args(objects)
            })
            .err()
            .map(|output| format!("zrust: {} could not compile the crate{output}", codegen.display()))
        };
        drop(threads);

        if !keep {
            for unit in &units {
                // A leftover file is harmless, and a failure to remove it is not worth a diagnostic.
                let _ = std::fs::remove_file(&unit.zrmir);
            }
        }
        if let Some(failure) = failure {
            let mut error = tcx.dcx().struct_fatal(failure);
            if !keep {
                error.note(format!("set {KEEP_ENV}=1 to keep the ZRMIR of the build"));
            }
            error.emit()
        }

        if zrmir_only {
            // Dumping ZRMIR was the point of this run, so it succeeds, but says that it produced nothing else.
            let mut warning = tcx.dcx().struct_warn("zrust: only ZRMIR was asked for, nothing is compiled or linked");
            for unit in &units {
                warning.note(format!("wrote {}", unit.zrmir.display()));
            }
            warning.emit();
            return Box::new(CompiledModules { modules: Vec::new(), allocator_module: None });
        }

        let mut compiled = CompiledModules { modules: Vec::with_capacity(units.len()), allocator_module: None };
        for unit in units {
            let module = CompiledModule {
                name: unit.name,
                kind: unit.kind,
                object: Some(unit.object),
                global_asm_object: None,
                dwarf_object: None,
                bytecode: None,
                assembly: None,
                llvm_ir: None,
            };
            match unit.kind {
                ModuleKind::Regular => compiled.modules.push(module),
                ModuleKind::Allocator => compiled.allocator_module = Some(module),
            }
        }
        Box::new(compiled)
    }

    fn join_codegen(
        &self,
        ongoing_codegen: Box<dyn Any>,
        _sess: &Session,
        _incr_comp_session: Option<&IncrCompSession>,
        _outputs: &OutputFilenames,
        _crate_info: &CrateInfo,
    ) -> (CompiledModules, WorkProductMap) {
        let compiled = ongoing_codegen.downcast::<CompiledModules>().expect("the value `codegen_crate` returned");
        (*compiled, WorkProductMap::default())
    }

    fn link(
        &self,
        sess: &Session,
        compiled_modules: CompiledModules,
        crate_info: CrateInfo,
        metadata: EncodedMetadata,
        outputs: &OutputFilenames,
    ) {
        // A ZRMIR dump has no objects, and linking nothing would leave an empty library or a failed link behind.
        if is_set(ZRMIR_ONLY_ENV) {
            return;
        }
        link_binary(sess, &ArArchiveBuilderBuilder, compiled_modules, crate_info, metadata, outputs, self.name());
    }
}

/// One codegen unit on its way through `zrust-codegen`.
struct Unit {
    name: String,
    kind: ModuleKind,
    zrmir: PathBuf,
    object: PathBuf,
}

/// The threads `zrust-codegen` may run, and the jobserver tokens that pay for all of them but the first.
struct Threads {
    count: usize,
    /// Released when dropped.
    _tokens: Vec<Acquired>,
}

/// How many threads `zrust-codegen` gets: one for the token this rustc holds anyway, and one for each token the
/// jobserver has free right now, up to the number of units and to `--jobs` (all the cores by default). Under Cargo the
/// jobserver is Cargo's, so the crates built at the same time share the cores instead of each taking all of them; a
/// rustc run on its own owns a jobserver with a token per core. Tokens freed while the crate compiles are not picked
/// up: the count is fixed when `zrust-codegen` starts.
fn codegen_threads(sess: &Session, units: usize) -> Result<Threads, String> {
    if let Some(value) = std::env::var_os(THREADS_ENV).filter(|value| !value.is_empty()) {
        let count = value.to_str().and_then(|text| text.parse::<usize>().ok()).filter(|&count| count > 0);
        let Some(count) = count else {
            return Err(format!("zrust: {THREADS_ENV} is `{}`; set it to a count of at least 1", value.display()));
        };
        return Ok(Threads { count, _tokens: Vec::new() });
    }
    // `--jobs 1` asks for one thread, and leaves rustc without a jobserver to ask.
    let backend = sess.opts.jobs.backend;
    if !backend.is_parallel() {
        return Ok(Threads { count: 1, _tokens: Vec::new() });
    }
    let wanted = units.min(backend.limit().get()).saturating_sub(1);
    let client = jobserver::client();
    let mut tokens = Vec::with_capacity(wanted);
    while tokens.len() < wanted {
        match client.try_acquire() {
            Ok(Some(token)) => tokens.push(token),
            Ok(None) => break,
            // A jobserver of inherited pipes cannot be asked without blocking (Cargo's on macOS). It says how many
            // tokens it has, which another process may take first, so `acquire` may wait for the next to come back.
            Err(error) if error.kind() == std::io::ErrorKind::Unsupported => {
                let free = client.available().unwrap_or(0).min(wanted - tokens.len());
                tokens.extend((0..free).map_while(|_| client.acquire().ok()));
                break;
            }
            // Fewer threads are a slower build, not a wrong one.
            Err(_) => break,
        }
    }
    Ok(Threads { count: 1 + tokens.len(), _tokens: tokens })
}

fn is_set(variable: &str) -> bool {
    std::env::var_os(variable).is_some_and(|value| !value.is_empty())
}

fn write_module(path: &Path, module: &zrmir::Module) -> std::io::Result<()> {
    let mut file = BufWriter::new(File::create(path)?);
    serde_json::to_writer(&mut file, module)?;
    file.flush()
}

/// Runs `zrust-codegen`. On failure, returns what it has to say, ready to follow the caller's own sentence.
fn run_codegen(codegen: &OsStr, arguments: impl FnOnce(&mut Command) -> &mut Command) -> Result<(), String> {
    let mut command = Command::new(codegen);
    match arguments(&mut command).output() {
        Ok(output) if output.status.success() => {
            // What it reports of a unit it compiled, such as `ZRUST_ZJIT_VERBOSE` asks for, goes on to the user.
            if !output.stderr.is_empty() {
                eprint!("{}", String::from_utf8_lossy(&output.stderr));
            }
            Ok(())
        }
        Ok(output) => Err(format!(" ({}):\n{}", output.status, String::from_utf8_lossy(&output.stderr).trim_end())),
        Err(error) => Err(format!(": it cannot be run: {error}")),
    }
}
