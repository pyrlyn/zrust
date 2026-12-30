use std::any::Any;
use std::collections::HashSet;
use std::ffi::{OsStr, OsString};
use std::fs::File;
use std::hash::{DefaultHasher, Hash, Hasher};
use std::io::{BufWriter, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, ExitStatus, Stdio};

use rustc_codegen_ssa::assert_module_sources::CguReuse;
use rustc_codegen_ssa::back::archive::ArArchiveBuilderBuilder;
use rustc_codegen_ssa::back::link::link_binary;
use rustc_codegen_ssa::base::{allocator_kind_for_codegen, allocator_shim_contents, determine_cgu_reuse};
use rustc_codegen_ssa::target_features::internal_target_features;
use rustc_codegen_ssa::traits::CodegenBackend;
use rustc_codegen_ssa::{CompiledModule, CompiledModules, CrateInfo, ModuleKind, TargetConfig};
use rustc_data_structures::jobserver::{self, Acquired};
use rustc_data_structures::sync::{IntoDynSyncSend, par_map};
use rustc_middle::ty::print::with_no_visible_paths;
use rustc_metadata::EncodedMetadata;
use rustc_middle::dep_graph::{WorkProductId, WorkProductMap};
use rustc_middle::mono::{CodegenUnit, CodegenUnitNameBuilder, MonoItemPartitions};
use rustc_middle::ty::TyCtxt;
use rustc_middle::util::Providers;
use rustc_session::config::{
    CFGuard, CFProtection, FunctionReturn, InstrumentMcount, Lto, OptLevel, OutputFilenames, PatchableFunctionEntry,
};
use rustc_session::output::OutputType;
use rustc_session::{EarlySession, IncrCompSession, Session};
use rustc_span::def_id::LOCAL_CRATE;
use rustc_structures::CrateType;
use rustc_target::spec::StackProtector;
use smallvec::{SmallVec, smallvec};

use crate::{binary, collect_ahead, deferred_analysis, deferred_names, early_metadata, encode, stale_objects, zrmir};

/// Path of the `zrust-codegen` executable; the `zrust` driver sets it.
const CODEGEN_ENV: &str = "ZRUST_CODEGEN";
/// When set, the ZRMIR files outlive the compilation.
const KEEP_ENV: &str = "ZRUST_KEEP_ZRMIR";
/// When set, the ZRMIR files are all the compilation produces: no code is generated and nothing is linked.
const ZRMIR_ONLY_ENV: &str = "ZRUST_ZRMIR_ONLY";
/// The codegen unit of the atomic helpers `zrust-codegen --helpers` writes (`src/codegen/atomics.zig`).
const HELPERS_UNIT: &str = "zrust_atomics";
/// Cargo sets it for every rustc it runs to compile a crate, to the crate's name.
const CARGO_CRATE_ENV: &str = "CARGO_CRATE_NAME";
/// When set, the number of threads `zrust-codegen` gets, instead of what the jobserver lets the crate have.
const THREADS_ENV: &str = "ZRUST_CODEGEN_THREADS";
/// `1`: every compilation says on stderr how many of its codegen units came out of rustc's incremental cache, and
/// `zrust-codegen` how many objects came out of its object cache. Any other value that is not empty is a file to append
/// those lines to instead: Cargo replays the stderr of a crate it does not rebuild, a file only gets fresh lines.
const CACHE_VERBOSE_ENV: &str = "ZRUST_CACHE_VERBOSE";
/// How the line `zrust-codegen` prints for `ZRUST_CACHE_VERBOSE` starts.
const CODEGEN_CACHE_LINE: &str = "zrust-codegen: object cache:";
/// The key of an object file among the files of a work product, as rustc's own code generators save it.
const OBJECT_WORK_PRODUCT: &str = "o";
/// The library with the LLVM half of `zrust-codegen`, without the platform's prefix and suffix, and the directory it
/// is installed in, beside the one of `zrust-codegen` (`build.zig`).
const CODEGEN_LLVM_LIBRARY: &str = "zrust_codegen_llvm";
const CODEGEN_LLVM_DIR: &str = "lib";
/// The file the `zrust` driver wants the crate's size in: it decides from it whether rustc compiles the crate
/// incrementally the next time (`src/incremental.zig`).
const SIZE_FILE_ENV: &str = "ZRUST_CRATE_SIZE_FILE";
/// What one body of the crate (a function, a closure, a constant) adds to the crate's size, in the unit of rustc's
/// size estimate of a codegen unit. The estimate counts the code that is generated; type checking and borrow checking
/// a body are in no estimate, and they are most of what a crate with much code of its own and little generated code
/// costs to compile again (docs/perf/2026-12-incremental-choice.md).
const BODY_SIZE: usize = 100;
/// The code generator `zrust-codegen` is asked for; part of what made an object file (`backend_identity`).
const BACKEND_ENV: &str = "ZRUST_BACKEND";
/// Strict debug includes helper objects, so the code generator must see the full mode.
const DEBUG_BACKEND: &str = "zjit-debug";
/// The file in an incremental session directory that says which ZRust made its work products.
const IDENTITY_FILE: &str = "zrust-backend-identity";
/// How rustc is told which code generator to load; the `zrust` driver passes the shim's path with it.
const CODEGEN_BACKEND_FLAG: &str = "-Zcodegen-backend=";

pub struct ZrustBackend;

