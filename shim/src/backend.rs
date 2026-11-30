use std::any::Any;
use std::ffi::OsStr;
use std::fs::File;
use std::io::{BufWriter, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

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

use crate::{binary, encode, zrmir};

/// Path of the `zrust-codegen` executable; the `zrust` driver sets it.
const CODEGEN_ENV: &str = "ZRUST_CODEGEN";
/// When set, the ZRMIR files outlive the compilation.
const KEEP_ENV: &str = "ZRUST_KEEP_ZRMIR";
/// When set, the ZRMIR files are all the compilation produces: no code is generated and nothing is linked.
const ZRMIR_ONLY_ENV: &str = "ZRUST_ZRMIR_ONLY";
/// The codegen unit of the atomic helpers `zrust-codegen --helpers` writes (`src/codegen/atomics.zig`).
const HELPERS_UNIT: &str = "zrust_atomics";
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

        // Every unit is named before any is encoded, so that `zrust-codegen` can compile the first while the shim
        // encodes the next. rustc decides whether this crate is the one to route the allocator's calls, and names the
        // module as its own code generators do.
        let allocator = allocator_kind_for_codegen(tcx).map(|kind| {
            let name = CodegenUnitNameBuilder::new(tcx).build_cgu_name(LOCAL_CRATE, &["crate"], Some("allocator"));
            (name.to_string(), kind)
        });
        let unit = |name: String, kind: ModuleKind| Unit {
            zrmir: outputs.temp_path_ext_for_cgu("zrmir", &name),
            object: outputs.temp_path_for_cgu(OutputType::Object, &name),
            name,
            kind,
        };
        let mut units: Vec<Unit> =
            codegen_units.iter().map(|cgu| unit(cgu.name().to_string(), ModuleKind::Regular)).collect();
        if let Some((name, _)) = &allocator {
            units.push(unit(name.clone(), ModuleKind::Allocator));
        }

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
        let objects = units.iter().map(|unit| &unit.object);
        // The helpers the atomics of what zjit compiles call, if any unit has one: one more object of the crate.
        let helpers = outputs.temp_path_for_cgu(OutputType::Object, HELPERS_UNIT);
        // A file left by an earlier build of the crate would otherwise be taken for one of this build.
        let _ = std::fs::remove_file(&helpers);
        // One `run` for the whole crate: rustc_public's handles are only valid inside it.
        let encode_all = |each: &mut dyn FnMut(usize, zrmir::Module)| {
            let encoded = rustc_public::rustc_internal::run(tcx, || {
                let mut cache = encode::CrateCache::default();
                for (index, cgu) in codegen_units.iter().enumerate() {
                    each(index, encode::encode_cgu(tcx, cgu, cpu.clone(), &mut cache));
                }
                if let Some((name, kind)) = &allocator {
                    let methods = allocator_shim_contents(tcx, *kind);
                    each(codegen_units.len(), encode::encode_allocator(tcx, name.clone(), cpu.clone(), &methods, &mut cache));
                }
            });
            encoded.unwrap_or_else(|error| tcx.dcx().fatal(format!("zrust: {error}")))
        };

        let failure = if keep {
            // A dump: a JSON file per unit, for people and `zrust-codegen --check` to read.
            encode_all(&mut |index, module| {
                let zrmir = &units[index].zrmir;
                if let Err(error) = write_module(zrmir, &module) {
                    tcx.dcx().fatal(format!("zrust: cannot write {}: {error}", zrmir.display()));
                }
            });
            if zrmir_only {
                run_codegen(&codegen, |command| command.arg("--threads").arg(&count).arg("--check").arg("--in").args(zrmirs))
                    .err()
                    .map(|output| format!("zrust: {} rejected the ZRMIR{output}", codegen.display()))
            } else {
                run_codegen(&codegen, |command| {
                    command.arg("--threads").arg(&count).arg("--in").args(zrmirs).arg("--out").args(objects).arg("--helpers").arg(&helpers)
                })
                .err()
                .map(|output| format!("zrust: {} could not compile the crate{output}", codegen.display()))
            }
        } else {
            // A build: the binary form over a pipe, each unit as soon as it is encoded. Nothing but the objects goes
            // to disk; the `--in` names only label the units in what `zrust-codegen` reports.
            stream_codegen(&codegen, &count, &helpers, zrmirs, objects, |send| {
                encode_all(&mut |_, module| {
                    let bytes = binary::to_vec(&module)
                        .unwrap_or_else(|error| tcx.dcx().fatal(format!("zrust: cannot encode ZRMIR: {error}")));
                    send(&bytes);
                })
            })
            .err()
            .map(|output| format!("zrust: {} could not compile the crate{output}", codegen.display()))
        };
        drop(threads);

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
        if helpers.exists() {
            compiled.modules.push(CompiledModule {
                name: HELPERS_UNIT.to_owned(),
                kind: ModuleKind::Regular,
                object: Some(helpers),
                global_asm_object: None,
                dwarf_object: None,
                bytecode: None,
                assembly: None,
                llvm_ir: None,
            });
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

/// Runs `zrust-codegen --stdin` and hands it each module `encode` sends, as soon as it is sent: its length (8 bytes,
/// little-endian), then the module. On failure, returns what it has to say, as `run_codegen` does. A process that
/// stops reading (it crashed) breaks the pipe: the rest is not sent, and its standard error says why.
fn stream_codegen<'a>(
    codegen: &OsStr,
    threads: &str,
    helpers: &Path,
    zrmirs: impl Iterator<Item = &'a PathBuf>,
    objects: impl Iterator<Item = &'a PathBuf>,
    encode: impl FnOnce(&mut dyn FnMut(&[u8])),
) -> Result<(), String> {
    let mut command = Command::new(codegen);
    command.arg("--threads").arg(threads).arg("--stdin").arg("--in").args(zrmirs).arg("--out").args(objects);
    command.arg("--helpers").arg(helpers);
    command.stdin(Stdio::piped()).stdout(Stdio::null()).stderr(Stdio::piped());
    let mut child = command.spawn().map_err(|error| format!(": it cannot be run: {error}"))?;
    // rustc dies of SIGPIPE (`-Z on-broken-pipe=kill`); a code generator that exits early must instead be a write
    // error here, and its exit status and standard error the diagnostic.
    let _pipe = IgnoreSigpipe::new();
    let mut stderr = child.stderr.take().expect("a piped standard error");
    // Drained all along: a process that fills the pipe would otherwise stop, and with it the reading of its input.
    let reports = std::thread::spawn(move || {
        let mut text = Vec::new();
        let _ = stderr.read_to_end(&mut text);
        text
    });
    {
        let mut stdin = BufWriter::new(child.stdin.take().expect("a piped standard input"));
        let mut broken = false;
        encode(&mut |module: &[u8]| {
            if broken {
                return;
            }
            let len = (module.len() as u64).to_le_bytes();
            broken = stdin.write_all(&len).and_then(|()| stdin.write_all(module)).is_err();
        });
        // A failure here is the process gone, which its status says.
        let _ = stdin.flush();
    }
    let status = child.wait().map_err(|error| format!(": it cannot be waited for: {error}"))?;
    let reports = reports.join().unwrap_or_default();
    if status.success() {
        if !reports.is_empty() {
            eprint!("{}", String::from_utf8_lossy(&reports));
        }
        Ok(())
    } else {
        Err(format!(" ({status}):\n{}", String::from_utf8_lossy(&reports).trim_end()))
    }
}

/// SIGPIPE ignored for as long as it lives, then what it was before.
struct IgnoreSigpipe {
    previous: usize,
}

/// The number of SIGPIPE, the same on every Unix zrust targets, and `SIG_IGN`.
const SIGPIPE: i32 = 13;
const SIG_IGN: usize = 1;

unsafe extern "C" {
    fn signal(signum: i32, handler: usize) -> usize;
}

impl IgnoreSigpipe {
    fn new() -> Self {
        // SAFETY: `signal` with `SIG_IGN` installs no code; the previous disposition comes back on drop.
        IgnoreSigpipe { previous: unsafe { signal(SIGPIPE, SIG_IGN) } }
    }
}

impl Drop for IgnoreSigpipe {
    fn drop(&mut self) {
        // SAFETY: as in `new`; `previous` is what `signal` returned.
        unsafe { signal(SIGPIPE, self.previous) };
    }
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
