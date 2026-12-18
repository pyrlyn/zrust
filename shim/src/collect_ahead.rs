//! Runs the queries of rustc's item collector on all the threads before the collector asks for them.
//!
//! The collector walks the graph of functions depth first and shares only its roots between the threads, so one root
//! that reaches most of the crate leaves the others idle. The same graph is walked here breadth first, a level at a
//! time on every thread. The collector then finds the answers in the query cache and still decides alone what is
//! generated.

use rustc_data_structures::fx::{FxHashMap, FxHashSet};
use rustc_data_structures::sync::{Lock, par_for_each_in};
use rustc_middle::mono::{CollectionMode, MonoItem, MonoItemPartitions};
use rustc_middle::ty::{Instance, TyCtxt};
use rustc_middle::util::Providers;
use rustc_span::def_id::DefId;

/// How many instances of one function are walked. A function that calls itself with ever larger types has no end of
/// them, and the collector, which follows one path at a time, is what finds that out and reports it.
const MAX_INSTANCES: usize = 1 << 14;

pub fn provide(providers: &mut Providers) {
    providers.queries.collect_and_partition_mono_items = collect_and_partition;
}

fn collect_and_partition(tcx: TyCtxt<'_>, key: ()) -> MonoItemPartitions<'_> {
    if tcx.sess.opts.jobs.frontend.is_parallel() {
        tcx.sess.time("zrust_collect_ahead", || walk(tcx));
    }
    (rustc_interface::DEFAULT_QUERY_PROVIDERS.queries.collect_and_partition_mono_items)(tcx, key)
}

fn walk(tcx: TyCtxt<'_>) {
    // The name of every generic function asks for the lists of all the crates below, and rustc reads one after another.
    // In strict debug each is a file (`early_metadata.rs`).
    par_for_each_in(tcx.crates(()), |&cnum| {
        tcx.ensure_ok().exported_generic_symbols(cnum);
    });
    // Only what the collector starts from as well: a function it never reaches may hold an error it never reports.
    let entry = tcx.entry_fn(()).map(|(id, _)| id);
    let mut level: Vec<Instance<'_>> = tcx
        .mir_keys(())
        .iter()
        .map(|id| id.to_def_id())
        .filter(|&id| tcx.is_reachable_non_generic(id) || entry == Some(id))
        .filter(|&id| tcx.def_kind(id).is_fn_like() && !tcx.generics_of(id).requires_monomorphization(tcx))
        .map(|id| Instance::mono(tcx, id))
        .filter(|&instance| MonoItem::Fn(instance).is_instantiable(tcx))
        .collect();
    let mut seen: FxHashSet<Instance<'_>> = level.iter().copied().collect();
    let mut instances: FxHashMap<DefId, usize> = FxHashMap::default();
    // Past the recursion limit the collector may be about to stop the compilation: what is left is left to it.
    let mut depth = 0;
    while !level.is_empty() && tcx.recursion_limit().value_within_limit(depth) {
        depth += 1;
        let found = Lock::new(Vec::new());
        par_for_each_in(&level[..], |&instance| {
            let _ = tcx.symbol_name(instance);
            let errors = tcx.dcx().err_count_on_current_thread();
            let Ok((used, _)) = tcx.items_of_instance((instance, CollectionMode::UsedItems)) else { return };
            // The collector adds this note where the error appears, and for an answer from the cache none does.
            let item = MonoItem::Fn(instance);
            if tcx.dcx().err_count_on_current_thread() > errors && item.is_generic_fn() && item.is_user_defined() {
                tcx.dcx().span_note(tcx.def_span(instance.def_id()), format!("the above error was encountered while instantiating `fn {instance}`"));
            }
            found.lock().extend(used.iter().filter_map(|item| match item.node {
                MonoItem::Fn(next) => Some(next),
                _ => None,
            }));
        });
        level = found.into_inner().into_iter().filter(|&instance| seen.insert(instance)).collect();
        level.retain(|instance| {
            let count = instances.entry(instance.def_id()).or_default();
            *count += 1;
            *count <= MAX_INSTANCES
        });
    }
}