impl CodegenBackend for ZrustBackend {
    fn name(&self) -> &'static str {
        "zrust"
    }

    fn provide(&self, providers: &mut Providers) {
        collect_ahead::provide(providers);
        deferred_analysis::provide(providers);
        early_metadata::provide(providers);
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
        // Bodies that metadata did not need: rustc's `required_analysis` would have checked them before the metadata
        // (`deferred_analysis.rs`).
        deferred_analysis::finish(tcx);
        // rustc's own target-feature bookkeeping accepts the flag (see `target_config`), but the features never reach
        // LLVM, so code compiled as if they were on would run without them.
        if !tcx.sess.opts.cg.target_feature.is_empty() {
            tcx.dcx().fatal("zrust: `-C target-feature` is not supported yet");
        }
        // rustc's LLVM backend looks up the processor it runs on. To LLVM itself `native` is no processor: it says so
        // and compiles for the plainest one.
        if tcx.sess.opts.cg.target_cpu.as_deref() == Some("native") {
            tcx.dcx().fatal("zrust: `-C target-cpu=native` is not supported yet: name the processor instead");
        }
        if let Some(option) = dropped_option(tcx.sess) {
            tcx.dcx().fatal(format!(
                "zrust: `{option}` is not supported yet: the code would be compiled without what it asks for"
            ));
        }
        if let Some(lto) = upstream_lto(tcx.sess, tcx.crate_types()) {
            tcx.dcx().fatal(format!(
                "zrust: `-C lto={lto}` is not supported: the link would leave out the code of every other crate, std \
                 included, which LTO is meant to have brought in, and ZRust runs no LTO; build with `-C lto=off` \
                 (Cargo: `lto = false`)"
            ));
        }
        if zjit_debug(tcx.sess) && tcx.sess.opts.optimize != OptLevel::No {
            // The opt level of a debug crate is the project's own choice (rust-analyzer's dev profile optimizes eight
            // of its dependencies), so it is said, not hidden, that zjit compiles it as it compiles every debug crate.
            // Straight to the standard error, as Cargo passes it on: a dependency's `--cap-lints allow` silences
            // every warning of rustc's own.
            let name = tcx.crate_name(LOCAL_CRATE);
            // A build script is always `build_script_build`: the package says whose it is.
            let package = std::env::var("CARGO_PKG_NAME")
                .ok()
                .filter(|package| package.replace('-', "_") != name.as_str())
                .map(|package| format!(" of package `{package}`"))
                .unwrap_or_default();
            eprintln!(
                "warning: zrust: `{name}`{package} asks for `-C opt-level={}`; under {BACKEND_ENV}={DEBUG_BACKEND} zjit \
                 compiles it unoptimized",
                opt_level_name(tcx.sess.opts.optimize)
            );
        }
        if is_set(ZRMIR_ONLY_ENV) && is_set("ZRUST_RUN_MIR") {
            // Stay inside the dump-only link guard. No object paths, helpers or codegen subprocess.
            let start = std::time::Instant::now();
            let [unit] = tcx.collect_and_partition_mono_items(()).codegen_units else {
                tcx.dcx()
                    .fatal("zrust-run-mir needs exactly one codegen unit");
            };
            // The runner knows which symbol its private stream carries: process::exit for
            // a binary, or the requested function for a library without a main entry.
            let root = std::env::var_os("ZRUST_MIR_ROOT");
            let native = std::env::var_os("ZRUST_MIR_NATIVE");
            let (module, symbol, imports) = rustc_public::rustc_internal::run(tcx, || {
                let cpu = self.target_cpu(tcx.sess);
                if let Some(root) = &root {
                    if tcx.crate_types() != [CrateType::Rlib] {
                        tcx.dcx()
                            .fatal("zrust-run-mir: a library root requires --crate-type=lib");
                    }
                    let root = root
                        .to_str()
                        .unwrap_or_else(|| tcx.dcx().fatal("zrust-run-mir: invalid library root"));
                    let native = native.as_ref().map(|name| {
                        name.to_str().unwrap_or_else(|| {
                            tcx.dcx().fatal("zrust-run-mir: invalid native import")
                        })
                    });
                    encode::for_library_runner(tcx, unit, cpu, root, native)
                } else {
                    if native.is_some() {
                        tcx.dcx()
                            .fatal("zrust-run-mir: native imports require a library root");
                    }
                    let (module, symbol) = encode::for_runner(tcx, unit, cpu);
                    (module, symbol, Vec::new())
                }
            })
            .unwrap_or_else(|error| tcx.dcx().fatal(format!("zrust-run-mir: {error}")));
            let (bytes, _) = to_bytes(tcx, module);
            let elapsed = start.elapsed().as_nanos().to_le_bytes();
            let symbol = symbol.unwrap_or(u32::MAX).to_le_bytes();
            let mut out = std::io::stdout().lock();
            if root.is_some() {
                // Cargo relays rustc stdout as UTF-8 lines. Keep the private binary envelope
                // intact across that boundary, including embedded NULs.
                let mut out = BufWriter::new(out);
                for import in imports {
                    let path = match import.artifact {
                        Some(path) => {
                            // Cargo may replace a dependency between the root compile and binding.
                            let hash = std::fs::File::open(&path)
                                .and_then(|file| {
                                    rustc_span::SourceFileHash::new(
                                        rustc_span::SourceFileHashAlgorithm::Blake3,
                                        file,
                                    )
                                })
                                .unwrap_or_else(|error| {
                                    tcx.dcx().fatal(format!(
                                        "zrust-run-mir: {}: {error}",
                                        path.display()
                                    ))
                                });
                            let name = encode::hex(path.as_os_str().as_encoded_bytes());
                            let native_link = has_untracked_native_link(tcx);
                            let digest = encode::hex(hash.hash_bytes());
                            format!("{name} {digest} {}", u8::from(native_link))
                        }
                        None => "-".to_owned(),
                    };
                    writeln!(out, "zrust-import {} {} {path}", import.slot, import.symbol)
                        .unwrap_or_else(|error| tcx.dcx().fatal(format!("zrust-run-mir: {error}")));
                }
                writeln!(
                    out,
                    "zrust-mir {}{}{}",
                    encode::hex(&elapsed),
                    encode::hex(&symbol),
                    encode::hex(&bytes)
                )
                .and_then(|_| out.flush())
            } else {
                out.write_all(&elapsed)
                    .and_then(|_| out.write_all(&symbol))
                    .and_then(|_| out.write_all(&bytes))
            }
            .unwrap_or_else(|error| tcx.dcx().fatal(format!("zrust-run-mir: {error}")));
            return dump_only();
        }
        let backend = codegen_backend(tcx.sess);

        let MonoItemPartitions { codegen_units, .. } = tcx.collect_and_partition_mono_items(());
        early_metadata::write_list(tcx);
        record_size(tcx, codegen_units);
        let outputs = tcx.output_filenames(());
        let cpu = self.target_cpu(tcx.sess);
        let zrmir_only = is_set(ZRMIR_ONLY_ENV);
        let identity = tcx.dep_graph.is_fully_enabled().then(|| backend_identity(backend));
        // Under `-C incremental` rustc can tell which units nothing they are made of has changed in since the last
        // compilation: their object files are taken from its incremental directory, and neither encoded nor compiled.
        // rustc does not know what ZRust made those objects with, so they are only taken from a session that recorded
        // the same ZRust and code generator as this one. A ZRMIR dump wants every unit, so it asks for none.
        let same_backend = identity.as_deref().is_some_and(|identity| previous_identity(tcx).as_deref() == Some(identity));
        let reuse: Vec<CguReuse> = if zrmir_only || !same_backend {
            vec![CguReuse::No; codegen_units.len()]
        } else {
            // A unit's task reads `codegen_unit`, which rustc cannot run again from its dependency node alone (the
            // key is a name): left for the check below to settle, it would count as changed in every unit as soon as
            // the partitioning differs anywhere, and no unit would be reused. Asked for here, each is settled on its
            // own, as rustc's own backends do.
            for cgu in codegen_units {
                tcx.ensure_ok().codegen_unit(cgu.name());
            }
            codegen_units.iter().map(|cgu| determine_cgu_reuse(tcx, cgu)).collect()
        };
        // The dependency graph only sees the queries a unit's own encoding runs: what one unit put in a cache shared
        // with the next would be a dependency of the second that rustc never hears of, and an edit of it would leave
        // the second unit's stale object in use. Incremental compilations therefore give every unit a cache of its own.
        let tracked = tcx.dep_graph.is_fully_enabled();

        // rustc decides whether this crate is the one to route the allocator's calls, and names the module as its
        // own code generators do.
        let allocator = allocator_kind_for_codegen(tcx).map(|kind| {
            let name = CodegenUnitNameBuilder::new(tcx).build_cgu_name(LOCAL_CRATE, &["crate"], Some("allocator"));
            (name.to_string(), kind)
        });
        let unit = |name: String, kind: ModuleKind, fresh: bool| Unit {
            zrmir: fresh.then(|| outputs.temp_path_ext_for_cgu("zrmir", &name)),
            object: outputs.temp_path_for_cgu(OutputType::Object, &name),
            name,
            kind,
        };
        // Every unit is named, and every unchanged one reused, before any is encoded, so that `zrust-codegen` can
        // compile the first unit to encode while the shim encodes the next.
        let mut units: Vec<Unit> = Vec::with_capacity(codegen_units.len() + 1);
        // The units to encode: `(cgu_index, unit_index, tracking)`, in the order they are encoded and streamed.
        let mut fresh_units: Vec<(usize, usize, Tracking)> = Vec::with_capacity(codegen_units.len());
        for (index, (cgu, reuse)) in codegen_units.iter().zip(&reuse).enumerate() {
            let name = cgu.name().to_string();
            let tracking = match reuse {
                CguReuse::No => Some(Tracking::Task),
                // `PreLto` is rustc's word for an unchanged unit whose object LTO may still have changed: every optimized
                // crate of more than one unit, which rustc's own backend runs its local ThinLTO on. ZRust runs none, so
                // the object is made of the unit alone and is as good as one without LTO.
                CguReuse::PostLto | CguReuse::PreLto => match reuse_object(tcx, cgu, &outputs.temp_path_for_cgu(OutputType::Object, &name)) {
                    Ok(()) => None,
                    // The unit is already marked unchanged, so it is encoded again outside of any task.
                    Err(error) => {
                        tcx.dcx().warn(format!("zrust: cannot reuse the object of `{name}`, compiling it again: {error}"));
                        Some(Tracking::Ignored)
                    }
                },
            };
            let unit_index = units.len();
            if let Some(tracking) = tracking {
                fresh_units.push((index, unit_index, tracking));
            }
            units.push(unit(name, ModuleKind::Regular, tracking.is_some()));
        }
        let allocator_unit = if let Some((name, _)) = &allocator {
            let unit_index = units.len();
            units.push(unit(name.clone(), ModuleKind::Allocator, true));
            Some(unit_index)
        } else {
            None
        };
        let reused = codegen_units.len() - fresh_units.len();
        report_cache(&format!(
            "zrust: {}: reused {reused} of {} codegen units from the incremental cache",
            tcx.crate_name(LOCAL_CRATE),
            codegen_units.len()
        ));

        let keep = zrmir_only || is_set(KEEP_ENV);
        let Some(codegen) = std::env::var_os(CODEGEN_ENV) else {
            tcx.dcx().fatal(format!("zrust: {CODEGEN_ENV} is not set; run rustc through the `zrust` driver"))
        };

        // Largest CGUs first on builds so `zrust-codegen` never leaves a huge unit straggling at the end.
        if !keep {
            fresh_units.sort_by_key(|&(cgu_index, _, _)| (std::cmp::Reverse(codegen_units[cgu_index].size_estimate()), cgu_index));
        }

        // The units taken from the incremental cache have their object already.
        let mut fresh: Vec<&Unit> = Vec::with_capacity(fresh_units.len() + usize::from(allocator_unit.is_some()));
        for &(_, unit_index, _) in &fresh_units {
            fresh.push(&units[unit_index]);
        }
        if let Some(unit_index) = allocator_unit {
            fresh.push(&units[unit_index]);
        }
        let zrmirs = fresh.iter().filter_map(|unit| unit.zrmir.as_ref());
        let objects = fresh.iter().map(|unit| &unit.object);
        // The helpers the atomics of what zjit compiles call, if any unit has one: one more object of the crate.
        let helpers = outputs.temp_path_for_cgu(OutputType::Object, HELPERS_UNIT);
        // A file left by an earlier build of the crate would otherwise be taken for one of this build.
        let _ = std::fs::remove_file(&helpers);
        // The units taken from the incremental cache may call helpers that no unit compiled now needs: those of the
        // previous session are kept, in `zrust-codegen` or, with nothing to compile, as they are.
        let previous_helpers = if reused > 0 { previous_helpers(tcx) } else { None };
        // One `run` per worker thread: rustc_public's handles are only valid inside it.
        // A dump keeps the names of the types for its readers; a build prints only those a report needs.
        let naming = if keep { encode::TypeNaming::Printed } else { encode::TypeNaming::Deferred };
        let encode_positions = |positions: &[usize], each: &mut dyn FnMut(usize, encode::Encoded<'tcx>)| {
            // Without visible paths: they come from `visible_parent_map`, which walks the modules of every crate, so
            // a unit that printed one would depend on the public items of all of them, and a new `pub fn` anywhere
            // upstream would recompile every unit. rustc's own code generators name items by their definition paths too.
            let encoded = rustc_public::rustc_internal::run(tcx, || with_no_visible_paths!({
                let mut shared = encode::CrateCache::new(naming);
                for &position in positions {
                    if position == fresh_units.len() {
                        if let Some((name, kind)) = &allocator {
                            let methods = allocator_shim_contents(tcx, *kind);
                            each(position, encode::encode_allocator(tcx, name.clone(), cpu.clone(), &methods, &mut shared));
                        }
                        continue;
                    }
                    let (index, _, tracking) = fresh_units[position];
                    let cgu = &codegen_units[index];
                    let mut own = encode::CrateCache::new(naming);
                    let cache = if tracked { &mut own } else { &mut shared };
                    let module = match tracking {
                        // As rustc's own code generators do: the unit is read through the query inside the task, so
                        // that a change of what it contains is a change of the task's inputs.
                        Tracking::Task => {
                            tcx.dep_graph
                                .with_task(
                                    cgu.codegen_dep_node(tcx),
                                    tcx,
                                    || encode::encode_cgu(tcx, tcx.codegen_unit(cgu.name()), cpu.clone(), cache),
                                    None,
                                )
                                .0
                        }
                        Tracking::Ignored => tcx.dep_graph.with_ignore(|| encode::encode_cgu(tcx, cgu, cpu.clone(), cache)),
                    };
                    each(position, module);
                }
            }));
            encoded.unwrap_or_else(|error| tcx.dcx().fatal(format!("zrust: {error}")))
        };
        let parallel_stream = tcx.sess.opts.jobs.frontend.is_parallel() && !keep && !fresh.is_empty();
        // One process for the whole crate: it compiles the modules in parallel and reports on each of them.
        let threads = codegen_threads(tcx.sess, fresh.len(), parallel_stream).unwrap_or_else(|error| tcx.dcx().fatal(error));
        let count = threads.count.to_string();
        let backend_env = |command: &mut Command| {
            if let Some(backend) = backend {
                command.env(BACKEND_ENV, backend);
            }
        };
        let helper_args = |command: &mut Command| {
            backend_env(command);
            command.arg("--helpers").arg(&helpers);
            if let Some(previous) = &previous_helpers {
                command.arg("--helpers-from").arg(previous);
            }
        };

        let failure = if fresh.is_empty() {
            if let Some(previous) = &previous_helpers {
                if let Err(error) = rustc_fs_util::link_or_copy(previous, &helpers) {
                    tcx.dcx().fatal(format!("zrust: cannot reuse {}: {error}", previous.display()));
                }
            }
            None
        } else if keep {
            // A dump: a JSON file per unit, for people and `zrust-codegen --check` to read.
            let all_positions: Vec<usize> = (0..fresh.len()).collect();
            encode_positions(&all_positions, &mut |position, encoded| {
                let zrmir = fresh[position].zrmir.as_ref().expect("a unit to compile has a ZRMIR path");
                if let Err(error) = write_module(zrmir, &encoded.module) {
                    tcx.dcx().fatal(format!("zrust: cannot write {}: {error}", zrmir.display()));
                }
            });
            if zrmir_only {
                run_codegen(&codegen, |command| {
                    backend_env(command);
                    command.arg("--threads").arg(&count).arg("--check").arg("--in").args(zrmirs)
                })
                    .err()
                    .map(|output| format!("zrust: {} rejected the ZRMIR{output}", codegen.display()))
            } else {
                run_codegen(&codegen, |command| {
                    command.arg("--threads").arg(&count).arg("--in").args(zrmirs).arg("--out").args(objects);
                    helper_args(command);
                    command
                })
                .err()
                .map(|output| format!("zrust: {} could not compile the crate `{}`{output}", codegen.display(), tcx.crate_name(LOCAL_CRATE)))
            }
        } else {
            // A build: the binary form over a pipe, each unit as soon as it is encoded. Nothing but the objects goes
            // to disk; the `--in` names only label the units in what `zrust-codegen` reports.
            let mut names: Vec<Option<deferred_names::Deferred<'tcx>>> = (0..fresh.len()).map(|_| None).collect();
            let streamed = if parallel_stream {
                let stripes = tcx.sess.opts.jobs.frontend.limit().get().min(fresh.len());
                let mut collected = Vec::new();
                let res = stream_codegen_indexed(&codegen, &count, helper_args, zrmirs, objects, stripes * 2, |tx| {
                    let tasks: Vec<(usize, IntoDynSyncSend<std::sync::mpsc::SyncSender<(usize, Vec<u8>)>>)> =
                        (0..stripes).map(|stripe| (stripe, IntoDynSyncSend(tx.clone()))).collect();
                    let per_stripe: Vec<Vec<(usize, deferred_names::Deferred<'tcx>)>> = par_map(tasks, |(stripe, sender)| {
                        let positions: Vec<usize> = (stripe..fresh.len()).step_by(stripes).collect();
                        let mut local = Vec::with_capacity(positions.len());
                        encode_positions(&positions, &mut |position, encoded| {
                            let (bytes, types) = to_bytes(tcx, encoded);
                            local.push((position, types));
                            let _ = sender.0.send((position, bytes));
                        });
                        local
                    });
                    collected = per_stripe;
                });
                for chunk in collected {
                    for (position, types) in chunk {
                        names[position] = Some(types);
                    }
                }
                res
            } else {
                let all_positions: Vec<usize> = (0..fresh.len()).collect();
                stream_codegen(&codegen, &count, helper_args, zrmirs, objects, |send| {
                    encode_positions(&all_positions, &mut |position, encoded| {
                        let (bytes, types) = to_bytes(tcx, encoded);
                        send(&bytes);
                        names[position] = Some(types);
                    });
                })
            };
            // The units by the `--in` they are reported under, and the names their placeholders stand for.
            let labels: Vec<String> = fresh
                .iter()
                .map(|unit| unit.zrmir.as_ref().expect("a unit to compile has a ZRMIR path").to_string_lossy().into_owned())
                .collect();
            let resolve = |report: &str| {
                deferred_names::resolve(report, &labels, |unit, id| {
                    names.get(unit)?.as_ref()?.get(id).map(deferred_names::print)
                })
            };
            match streamed {
                Ok((status, reports)) if status.success() => {
                    if !reports.is_empty() {
                        forward_reports(&resolve(&reports));
                    }
                    None
                }
                Ok((status, reports)) => Some(format!(" ({status}):\n{}", resolve(reports.trim_end()))),
                Err(output) => Some(output),
            }
            .map(|output| format!("zrust: {} could not compile the crate `{}`{output}", codegen.display(), tcx.crate_name(LOCAL_CRATE)))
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
            for zrmir in units.iter().filter_map(|unit| unit.zrmir.as_ref()) {
                warning.note(format!("wrote {}", zrmir.display()));
            }
            warning.emit();
            return dump_only();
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
        Box::new(Compiled { modules: compiled, identity })
    }

    fn join_codegen(
        &self,
        ongoing_codegen: Box<dyn Any>,
        sess: &Session,
        incr_comp_session: Option<&IncrCompSession>,
        _outputs: &OutputFilenames,
        _crate_info: &CrateInfo,
    ) -> (CompiledModules, WorkProductMap) {
        let Compiled { modules, identity } = *ongoing_codegen.downcast::<Compiled>().expect("the value `codegen_crate` returned");
        let work_products = save_work_products(sess, incr_comp_session, &modules, identity.as_deref());
        (modules, work_products)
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
        let objects: Vec<PathBuf> = compiled_modules.modules.iter().filter_map(|module| module.object.clone()).collect();
        let crate_name = crate_info.local_crate_name;
        link_binary(sess, &ArArchiveBuilderBuilder, compiled_modules, crate_info, metadata, outputs, self.name());
        remove_stale_objects(sess, outputs, crate_name.as_str(), &objects);
    }
}

/// An option of the command line that asks something of the generated code that ZRMIR has no way to say: rustc's LLVM
/// backend would do it, and here nothing would. What only changes how fast or how large the code is, as `-C llvm-args`
/// or `-Z tune-cpu`, is not among them.
fn dropped_option(sess: &Session) -> Option<&'static str> {
    let (codegen, unstable) = (&sess.opts.cg, &sess.opts.unstable_opts);
    let asked = [
        (codegen.code_model.is_some(), "-C code-model"),
        (codegen.control_flow_guard != CFGuard::Disabled, "-C control-flow-guard"),
        (sess.instrument_coverage(), "-C instrument-coverage"),
        (codegen.profile_generate.enabled(), "-C profile-generate"),
        (codegen.profile_use.is_some(), "-C profile-use"),
        (codegen.profile_sample_use.is_some(), "-Z profile-sample-use"),
        (sess.branch_protection().is_some(), "-Z branch-protection"),
        (unstable.cf_protection != CFProtection::None, "-Z cf-protection"),
        (unstable.ehcont_guard, "-Z ehcont-guard"),
        (unstable.fixed_x18, "-Z fixed-x18"),
        (unstable.function_return != FunctionReturn::Keep, "-Z function-return"),
        (unstable.indirect_branch_cs_prefix, "-Z indirect-branch-cs-prefix"),
        (unstable.instrument_mcount != InstrumentMcount::Disabled, "-Z instrument-mcount"),
        (unstable.instrument_xray.is_some(), "-Z instrument-xray"),
        (unstable.min_function_alignment.is_some(), "-Z min-function-alignment"),
        (unstable.patchable_function_entry != PatchableFunctionEntry::default(), "-Z patchable-function-entry"),
        (unstable.reg_struct_return, "-Z reg-struct-return"),
        (unstable.regparm.is_some(), "-Z regparm"),
        (unstable.retpoline || unstable.retpoline_external_thunk, "-Z retpoline"),
        (!unstable.sanitizer.is_empty(), "-Z sanitizer"),
        (sess.stack_protector() != StackProtector::None, "-Z stack-protector"),
    ];
    asked.into_iter().find_map(|(asked, option)| asked.then_some(option))
}

/// The `-C lto` value of a crate whose link rustc would make without the objects of the crates it depends on, because
/// it takes them to be in the module LTO made (`are_upstream_rust_objects_already_included` in rustc's
/// `back/link.rs`, which is not public). A library of Rust code alone links nothing, so LTO asked of one is no harm.
fn upstream_lto(sess: &Session, crate_types: &[CrateType]) -> Option<&'static str> {
    let lto = match sess.lto() {
        Lto::Fat => "fat",
        Lto::Thin if !sess.opts.cg.linker_plugin_lto.enabled() => "thin",
        Lto::Thin | Lto::ThinLocal | Lto::No => return None,
    };
    crate_types.iter().any(|kind| *kind != CrateType::Rlib).then_some(lto)
}

/// After a link: removes the objects earlier compilations of the crate left beside its output (`stale_objects`),
/// where this compilation leaves its own, `objects`, there too. A file that cannot be removed is a warning: it costs
/// disk space, not the build.
fn remove_stale_objects(sess: &Session, outputs: &OutputFilenames, crate_name: &str, objects: &[PathBuf]) {
    // Cargo gives every unit it compiles file names of its own and compiles one unit at a time. Outside of it two
    // compilations may share a stem (a program and its tests, built by hand into one directory), and then the
    // objects of one are not the leftovers of the other.
    if !is_set(CARGO_CRATE_ENV) || sess.opts.cg.save_temps || sess.dcx().has_errors().is_some() {
        return;
    }
    // rustc keeps the objects of a linked crate only where the debug information stays in them. Where it has removed
    // these, it removed those of every compilation before this one as well.
    let current: HashSet<OsString> =
        objects.iter().filter(|object| object.exists()).filter_map(|object| object.file_name()).map(OsStr::to_owned).collect();
    if current.is_empty() {
        return;
    }
    let helpers = outputs.temp_path_for_cgu(OutputType::Object, HELPERS_UNIT);
    let Some((directory, stem)) = stale_objects::stem_of(&helpers, HELPERS_UNIT) else { return };
    match stale_objects::remove(directory, stem, crate_name, HELPERS_UNIT, &current) {
        Ok(removed) => {
            if removed.count > 0 {
                report_cache(&format!("zrust: {crate_name}: removed {} object files of earlier compilations", removed.count));
            }
            if let Some((path, error)) = removed.failure {
                sess.dcx().warn(format!("zrust: cannot remove {}, an object file of an earlier compilation: {error}", path.display()));
            }
        }
        Err(error) => {
            sess.dcx().warn(format!("zrust: cannot look for object files of earlier compilations in {}: {error}", directory.display()));
        }
    }
}

// A #[link] declaration can bypass Cargo's build-script messages. Only the
// sysroot and the Darwin SDK libraries named by libc are covered separately.
fn has_untracked_native_link(tcx: TyCtxt<'_>) -> bool {
    tcx.crates(()).iter().any(|&cnum| {
        let libs = tcx.native_libraries(cnum);
        if libs.is_empty()
            || tcx
                .used_crate_source(cnum)
                .paths()
                .all(|path| path.starts_with(tcx.sess.opts.sysroot.path()))
        {
            return false;
        }
        libs.iter().any(|lib| {
            lib.kind != rustc_structures::NativeLibKind::Unspecified
                || lib.verbatim.is_some()
                || !matches!(lib.name.as_str(), "c" | "m" | "iconv" | "System")
        })
    })
}

fn dump_only() -> Box<dyn Any> {
    Box::new(Compiled {
        modules: CompiledModules {
            modules: Vec::new(),
            allocator_module: None,
        },
        identity: None,
    })
}

/// What `codegen_crate` hands to `join_codegen`. Not a bare `CompiledModules`: rustc takes that for the result of a
/// build that only checks the crate, and goes on without calling `join_codegen`, so no work product would ever be saved.
struct Compiled {
    modules: CompiledModules,
    /// What made the objects, to record with them (`backend_identity`); `None` outside of incremental compilation.
    identity: Option<String>,
}

/// Where the `zrust-codegen` at `codegen` loads its LLVM half from (`src/codegen/llvm_library.zig`): the `lib`
/// directory beside its own. `None` for a path too short to have one, as a stand-in found on `PATH` is.
fn codegen_llvm_library(codegen: &Path) -> Option<PathBuf> {
    use std::env::consts::{DLL_PREFIX, DLL_SUFFIX};
    let name = format!("{DLL_PREFIX}{CODEGEN_LLVM_LIBRARY}{DLL_SUFFIX}");
    Some(codegen.parent()?.parent()?.join(CODEGEN_LLVM_DIR).join(name))
}

/// What decides the object files besides the units themselves, and which rustc's incremental mode cannot see: the
/// bytes of the shim, of `zrust-codegen` and of the library with its LLVM half, and the code generator asked for. A
/// rebuilt ZRust or another `ZRUST_BACKEND` makes the work products of earlier sessions unusable. A file that cannot
/// be read counts as empty.
fn backend_identity(provider: Option<&str>) -> String {
    let shim = std::env::args().find_map(|arg| arg.strip_prefix(CODEGEN_BACKEND_FLAG).map(PathBuf::from));
    let codegen = std::env::var_os(CODEGEN_ENV).map(PathBuf::from);
    let codegen_llvm = codegen.as_deref().and_then(codegen_llvm_library);
    let mut hasher = DefaultHasher::new();
    let mut buffer = vec![0; 64 * 1024];
    for path in [shim, codegen, codegen_llvm] {
        // A failed read used to contribute an empty slice. Discard any partial digest too.
        let next = path.and_then(|path| {
            let file = File::open(path).ok()?;
            let length = usize::try_from(file.metadata().ok()?.len()).ok()?;
            hash_image(hasher.clone(), file, length, &mut buffer).ok()
        });
        if let Some(next) = next {
            hasher = next;
        } else {
            (&[] as &[u8]).hash(&mut hasher);
        }
    }
    provider.hash(&mut hasher);
    std::env::var(BACKEND_ENV).unwrap_or_default().hash(&mut hasher);
    format!("{:016x}", hasher.finish())
}

/// Keep the length prefix and byte stream of a slice hash, without allocating the entire backend image.
fn hash_image(mut hash: DefaultHasher, mut file: impl Read, size: usize, buffer: &mut [u8]) -> std::io::Result<DefaultHasher> {
    size.hash(&mut hash);
    let mut left = size;
    while left > 0 {
        let count = left.min(buffer.len());
        file.read_exact(&mut buffer[..count])?;
        hash.write(&buffer[..count]);
        left -= count;
    }
    if file.read(&mut [0])? != 0 {
        return Err(std::io::ErrorKind::InvalidData.into());
    }
    Ok(hash)
}

#[test]
fn streamed_identity_matches_whole_images() {
    let mut streamed = DefaultHasher::new();
    let mut whole = DefaultHasher::new();
    for bytes in [b"" as &[u8], b"abc", b"longer than two blocks of eight", b"12345678"] {
        bytes.hash(&mut whole);
        streamed = hash_image(streamed, bytes, bytes.len(), &mut [0; 8]).unwrap();
        assert_eq!(streamed.finish(), whole.finish());
    }
    for wrong_size in [2, 4] {
        assert!(hash_image(streamed.clone(), &b"abc"[..], wrong_size, &mut [0; 8]).is_err());
    }
}

/// Writes the crate's size where the driver asked for it, if it did: rustc's own size estimates of the units and
/// `BODY_SIZE` for each body of the crate, which together follow what the crate costs to compile and so what
/// compiling incrementally can save. A file that cannot be written leaves the crate's size unknown to the driver,
/// which then compiles it without `-C incremental`.
fn record_size(tcx: TyCtxt<'_>, codegen_units: &[CodegenUnit<'_>]) {
    let Some(path) = std::env::var_os(SIZE_FILE_ENV).filter(|path| !path.is_empty()).map(PathBuf::from) else { return };
    let generated: usize = codegen_units.iter().map(CodegenUnit::size_estimate).sum();
    let size = generated.saturating_add(tcx.mir_keys(()).len().saturating_mul(BODY_SIZE));
    let incremental = if tcx.sess.opts.incremental.is_some() { "on" } else { "off" };
    report_cache(&format!("zrust: {}: size {size}, incremental compilation {incremental}", tcx.crate_name(LOCAL_CRATE)));
    // The newline ends the number: the driver takes a file without it for one cut short, not for a smaller crate.
    let written = path.parent().map_or(Ok(()), std::fs::create_dir_all).and_then(|()| std::fs::write(&path, format!("{size}\n")));
    if let Err(error) = written {
        tcx.dcx().warn(format!("zrust: cannot record the size of the crate in {}: {error}", path.display()));
    }
}

/// The identity the previous incremental session recorded, if there is one.
fn previous_identity(tcx: TyCtxt<'_>) -> Option<String> {
    let directory = tcx.incr_comp_session?.old_session_directory.as_deref()?;
    std::fs::read_to_string(directory.join(IDENTITY_FILE)).ok()
}

/// How a unit that is compiled is encoded.
#[derive(Clone, Copy)]
enum Tracking {
    /// In the unit's dependency-graph task, which records what it reads.
    Task,
    /// Outside of any task: the unit is already marked unchanged.
    Ignored,
}

/// The object of the atomic helpers the previous incremental session kept, if it kept one.
fn previous_helpers(tcx: TyCtxt<'_>) -> Option<PathBuf> {
    let work_product = tcx.dep_graph.previous_work_product(&WorkProductId::from_cgu_name(HELPERS_UNIT))?;
    let saved = work_product.saved_files.get(OBJECT_WORK_PRODUCT)?;
    let old_directory = tcx.incr_comp_session?.old_session_directory.as_deref()?;
    Some(old_directory.join(saved)).filter(|path| path.exists())
}

/// One codegen unit on its way through `zrust-codegen`.
struct Unit {
    name: String,
    kind: ModuleKind,
    /// `None` for a unit whose object rustc's incremental cache had: it is not compiled.
    zrmir: Option<PathBuf>,
    object: PathBuf,
}

/// Puts the object file of the unchanged unit `cgu` where this compilation would have written it, from the incremental
/// directory of the previous compilation.
fn reuse_object(tcx: TyCtxt<'_>, cgu: &CodegenUnit<'_>, object: &Path) -> Result<(), String> {
    let work_product = cgu.previous_work_product(tcx);
    let saved = work_product.saved_files.get(OBJECT_WORK_PRODUCT).ok_or("its work product has no object file")?;
    let old_directory = tcx
        .incr_comp_session
        .and_then(|session| session.old_session_directory.as_deref())
        .ok_or("there is no previous incremental session")?;
    let source = old_directory.join(saved);
    rustc_fs_util::link_or_copy(&source, object).map(|_| ()).map_err(|error| format!("{}: {error}", source.display()))
}

/// Hands rustc the object file of every regular unit, compiled or reused, to keep in the incremental directory for the
/// next compilation, as rustc's own code generators do. The allocator module is made again every time.
fn save_work_products(
    sess: &Session,
    incr_comp_session: Option<&IncrCompSession>,
    compiled: &CompiledModules,
    identity: Option<&str>,
) -> WorkProductMap {
    let mut work_products = WorkProductMap::default();
    let (Some(session), Some(identity)) = (incr_comp_session, identity) else { return work_products };
    if sess.opts.incremental.is_none() || sess.opts.unstable_opts.disable_incr_comp_backend_caching {
        return work_products;
    }
    // Without the record the next session reuses nothing, which is slower but never wrong.
    if let Err(error) = std::fs::write(session.new_session_directory.join(IDENTITY_FILE), identity) {
        sess.dcx().warn(format!("zrust: cannot record the code generator in the incremental directory: {error}"));
        return work_products;
    }
    let regular: Vec<(&str, &Path)> = compiled
        .modules
        .iter()
        .filter(|module| module.kind == ModuleKind::Regular)
        .filter_map(|module| Some((module.name.as_str(), module.object.as_deref()?)))
        .collect();
    if sess.opts.jobs.frontend.is_parallel() && regular.len() > 4 {
        let saved: Vec<_> = par_map(regular, |(name, object)| {
            rustc_incremental::copy_cgu_workproduct_to_incr_comp_cache_dir(
                sess,
                session,
                name,
                &[(OBJECT_WORK_PRODUCT, object)],
            )
        });
        for (id, product) in saved {
            work_products.insert(id, product);
        }
    } else {
        for (name, object) in regular {
            let (id, product) = rustc_incremental::copy_cgu_workproduct_to_incr_comp_cache_dir(
                sess,
                session,
                name,
                &[(OBJECT_WORK_PRODUCT, object)],
            );
            work_products.insert(id, product);
        }
    }
    work_products
}

/// How long a crate waits for the tokens a jobserver it cannot ask without blocking says are free.
const TOKEN_WAIT: std::time::Duration = std::time::Duration::from_millis(2);

/// The threads `zrust-codegen` may run, and the jobserver tokens that pay for all of them but the first.
struct Threads {
    count: usize,
    /// Released when dropped.
    _tokens: Vec<Acquired>,
}

/// How many threads `zrust-codegen` gets: one for the token this rustc holds anyway, and one for each token the
/// jobserver has free right now, up to the number of units and to `--jobs` (all the cores by default). When
/// `parallel_stream` is true (`--jobs-frontend > 1` on cold units), `zrust-codegen` overlaps with rustc's Rayon
/// encoding pool without acquiring extra jobserver tokens (avoiding deadlock with Rayon and avoiding single-thread
/// starvation while downstream crates sleep on `.zrgenerics` locks), capped by both frontend and backend limits.
fn codegen_threads(sess: &Session, units: usize, parallel_stream: bool) -> Result<Threads, String> {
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
    if parallel_stream {
        // Sample free jobserver slots without holding tokens (avoiding deadlock with Rayon's own
        // jobserver acquisition) and apply a floor of 4 workers on large crates (>= 64 CGUs) so
        // heavy tail crates never starve single-threaded while dependents wait on `.zrgenerics`
        // locks, without oversubscribing small crates when Cargo already saturates the cores.
        let free = jobserver::client().available().unwrap_or(0);
        let floor = if units >= 64 { 4 } else { 1 };
        let count = (1 + free).max(floor).min(units).min(backend.limit().get()).max(1);
        return Ok(Threads { count, _tokens: Vec::new() });
    }
    let wanted = units.min(backend.limit().get()).saturating_sub(1);
    let client = jobserver::client();
    let mut tokens = Vec::with_capacity(wanted);
    while tokens.len() < wanted {
        match client.try_acquire() {
            Ok(Some(token)) => tokens.push(token),
            Ok(None) => break,
            // A jobserver of inherited pipes cannot be asked without blocking (Cargo's on macOS). It says how many
            // tokens it has, but another process may take them first, and a blocking `acquire` then waits for one to
            // come back: crates that each hold some tokens while waiting for more never give any back, and the whole
            // build stops. So the tokens are asked for through a helper thread and waited for only briefly.
            Err(error) if error.kind() == std::io::ErrorKind::Unsupported => {
                let free = client.available().unwrap_or(0).min(wanted - tokens.len());
                if free == 0 {
                    break;
                }
                let (sender, receiver) = std::sync::mpsc::channel();
                let Ok(helper) = client.into_helper_thread(move |token| {
                    let _ = sender.send(token);
                }) else {
                    break;
                };
                for _ in 0..free {
                    helper.request_token();
                }
                let deadline = std::time::Instant::now() + TOKEN_WAIT;
                while tokens.len() < wanted {
                    let Some(left) = deadline.checked_duration_since(std::time::Instant::now()) else { break };
                    match receiver.recv_timeout(left) {
                        Ok(Ok(token)) => tokens.push(token),
                        Ok(Err(_)) | Err(_) => break,
                    }
                }
                // Dropping the helper cancels the requests still pending; a token it took meanwhile is one all the
                // same, and one past `wanted` goes back to the jobserver when it is dropped here.
                drop(helper);
                tokens.extend(receiver.try_iter().filter_map(Result::ok));
                tokens.truncate(wanted);
                break;
            }
            // Fewer threads are a slower build, not a wrong one.
            Err(_) => break,
        }
    }
    Ok(Threads { count: 1 + tokens.len(), _tokens: tokens })
}

/// Reports a line about the caches where `ZRUST_CACHE_VERBOSE` says, if anywhere. A file that cannot be written loses
/// the line: it is a statistic, not part of the build.
fn report_cache(line: &str) {
    let Some(value) = std::env::var_os(CACHE_VERBOSE_ENV).filter(|value| !value.is_empty()) else { return };
    if value == "1" {
        eprintln!("{line}");
        return;
    }
    // One write of a whole line in append mode: the lines of crates compiled at the same time do not interleave.
    let file = std::fs::OpenOptions::new().create(true).append(true).open(&value);
    let _ = file.and_then(|mut file| file.write_all(format!("{line}\n").as_bytes()));
}

/// The driver identifies Cargo dev units before package overrides can obscure
/// the profile. Standalone rustc has only its effective optimization level.
pub(crate) fn zjit_debug(sess: &Session) -> bool {
    (is_set("ZRUST_DEV_UNIT") || sess.opts.optimize == OptLevel::No)
        && std::env::var(BACKEND_ENV).is_ok_and(|value| value == DEBUG_BACKEND)
}

/// Standalone optimized builds retain LLVM even when assertions are enabled.
fn codegen_backend(sess: &Session) -> Option<&'static str> {
    if std::env::var(BACKEND_ENV).is_ok_and(|value| value == DEBUG_BACKEND) {
        Some(if zjit_debug(sess) { DEBUG_BACKEND } else { "llvm" })
    } else {
        None
    }
}

fn is_set(variable: &str) -> bool {
    std::env::var_os(variable).is_some_and(|value| !value.is_empty())
}

/// How `-C opt-level` spells a level.
fn opt_level_name(level: OptLevel) -> &'static str {
    match level {
        OptLevel::No => "0",
        OptLevel::Less => "1",
        OptLevel::More => "2",
        OptLevel::Aggressive => "3",
        OptLevel::Size => "s",
        OptLevel::SizeMin => "z",
    }
}

/// The binary form of a module, and the types its placeholders name.
fn to_bytes<'tcx>(tcx: TyCtxt<'tcx>, encoded: encode::Encoded<'tcx>) -> (Vec<u8>, deferred_names::Deferred<'tcx>) {
    let bytes = binary::to_vec(&encoded.module).unwrap_or_else(|error| tcx.dcx().fatal(format!("zrust: cannot encode ZRMIR: {error}")));
    (bytes, encoded.names)
}

fn write_module(path: &Path, module: &zrmir::Module) -> std::io::Result<()> {
    let mut file = BufWriter::new(File::create(path)?);
    serde_json::to_writer(&mut file, module)?;
    file.flush()
}

/// A running `zrust-codegen` reading its modules from standard input, with its standard error drained all along: a
/// process that fills that pipe would otherwise stop, and with it the reading of its input.
struct StreamingCodegen {
    child: std::process::Child,
    reports: std::thread::JoinHandle<Vec<u8>>,
    // rustc dies of SIGPIPE (`-Z on-broken-pipe=kill`); a code generator that exits early must instead be a write
    // error here, and its exit status and standard error the diagnostic.
    _pipe: IgnoreSigpipe,
}

impl StreamingCodegen {
    /// Starts `codegen` with `input` (`--stdin` or `--stdin-indexed`); when it cannot be run, what to say, as
    /// `run_codegen` does.
    fn spawn<'a>(
        codegen: &OsStr,
        threads: &str,
        input: &str,
        helper_args: impl FnOnce(&mut Command),
        zrmirs: impl Iterator<Item = &'a PathBuf>,
        objects: impl Iterator<Item = &'a PathBuf>,
    ) -> Result<(Self, std::process::ChildStdin), String> {
        let mut command = Command::new(codegen);
        command.arg("--threads").arg(threads).arg(input).arg("--in").args(zrmirs).arg("--out").args(objects);
        helper_args(&mut command);
        command.stdin(Stdio::piped()).stdout(Stdio::null()).stderr(Stdio::piped());
        let mut child = command.spawn().map_err(|error| format!(": it cannot be run: {error}"))?;
        let _pipe = IgnoreSigpipe::new();
        let mut stderr = child.stderr.take().expect("a piped standard error");
        let reports = std::thread::spawn(move || {
            let mut text = Vec::new();
            let _ = stderr.read_to_end(&mut text);
            text
        });
        let stdin = child.stdin.take().expect("a piped standard input");
        Ok((Self { child, reports, _pipe }, stdin))
    }

    /// How it exited and its standard error, once its standard input is closed.
    fn finish(mut self) -> Result<(ExitStatus, String), String> {
        let status = self.child.wait().map_err(|error| format!(": it cannot be waited for: {error}"))?;
        let reports = self.reports.join().unwrap_or_default();
        Ok((status, String::from_utf8_lossy(&reports).into_owned()))
    }
}

/// Runs `zrust-codegen --stdin-indexed` while parallel encoder threads stream `(index, bytes)` over a bounded channel.
/// Each module is written to the pipe as `(index: u32, len: u64, bytes)` and dropped immediately so peak memory stays
/// bounded while encoding and code generation overlap.
fn stream_codegen_indexed<'a>(
    codegen: &OsStr,
    threads: &str,
    helper_args: impl FnOnce(&mut Command),
    zrmirs: impl Iterator<Item = &'a PathBuf>,
    objects: impl Iterator<Item = &'a PathBuf>,
    channel_bound: usize,
    produce: impl FnOnce(&std::sync::mpsc::SyncSender<(usize, Vec<u8>)>),
) -> Result<(ExitStatus, String), String> {
    let (process, stdin_pipe) = StreamingCodegen::spawn(codegen, threads, "--stdin-indexed", helper_args, zrmirs, objects)?;
    let (tx, rx) = std::sync::mpsc::sync_channel::<(usize, Vec<u8>)>(channel_bound.max(1));
    let writer = std::thread::spawn(move || {
        let mut stdin = BufWriter::with_capacity(256 * 1024, stdin_pipe);
        for (index, module) in rx {
            let idx = (index as u32).to_le_bytes();
            let len = (module.len() as u64).to_le_bytes();
            if stdin.write_all(&idx).and_then(|()| stdin.write_all(&len)).and_then(|()| stdin.write_all(&module)).is_err() {
                break;
            }
        }
        let _ = stdin.flush();
    });
    produce(&tx);
    drop(tx);
    let _ = writer.join();
    process.finish()
}

/// Runs `zrust-codegen --stdin` and hands it each module `encode` sends, as soon as it is sent: its length (8 bytes,
/// little-endian), then the module. Returns how it exited and its standard error, for the caller to name the types
/// in; when it cannot be run, what to say, as `run_codegen` does. A process that stops reading (it crashed) breaks
/// the pipe: the rest is not sent, and its standard error says why.
fn stream_codegen<'a>(
    codegen: &OsStr,
    threads: &str,
    helper_args: impl FnOnce(&mut Command),
    zrmirs: impl Iterator<Item = &'a PathBuf>,
    objects: impl Iterator<Item = &'a PathBuf>,
    encode: impl FnOnce(&mut dyn FnMut(&[u8])),
) -> Result<(ExitStatus, String), String> {
    let (process, stdin_pipe) = StreamingCodegen::spawn(codegen, threads, "--stdin", helper_args, zrmirs, objects)?;
    {
        let mut stdin = BufWriter::new(stdin_pipe);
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
    process.finish()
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

/// Passes on what `zrust-codegen` reports of a crate it compiled: its line about the object cache where the reports of
/// the caches go, and what `ZRUST_ZJIT_VERBOSE` and its kin ask for to the user.
fn forward_reports(reports: &str) {
    for line in reports.lines() {
        if line.starts_with(CODEGEN_CACHE_LINE) {
            report_cache(line);
        } else {
            eprintln!("{line}");
        }
    }
}

/// Runs `zrust-codegen`. On failure, returns what it has to say, ready to follow the caller's own sentence.
fn run_codegen(codegen: &OsStr, arguments: impl FnOnce(&mut Command) -> &mut Command) -> Result<(), String> {
    let mut command = Command::new(codegen);
    match arguments(&mut command).output() {
        Ok(output) if output.status.success() => {
            forward_reports(&String::from_utf8_lossy(&output.stderr));
            Ok(())
        }
        Ok(output) => Err(format!(" ({}):\n{}", output.status, String::from_utf8_lossy(&output.stderr).trim_end())),
        Err(error) => Err(format!(": it cannot be run: {error}")),
    }
}

#[cfg(test)]
mod tests {
    use std::env::consts::{DLL_PREFIX, DLL_SUFFIX};
    use std::path::{Path, PathBuf};

    use super::codegen_llvm_library;

    #[test]
    fn the_llvm_half_is_looked_for_beside_the_directory_of_the_code_generator() {
        let expected = PathBuf::from(format!("/opt/zrust/lib/{DLL_PREFIX}zrust_codegen_llvm{DLL_SUFFIX}"));
        assert_eq!(codegen_llvm_library(Path::new("/opt/zrust/bin/zrust-codegen")), Some(expected));
        // A stand-in named without a directory, as the tests' `false`, has no library to read.
        assert_eq!(codegen_llvm_library(Path::new("false")), None);
    }
}

#[test]
#[ignore = "requires ZR_BENCH_DIR naming a built macOS installation"]
fn identity_cost() {
    use std::hash::{DefaultHasher, Hash, Hasher};

    let base = PathBuf::from(std::env::var_os("ZR_BENCH_DIR").unwrap());
    let files = ["lib/libzrust_shim.dylib", "bin/zrust-codegen", "lib/libzrust_codegen_llvm.dylib"].map(|p| base.join(p));
    for i in 0..18 {
        for j in 0..2 {
            let method = (i + j) % 2;
            let start = std::time::Instant::now();
            let mut hasher = DefaultHasher::new();
            let mut buf = if method == 1 { vec![0; 65536] } else { vec![] };
            for path in &files {
                if method == 0 {
                    std::fs::read(path).unwrap().hash(&mut hasher);
                } else {
                    let file = File::open(path).unwrap();
                    let n = file.metadata().unwrap().len() as usize;
                    hasher = hash_image(hasher.clone(), file, n, &mut buf).unwrap();
                }
            }
            std::hint::black_box(hasher.finish());
            println!("digest,{i},{method},{}", start.elapsed().as_nanos());
        }
    }
}
