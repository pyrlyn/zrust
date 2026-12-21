//! A digest of what a library's metadata says, without where it says it.
//!
//! The metadata counts every position from the start of its file. An edit that adds a line moves every item below it,
//! and a hash of the bytes (`interface_hash.rs`) then changes although no crate above could tell the difference. This
//! walks the same tables and crate root fields as `rustc_metadata/src/rmeta/encoder.rs`, with the same conditions, and
//! hashes each value with rustc's own `StableHash` through a context that leaves positions out.
//!
//! Positions still count where a crate above copies them into its own code or metadata:
//!
//! - The MIR the metadata carries is instantiated above: generic, `#[inline]` and `const` bodies keep the panic
//!   locations and line tables of where they are written. They and macro definitions are hashed as rustc hashes them,
//!   together with the absolute place of their item.
//! - A crate that stores a span or an expansion of another crate cannot be restored on that crate's hash alone. Such
//!   crates are collected in `leaks`; the caller makes whoever is restored compare their whole metadata.
//!
//! The idea of hashing what dependents read, with spans relative to their item, is from Anthropic's Rattle
//! (<https://github.com/anthropics/rattle>, checked 2026-12-21). No code of it is used.

use rustc_attr_ir::{Attribute, AttributeKind, EncodeCrossCrate};
use rustc_data_structures::fingerprint::Fingerprint;
use rustc_data_structures::fx::{FxHashMap, FxHashSet, FxIndexSet};
use rustc_data_structures::stable_hash::{RawDefId, RawSpan, StableHash, StableHashControls, StableHashCtxt, StableHasher};
use rustc_hir as hir;
use rustc_hir::def::{CtorKind, DefKind};
use rustc_hir::def_id::{CRATE_DEF_ID, LOCAL_CRATE, LocalDefId};
use rustc_middle::ich::StableHashState;
use rustc_middle::middle::dependency_format::Linkage;
use rustc_middle::ty::{self, AssocContainer, TyCtxt};
use rustc_session::config::OptLevel;
use rustc_span::def_id::CrateNum;
use rustc_span::hygiene::ExpnId;
use rustc_span::{BytePos, Span, SyntaxContext};
use rustc_structures::CrateType;

/// What the crate hash is made of, and the crates whose positions this crate keeps.
pub struct Digest {
    pub hash: Fingerprint,
    pub leaks: FxIndexSet<CrateNum>,
}

/// `None` for a proc-macro crate: its metadata is a list of macros, read by the compiler that loads it, and the byte
/// hash serves it well.
pub fn digest(tcx: TyCtxt<'_>) -> Option<Digest> {
    if tcx.crate_types().contains(&CrateType::ProcMacro) {
        return None;
    }
    let mut walk = Walk::new(tcx);
    let order = walk.def_path_table();
    walk.crate_root();
    walk.mir();
    walk.def_ids(&order);
    let Walk { hasher, hcx, .. } = walk;
    Some(Digest { hash: hasher.finish(), leaks: hcx.leaks })
}

/// Hashes spans without their position, unless `absolute` is set, and notes what belongs to other crates.
pub(crate) struct Hcx<'tcx> {
    tcx: TyCtxt<'tcx>,
    inner: StableHashState<'tcx>,
    absolute: bool,
    pub(crate) leaks: FxIndexSet<CrateNum>,
    expansions: FxHashMap<ExpnId, Fingerprint>,
    walked: FxHashSet<ExpnId>,
    /// The range of the last file a span was looked up in, and its crate.
    file: (BytePos, BytePos, CrateNum),
}

impl<'tcx> Hcx<'tcx> {
    pub(crate) fn new(tcx: TyCtxt<'tcx>) -> Self {
        Hcx {
            tcx,
            inner: StableHashState::new(tcx.sess, tcx.untracked()),
            absolute: false,
            leaks: FxIndexSet::default(),
            expansions: FxHashMap::default(),
            walked: FxHashSet::default(),
            file: (BytePos(1), BytePos(0), LOCAL_CRATE),
        }
    }

    /// Notes the crate of the file `span` is in, when it is not this one.
    pub(crate) fn note(&mut self, span: Span) {
        let data = span.data_untracked();
        if data.is_dummy() {
            return;
        }
        let (start, end, _) = self.file;
        if !(start <= data.lo && data.lo < end) {
            let file = self.tcx.sess.source_map().lookup_source_file(data.lo);
            self.file = (file.start_pos, file.end_position(), file.cnum);
        }
        if self.file.2 != LOCAL_CRATE {
            self.leaks.insert(self.file.2);
        }
    }

    /// Walks an expansion without hashing it, to note the crates of what it was written in.
    fn walk(&mut self, ctxt: SyntaxContext) {
        for (expn, _) in ctxt.marks() {
            self.walk_expansion(expn);
        }
    }

    fn walk_expansion(&mut self, expn: ExpnId) {
        if expn == ExpnId::root() || !self.walked.insert(expn) {
            return;
        }
        if expn.krate != LOCAL_CRATE {
            self.leaks.insert(expn.krate);
        }
        let data = expn.expn_data();
        self.walk_expansion(data.parent);
        for span in [data.call_site, data.def_site] {
            self.note(span);
            self.walk(span.data_untracked().ctxt);
        }
    }

    /// An expansion is hashed by what it is, not by the place of the call, which rustc's `ExpnHash` includes.
    fn expansion(&mut self, expn: ExpnId) -> Fingerprint {
        if expn == ExpnId::root() {
            return Fingerprint::ZERO;
        }
        if let Some(&hash) = self.expansions.get(&expn) {
            return hash;
        }
        if expn.krate != LOCAL_CRATE {
            self.leaks.insert(expn.krate);
        }
        let mut data = expn.expn_data();
        let parent = std::mem::replace(&mut data.parent, ExpnId::root());
        let mut hasher = StableHasher::new();
        self.expansion(parent).stable_hash(self, &mut hasher);
        // The spans in it come back here, without positions.
        data.stable_hash(self, &mut hasher);
        let hash = hasher.finish();
        self.expansions.insert(expn, hash);
        hash
    }

    fn context(&mut self, ctxt: SyntaxContext, hasher: &mut StableHasher) {
        let marks = ctxt.marks();
        marks.len().stable_hash(self, hasher);
        for (expn, transparency) in marks {
            self.expansion(expn).stable_hash(self, hasher);
            transparency.stable_hash(self, hasher);
        }
    }
}

impl StableHashCtxt for Hcx<'_> {
    fn stable_hash_span(&mut self, raw: RawSpan, hasher: &mut StableHasher) {
        let bits = raw.0;
        let span = Span::from_raw_span(RawSpan(bits));
        self.note(span);
        let data = span.data_untracked();
        if self.absolute {
            self.walk(data.ctxt);
            self.inner.stable_hash_span(RawSpan(bits), hasher);
            return;
        }
        self.context(data.ctxt, hasher);
        data.parent.stable_hash(self, hasher);
        data.is_dummy().stable_hash(self, hasher);
    }

    fn def_path_hash(&self, def_id: RawDefId) -> Fingerprint {
        self.inner.def_path_hash(def_id)
    }

    fn stable_hash_controls(&self) -> StableHashControls {
        self.inner.stable_hash_controls()
    }

    fn assert_default_stable_hash_controls(&self, msg: &str) {
        self.inner.assert_default_stable_hash_controls(msg)
    }
}

struct Walk<'tcx> {
    tcx: TyCtxt<'tcx>,
    hcx: Hcx<'tcx>,
    hasher: StableHasher,
    staged_api: bool,
}

impl<'tcx> Walk<'tcx> {
    fn new(tcx: TyCtxt<'tcx>) -> Self {
        let staged_api =
            tcx.features().staged_api() || tcx.sess.opts.unstable_opts.force_unstable_if_unmarked;
        Walk { tcx, hcx: Hcx::new(tcx), hasher: StableHasher::new(), staged_api }
    }

    /// One entry of a table, `encoder.rs` `table_writer().<table>(def_id, value)`.
    fn put<T: StableHash + ?Sized>(&mut self, table: &str, def_id: LocalDefId, value: &T) {
        table.stable_hash(&mut self.hcx, &mut self.hasher);
        self.tcx.def_path_hash(def_id.to_def_id()).stable_hash(&mut self.hcx, &mut self.hasher);
        value.stable_hash(&mut self.hcx, &mut self.hasher);
    }

    /// An entry that a crate above copies into its own code, with the place of its item.
    fn put_absolute<T: StableHash + ?Sized>(&mut self, table: &str, def_id: LocalDefId, value: &T) {
        self.hcx.absolute = true;
        self.put(table, def_id, value);
        self.anchor(def_id);
        let owner = self.tcx.local_def_id_to_hir_id(def_id).owner.def_id;
        // Spans of the body count from their owner.
        self.anchor(owner);
        self.hcx.absolute = false;
    }

    fn anchor(&mut self, def_id: LocalDefId) {
        let span = self.tcx.source_span(def_id);
        let source_map = self.tcx.sess.source_map();
        let (lo, hi) = (source_map.lookup_char_pos(span.lo()), source_map.lookup_char_pos(span.hi()));
        for loc in [lo, hi] {
            loc.file.stable_id.stable_hash(&mut self.hcx, &mut self.hasher);
            (loc.line, loc.col.0).stable_hash(&mut self.hcx, &mut self.hasher);
        }
    }

    /// A crate root field, `encoder.rs` `encode_crate_root`.
    fn root<T: StableHash + ?Sized>(&mut self, field: &str, value: &T) {
        field.stable_hash(&mut self.hcx, &mut self.hasher);
        value.stable_hash(&mut self.hcx, &mut self.hasher);
    }

    /// The order of local definitions is their index in the metadata, through which crates above name them:
    /// `LocalDefsRemapping::new` in `rmeta/mod.rs`. It also covers `def_keys` and `def_path_hashes`.
    fn def_path_table(&mut self) -> Vec<LocalDefId> {
        let tcx = self.tcx;
        let defs = tcx.definitions();
        let start = defs.first_non_det_index().as_usize();
        let total = defs.num_definitions();
        let level = |mut id: LocalDefId| {
            let mut level = 0usize;
            while let Some(parent) = tcx.opt_local_parent(id) {
                level += 1;
                id = parent;
            }
            level
        };
        let id = |index: usize| LocalDefId { local_def_index: index.into() };
        let mut later: Vec<_> =
            (start..total).map(|index| (level(id(index)), defs.def_path_hash(id(index)).local_hash(), index)).collect();
        later.sort_by_key(|&(level, hash, _)| (level, hash));
        let order: Vec<_> = (0..start).chain(later.into_iter().map(|(.., index)| index)).map(id).collect();
        TABLES_OF_DEFINITIONS.stable_hash(&mut self.hcx, &mut self.hasher);
        total.stable_hash(&mut self.hcx, &mut self.hasher);
        for &def_id in &order {
            defs.def_path_hash(def_id).stable_hash(&mut self.hcx, &mut self.hasher);
        }
        order
    }

    fn crate_root(&mut self) {
        let tcx = self.tcx;
        let attrs = tcx.hir_krate_attrs();
        let has = |name: &dyn Fn(&AttributeKind) -> bool| {
            attrs.iter().any(|attr| matches!(attr, Attribute::Parsed(kind) if name(kind)))
        };
        self.root("header.name", &tcx.crate_name(LOCAL_CRATE));
        self.root("header.triple", &tcx.sess.opts.target_triple.tuple());
        self.root("stable_crate_id", &tcx.stable_crate_id(LOCAL_CRATE));
        self.root("required_panic_strategy", &tcx.required_panic_strategy(LOCAL_CRATE));
        self.root("panic_in_drop_strategy", &tcx.sess.opts.unstable_opts.panic_in_drop);
        self.root("edition", &tcx.sess.edition());
        self.root("has_global_allocator", &tcx.has_global_allocator(LOCAL_CRATE));
        self.root("has_alloc_error_handler", &tcx.has_alloc_error_handler(LOCAL_CRATE));
        self.root("has_panic_handler", &tcx.has_panic_handler(LOCAL_CRATE));
        self.root("has_default_lib_allocator", &has(&|kind| matches!(kind, AttributeKind::DefaultLibAllocator)));
        self.root("compiler_builtins", &has(&|kind| matches!(kind, AttributeKind::CompilerBuiltins)));
        self.root("needs_allocator", &has(&|kind| matches!(kind, AttributeKind::NeedsAllocator)));
        self.root("needs_panic_runtime", &has(&|kind| matches!(kind, AttributeKind::NeedsPanicRuntime)));
        self.root("no_builtins", &has(&|kind| matches!(kind, AttributeKind::NoBuiltins)));
        self.root("panic_runtime", &has(&|kind| matches!(kind, AttributeKind::PanicRuntime)));
        self.root("profiler_runtime", &has(&|kind| matches!(kind, AttributeKind::ProfilerRuntime)));
        self.root("symbol_mangling_version", &tcx.sess.opts.get_symbol_mangling_version());
        self.root("specialization_enabled_in", &tcx.specialization_enabled_in(LOCAL_CRATE));

        let items = tcx.externally_implementable_items(LOCAL_CRATE);
        self.root("externally_implementable_items", items);
        // The crate hashes below are part of what the crate says, as rustc checks them when it loads it.
        let deps: Vec<_> = tcx
            .crates(())
            .iter()
            .map(|&cnum| {
                let kind = format!("{:?}", tcx.crate_dep_kind(cnum));
                ((tcx.crate_name(cnum), tcx.crate_hash(cnum)), (tcx.crate_host_hash(cnum), kind, tcx.is_private_dep(cnum)))
            })
            .collect();
        self.root("crate_deps", &deps);
        let formats: Vec<Option<bool>> = tcx
            .dependency_formats(())
            .get(&CrateType::Dylib)
            .map(|formats| {
                formats
                    .iter()
                    .skip(1)
                    .map(|slot| match *slot {
                        Linkage::NotLinked | Linkage::IncludedFromDylib => None,
                        Linkage::Dynamic => Some(true),
                        Linkage::Static => Some(false),
                    })
                    .collect()
            })
            .unwrap_or_default();
        self.root("dylib_dependency_formats", &formats);
        self.root("lib_features", &tcx.lib_features(LOCAL_CRATE).to_sorted_vec());
        let implications: Vec<_> =
            tcx.stability_implications(LOCAL_CRATE).to_sorted_stable_ord().into_iter().map(|(k, v)| (*k, *v)).collect();
        self.root("stability_implications", &implications);
        let lang_items: Vec<_> = tcx.lang_items().iter().filter(|(_, def_id)| def_id.is_local()).collect();
        self.root("lang_items", &lang_items);
        self.root("lang_items_missing", &tcx.lang_items().missing);
        self.root("stripped_cfg_items", tcx.stripped_cfg_items(LOCAL_CRATE));
        let diagnostic_items: Vec<_> = tcx.diagnostic_items(LOCAL_CRATE).name_to_id.iter().collect();
        self.root("diagnostic_items", &diagnostic_items);
        let canonical: Vec<_> = tcx.canonical_symbols(LOCAL_CRATE).iter().map(|cs| (cs.symbol, cs.def_id)).collect();
        self.root("canonical_symbols", &canonical);
        self.root("fake_doc_items", tcx.fake_doc_items(LOCAL_CRATE));
        self.root("native_libraries", tcx.native_libraries(LOCAL_CRATE));
        let foreign_modules: Vec<_> = tcx.foreign_modules(LOCAL_CRATE).values().collect();
        self.root("foreign_modules", &foreign_modules);
        self.root("traits", tcx.traits(LOCAL_CRATE));
        self.impls();
        self.root("incoherent_impls", &tcx.crate_inherent_impls(()).0.incoherent_impls);
        let visualizers: Vec<_> =
            tcx.debugger_visualizers(LOCAL_CRATE).iter().map(|file| file.path_erased()).collect();
        self.root("debugger_visualizers", &visualizers);
        self.root("exportable_items", tcx.exportable_items(LOCAL_CRATE));
        self.root("stable_order_of_exportable_impls", tcx.stable_order_of_exportable_impls(LOCAL_CRATE));
        self.root("exported_non_generic_symbols", tcx.exported_non_generic_symbols(LOCAL_CRATE));
        self.root("exported_generic_symbols", tcx.exported_generic_symbols(LOCAL_CRATE));
        // Both follow from the flags, which the crate hash includes too; they have no `StableHash`.
        self.root("target_modifiers", &format!("{:?}", tcx.sess.opts.gather_target_modifiers()));
        self.root("denied_partial_mitigations", &format!("{:?}", tcx.sess.gather_enabled_denied_partial_mitigations()));
    }

    /// `encode_impls`: trait impls, with the tables it fills on the way.
    fn impls(&mut self) {
        let tcx = self.tcx;
        let mut impls = Vec::new();
        for id in tcx.hir_free_items() {
            let DefKind::Impl { of_trait: true } = tcx.def_kind(id.owner_id) else { continue };
            let local_id = id.owner_id.def_id;
            let header = tcx.impl_trait_header(local_id);
            self.put("impl_trait_header", local_id, &header);
            self.put(
                "impl_is_fully_generic_for_reflection",
                local_id,
                &tcx.impl_is_fully_generic_for_reflection(local_id),
            );
            self.put("defaultness", local_id, &tcx.defaultness(local_id));
            let trait_ref = header.trait_ref.instantiate_identity().skip_norm_wip();
            let self_ty = ty::fast_reject::simplify_type(
                tcx,
                trait_ref.self_ty(),
                ty::fast_reject::TreatParams::InstantiateWithInfer,
            );
            impls.push((trait_ref.def_id, local_id, self_ty));
            let trait_def = tcx.trait_def(trait_ref.def_id);
            if let Ok(mut ancestors) = trait_def.ancestors(tcx, local_id.to_def_id())
                && let Some(rustc_middle::traits::specialization_graph::Node::Impl(parent)) = ancestors.nth(1)
            {
                self.put("impl_parent", local_id, &parent);
            }
            if tcx.is_lang_item(trait_ref.def_id, rustc_attr_ir::LangItem::CoerceUnsized) {
                self.put("coerce_unsized_info", local_id, &tcx.coerce_unsized_info(local_id).unwrap());
            }
        }
        self.root("impls", &impls);
    }

    /// `encode_mir`.
    fn mir(&mut self) {
        let tcx = self.tcx;
        let reachable = tcx.sess.opts.output_types.should_codegen().then(|| tcx.reachable_set(()));
        for &def_id in tcx.mir_keys(()) {
            let (encode_const, encode_opt) = should_encode_mir(tcx, reachable, def_id);
            if encode_opt {
                self.put_absolute("optimized_mir", def_id, tcx.optimized_mir(def_id));
                self.put("cross_crate_inlinable", def_id, &tcx.cross_crate_inlinable(def_id));
                self.put(
                    "closure_saved_names_of_captured_variables",
                    def_id,
                    tcx.closure_saved_names_of_captured_variables(def_id),
                );
            }
            let mut trivial = false;
            if encode_const {
                if let Some(value) = tcx.trivial_const(def_id) {
                    trivial = true;
                    self.put("trivial_const", def_id, &value);
                } else {
                    self.put_absolute("mir_for_ctfe", def_id, tcx.mir_for_ctfe(def_id));
                }
                if let Ok(Some(abstract_const)) = tcx.thir_abstract_const(def_id) {
                    self.put("thir_abstract_const", def_id, &abstract_const);
                }
                if should_encode_const(tcx.def_kind(def_id)) {
                    self.put("mir_const_qualif", def_id, &tcx.mir_const_qualif(def_id));
                    if let Some(body) = tcx.hir_maybe_body_owned_by(def_id) {
                        self.put("rendered_const", def_id, &rustc_metadata::rendered_const(tcx, &body, def_id));
                    }
                }
            }
            if encode_const || encode_opt {
                if !trivial {
                    self.put_absolute("promoted_mir", def_id, tcx.promoted_mir(def_id));
                }
                if tcx.is_coroutine(def_id.to_def_id())
                    && let Some(witnesses) = tcx.mir_coroutine_witnesses(def_id)
                {
                    self.put_absolute("mir_coroutine_witnesses", def_id, witnesses);
                }
            }
        }
        if tcx.sess.opts.output_types.should_codegen()
            && tcx.sess.opts.optimize != OptLevel::No
            && tcx.sess.opts.incremental.is_none()
        {
            for &def_id in tcx.mir_keys(()) {
                if let DefKind::AssocFn | DefKind::Fn = tcx.def_kind(def_id) {
                    self.put("deduced_param_attrs", def_id, tcx.deduced_param_attrs(def_id.to_def_id()));
                }
            }
        }
    }

    /// `encode_def_ids`, in its order.
    fn def_ids(&mut self, order: &[LocalDefId]) {
        let tcx = self.tcx;
        self.module(CRATE_DEF_ID);
        for &local_id in order {
            let def_id = local_id.to_def_id();
            let def_kind = tcx.def_kind(local_id);
            self.put("def_kind", local_id, &def_kind);
            if def_kind == DefKind::AnonConst
                && matches!(
                    tcx.hir_node_by_def_id(local_id),
                    hir::Node::ConstArg(_)
                        | hir::Node::Infer(hir::InferArg { kind: hir::InferArgKind::Const, .. })
                )
            {
                continue;
            }
            if def_kind == DefKind::Field
                && let hir::Node::Field(field) = tcx.hir_node_by_def_id(local_id)
                && let Some(anon) = field.default
            {
                self.put("default_fields", local_id, &anon.def_id.to_def_id());
            }
            if should_encode_span(def_kind) {
                self.put("def_span", local_id, &tcx.def_span(local_id));
            }
            if should_encode_attrs(def_kind) {
                self.attributes(local_id);
            }
            if should_encode_expn_that_defined(def_kind) {
                self.expn_that_defined(local_id);
            }
            if should_encode_span(def_kind)
                && let Some(span) = tcx.def_ident_span(def_id)
            {
                self.put("def_ident_span", local_id, &span);
            }
            if def_kind.has_codegen_attrs() {
                self.put("codegen_fn_attrs", local_id, tcx.codegen_fn_attrs(def_id));
            }
            if should_encode_visibility(def_kind) {
                let vis = tcx.local_visibility(local_id).map_id(|module| module.to_local_def_id());
                self.put("visibility", local_id, &vis);
            }
            if should_encode_stability(def_kind) {
                self.stability(local_id);
            }
            if should_encode_variances(tcx, def_id, def_kind) {
                self.put("variances_of", local_id, tcx.variances_of(def_id));
            }
            if should_encode_fn_sig(def_kind) {
                self.put("fn_sig", local_id, &tcx.fn_sig(def_id));
            }
            if should_encode_generics(def_kind) {
                let generics = tcx.generics_of(def_id);
                self.put("generics_of", local_id, generics);
                self.put("explicit_clauses_of", local_id, &tcx.explicit_clauses_of(def_id));
                self.put("inferred_outlives_of", local_id, tcx.inferred_outlives_of(def_id));
                for param in &generics.own_params {
                    if let ty::GenericParamDefKind::Const { has_default: true, .. } = param.kind {
                        let default = tcx.const_param_default(param.def_id);
                        self.put("const_param_default", param.def_id.expect_local(), &default);
                    }
                }
            }
            if tcx.is_conditionally_const(def_id) {
                self.put("const_conditions", local_id, &tcx.const_conditions(def_id));
            }
            if should_encode_type(tcx, local_id, def_kind) {
                self.put("type_of", local_id, &tcx.type_of(def_id));
            }
            if should_encode_constness(def_kind) {
                self.put("constness", local_id, &tcx.constness(def_id));
            }
            if let DefKind::Fn | DefKind::AssocFn = def_kind {
                self.put("asyncness", local_id, &tcx.asyncness(def_id));
                self.put("fn_arg_idents", local_id, tcx.fn_arg_idents(def_id));
            }
            self.put("intrinsic", local_id, &tcx.intrinsic(def_id));
            if let DefKind::TyParam | DefKind::Trait = def_kind {
                self.put("object_lifetime_default", local_id, &tcx.object_lifetime_default(def_id));
            }
            if let DefKind::Trait | DefKind::TraitAlias = def_kind {
                self.put("trait_def", local_id, tcx.trait_def(def_id));
                self.put("explicit_super_clauses_of", local_id, &tcx.explicit_super_clauses_of(def_id).skip_binder());
                self.put(
                    "explicit_implied_clauses_of",
                    local_id,
                    &tcx.explicit_implied_clauses_of(def_id).skip_binder(),
                );
            }
            if let DefKind::Trait = def_kind {
                let children: Vec<_> =
                    tcx.module_children_local(local_id).iter().map(|child| child.res.def_id()).collect();
                self.put("module_children_non_reexports", local_id, &children);
                if tcx.is_const_trait(def_id) {
                    self.put(
                        "explicit_implied_const_bounds",
                        local_id,
                        &tcx.explicit_implied_const_bounds(def_id).skip_binder(),
                    );
                }
            }
            if let DefKind::Trait | DefKind::Impl { .. } = def_kind {
                let items = tcx.associated_item_def_ids(def_id);
                self.put("associated_item_or_field_def_ids", local_id, items);
                for &item in items {
                    self.assoc_item(item.expect_local());
                }
            }
            if let DefKind::Closure | DefKind::SyntheticCoroutineBody = def_kind
                && let Some(kind) = tcx.coroutine_kind(def_id)
            {
                self.put("coroutine_kind", local_id, &kind);
            }
            if def_kind == DefKind::Closure && tcx.type_of(def_id).skip_binder().is_coroutine_closure() {
                let coroutine = tcx.coroutine_for_closure(def_id);
                self.put("coroutine_for_closure", local_id, &coroutine);
                if tcx.needs_coroutine_by_move_body_def_id(coroutine) {
                    let body = tcx.coroutine_by_move_body_def_id(coroutine);
                    self.put("coroutine_by_move_body_def_id", coroutine.expect_local(), &body);
                }
            }
            if let DefKind::Static { .. } = def_kind
                && !tcx.is_foreign_item(def_id)
            {
                // An error was reported already and fails the build.
                if let Ok(data) = tcx.eval_static_initializer(def_id) {
                    self.put("eval_static_initializer", local_id, &data);
                }
            }
            if let DefKind::Enum | DefKind::Struct | DefKind::Union = def_kind {
                self.adt(local_id);
            }
            if let DefKind::Mod = def_kind {
                self.module(local_id);
            }
            if let DefKind::Macro(_) = def_kind {
                let (_, macro_def, _) = tcx.hir_expect_item(local_id).expect_macro();
                self.put("is_macro_rules", local_id, &macro_def.macro_rules);
                // A macro expands above with the spans and hygiene it was written with.
                self.put_absolute("macro_definition", local_id, &*macro_def.body);
            }
            if let DefKind::TyAlias = def_kind {
                let checked = tcx.type_alias_is_checked(def_id);
                self.put("type_alias_is_checked", local_id, &checked);
                if checked {
                    self.put(
                        "args_known_to_outlive_alias_params",
                        local_id,
                        &tcx.args_known_to_outlive_alias_params(def_id),
                    );
                }
            }
            if let DefKind::OpaqueTy = def_kind {
                self.item_bounds(local_id);
                self.put("opaque_ty_origin", local_id, &tcx.opaque_ty_origin(def_id));
                self.precise_capturing_args(local_id);
                if tcx.is_conditionally_const(def_id) {
                    self.put(
                        "explicit_implied_const_bounds",
                        local_id,
                        &tcx.explicit_implied_const_bounds(def_id).skip_binder(),
                    );
                }
                self.put(
                    "args_known_to_outlive_alias_params",
                    local_id,
                    &tcx.args_known_to_outlive_alias_params(def_id),
                );
            }
            if let DefKind::AssocTy = def_kind
                && !matches!(tcx.associated_item(def_id).container, AssocContainer::TraitImpl(_))
            {
                self.put(
                    "args_known_to_outlive_alias_params",
                    local_id,
                    &tcx.args_known_to_outlive_alias_params(def_id),
                );
            }
            if let DefKind::AnonConst = def_kind {
                self.put("anon_const_kind", local_id, &tcx.anon_const_kind(def_id));
            }
            if let DefKind::Const | DefKind::AssocConst = def_kind {
                self.put("const_of_item", local_id, &tcx.const_of_item(def_id));
            }
            if tcx.impl_method_has_trait_impl_trait_tys(def_id)
                && let Ok(table) = tcx.collect_return_position_impl_trait_in_trait_tys(def_id)
            {
                self.put("collect_return_position_impl_trait_in_trait_tys", local_id, table);
            }
            if let DefKind::Impl { .. } | DefKind::Trait = def_kind {
                self.put(
                    "associated_types_for_impl_traits_in_trait_or_impl",
                    local_id,
                    tcx.associated_types_for_impl_traits_in_trait_or_impl(def_id),
                );
            }
        }
        for (def_id, impls) in &tcx.crate_inherent_impls(()).0.inherent_impls {
            self.put("inherent_impls", *def_id, impls);
        }
        for (def_id, resolutions) in &tcx.resolutions(()).doc_link_resolutions {
            self.put("doc_link_resolutions", def_id.to_local_def_id(), resolutions);
        }
        for (def_id, traits) in &tcx.resolutions(()).doc_link_traits_in_scope {
            self.put("doc_link_traits_in_scope", def_id.to_local_def_id(), traits);
        }
    }

    /// `encode_attrs` with `analyze_attr`.
    fn attributes(&mut self, def_id: LocalDefId) {
        let tcx = self.tcx;
        let exported = tcx.effective_visibilities(()).is_exported(def_id);
        let mut hidden = false;
        let kept: Vec<_> = tcx
            .hir_attrs(tcx.local_def_id_to_hir_id(def_id))
            .iter()
            .filter(|attr| match attr {
                Attribute::Parsed(AttributeKind::DocComment { .. }) => exported,
                Attribute::Parsed(AttributeKind::Doc(doc)) => {
                    hidden |= doc.hidden.is_some();
                    true
                }
                Attribute::Parsed(kind) => kind.encode_cross_crate() == EncodeCrossCrate::Yes,
                Attribute::Tool { .. } | Attribute::DeriveHelper(_) => true,
            })
            .collect();
        self.put("attributes", def_id, &kept);
        self.put("attr_flags", def_id, &hidden);
    }

    /// The expansion an item comes from, by what it is: rustc's `ExpnHash` includes the place of the call.
    fn expn_that_defined(&mut self, def_id: LocalDefId) {
        let expn = self.tcx.expn_that_defined(def_id);
        let hash = self.hcx.expansion(expn);
        self.put("expn_that_defined", def_id, &hash);
    }

    fn stability(&mut self, def_id: LocalDefId) {
        let tcx = self.tcx;
        if self.staged_api {
            if let Some(stability) = tcx.lookup_stability(def_id) {
                self.put("lookup_stability", def_id, &stability);
            }
            if let Some(stability) = tcx.lookup_const_stability(def_id) {
                self.put("lookup_const_stability", def_id, &stability);
            }
            if let Some(stability) = tcx.lookup_default_body_stability(def_id) {
                self.put("lookup_default_body_stability", def_id, &stability);
            }
        }
        if let Some(deprecation) = tcx.lookup_deprecation(def_id.to_def_id()) {
            self.put("lookup_deprecation_entry", def_id, &deprecation);
        }
    }

    /// `encode_info_for_mod`.
    fn module(&mut self, def_id: LocalDefId) {
        let tcx = self.tcx;
        let children = tcx.module_children_local(def_id);
        let own: Vec<_> =
            children.iter().filter(|child| child.reexport_chain.is_empty()).map(|child| child.res.def_id()).collect();
        self.put("module_children_non_reexports", def_id, &own);
        let reexports: Vec<_> = children.iter().filter(|child| !child.reexport_chain.is_empty()).collect();
        self.put("module_children_reexports", def_id, &reexports);
        let ambiguous = tcx.resolutions(()).ambig_module_children.get(&def_id).map_or_default(|v| &v[..]);
        self.put("ambig_module_children", def_id, ambiguous);
    }

    /// `encode_info_for_adt`.
    fn adt(&mut self, def_id: LocalDefId) {
        let tcx = self.tcx;
        let adt = tcx.adt_def(def_id);
        self.put("repr_options", def_id, &adt.repr());
        self.put("params_in_repr", def_id, tcx.params_in_repr(def_id));
        if adt.is_enum() {
            let children: Vec<_> = tcx.module_children_local(def_id).iter().map(|child| child.res.def_id()).collect();
            self.put("module_children_non_reexports", def_id, &children);
        }
        for (index, variant) in adt.variants().iter_enumerated() {
            let variant_id = variant.def_id.expect_local();
            let data = (variant.discr, index, variant.ctor, variant.is_field_list_non_exhaustive());
            self.put("variant_data", variant_id, &data);
            let fields: Vec<_> = variant.fields.iter().map(|field| field.did).collect();
            self.put("associated_item_or_field_def_ids", variant_id, &fields);
            for field in &variant.fields {
                let field_id = field.did.expect_local();
                self.put("safety", field_id, &field.safety);
                self.put("mut_restriction", field_id, &field.mut_restriction);
            }
            if let Some((CtorKind::Fn, ctor)) = variant.ctor {
                self.put("fn_sig", variant_id, &tcx.fn_sig(ctor));
            }
        }
        if let Some(destructor) = tcx.adt_destructor(def_id) {
            self.put("adt_destructor", def_id, &destructor);
        }
        if let Some(destructor) = tcx.adt_async_destructor(def_id) {
            self.put("adt_async_destructor", def_id, &destructor);
        }
    }

    fn item_bounds(&mut self, def_id: LocalDefId) {
        let tcx = self.tcx;
        self.put("explicit_item_bounds", def_id, &tcx.explicit_item_bounds(def_id).skip_binder());
        self.put("explicit_item_self_bounds", def_id, &tcx.explicit_item_self_bounds(def_id).skip_binder());
    }

    fn precise_capturing_args(&mut self, def_id: LocalDefId) {
        if let Some(args) = self.tcx.rendered_precise_capturing_args(def_id) {
            self.put("rendered_precise_capturing_args", def_id, args);
        }
    }

    /// `encode_info_for_assoc_item`.
    fn assoc_item(&mut self, def_id: LocalDefId) {
        let tcx = self.tcx;
        let item = tcx.associated_item(def_id);
        if matches!(item.container, AssocContainer::Trait | AssocContainer::TraitImpl(_)) {
            self.put("defaultness", def_id, &item.defaultness(tcx));
        }
        self.put("assoc_container", def_id, &item.container);
        if let Some(name) = item.opt_name() {
            self.put("opt_item_name", def_id, &name);
        }
        if let AssocContainer::Trait = item.container
            && item.is_type()
        {
            self.item_bounds(def_id);
            if tcx.is_conditionally_const(def_id) {
                self.put(
                    "explicit_implied_const_bounds",
                    def_id,
                    &tcx.explicit_implied_const_bounds(def_id).skip_binder(),
                );
            }
        }
        if let ty::AssocKind::Type { data: ty::AssocTypeData::Rpitit(info) } = item.kind {
            self.put("opt_rpitit_info", def_id, &info);
            if matches!(info, ty::ImplTraitInTraitData::Trait { .. }) {
                self.put("assumed_wf_types_for_rpitit", def_id, tcx.assumed_wf_types_for_rpitit(def_id));
                self.precise_capturing_args(def_id);
            }
        }
    }
}

/// Tables that `def_path_table` hashes as a whole.
const TABLES_OF_DEFINITIONS: &[&str] = &["def_keys", "def_path_hashes"];

/// Crate root fields that follow from what is hashed above, so they need no hashing of their own.
#[cfg(test)]
pub(crate) const DERIVED_ROOT_FIELDS: &[&str] = &[
    // Positions of everything above, and the tables themselves.
    "header",
    "tables",
    "interpret_alloc_index",
    "def_path_hash_map",
    "source_map",
    // Expansions are hashed where a span or an item refers to them.
    "syntax_contexts",
    "expn_data",
    "expn_hashes",
    // A proc-macro crate keeps the byte hash.
    "proc_macro_data",
];

// The `should_encode_*` predicates of `encoder.rs`, which are private there.

fn should_encode_span(def_kind: DefKind) -> bool {
    !matches!(def_kind, DefKind::ForeignMod | DefKind::GlobalAsm | DefKind::TestBinderConstraints)
}

fn should_encode_attrs(def_kind: DefKind) -> bool {
    matches!(
        def_kind,
        DefKind::Mod
            | DefKind::Struct
            | DefKind::Union
            | DefKind::Enum
            | DefKind::Variant
            | DefKind::Trait
            | DefKind::TyAlias
            | DefKind::ForeignTy
            | DefKind::TraitAlias
            | DefKind::AssocTy
            | DefKind::Fn
            | DefKind::Const
            | DefKind::Static { nested: false, .. }
            | DefKind::AssocFn
            | DefKind::AssocConst
            | DefKind::Macro(_)
            | DefKind::Field
            | DefKind::ConstParam
            | DefKind::Impl { .. }
            | DefKind::Use
            | DefKind::Closure
    )
}

fn should_encode_expn_that_defined(def_kind: DefKind) -> bool {
    matches!(
        def_kind,
        DefKind::Mod
            | DefKind::Struct
            | DefKind::Union
            | DefKind::Enum
            | DefKind::Variant
            | DefKind::Trait
            | DefKind::Impl { .. }
    )
}

fn should_encode_visibility(def_kind: DefKind) -> bool {
    matches!(
        def_kind,
        DefKind::Mod
            | DefKind::Struct
            | DefKind::Union
            | DefKind::Enum
            | DefKind::Variant
            | DefKind::Trait
            | DefKind::TyAlias
            | DefKind::ForeignTy
            | DefKind::TraitAlias
            | DefKind::AssocTy
            | DefKind::Fn
            | DefKind::Const
            | DefKind::Static { nested: false, .. }
            | DefKind::Ctor(..)
            | DefKind::AssocFn
            | DefKind::AssocConst
            | DefKind::Macro(..)
            | DefKind::Field
    )
}

fn should_encode_stability(def_kind: DefKind) -> bool {
    !matches!(
        def_kind,
        DefKind::Use
            | DefKind::LifetimeParam
            | DefKind::AnonConst
            | DefKind::GlobalAsm
            | DefKind::Closure
            | DefKind::ExternCrate
            | DefKind::SyntheticCoroutineBody
            | DefKind::TestBinderConstraints
    )
}

fn should_encode_mir(
    tcx: TyCtxt<'_>,
    reachable: Option<&rustc_hir::def_id::LocalDefIdSet>,
    def_id: LocalDefId,
) -> (bool, bool) {
    match tcx.def_kind(def_id) {
        DefKind::Ctor(_, _) => (true, false),
        DefKind::AnonConst | DefKind::AssocConst | DefKind::Const => (true, false),
        DefKind::Closure if tcx.is_coroutine(def_id.to_def_id()) => (false, true),
        DefKind::SyntheticCoroutineBody => (false, true),
        DefKind::AssocFn | DefKind::Fn | DefKind::Closure => {
            let opt = tcx.sess.opts.unstable_opts.always_encode_mir
                || (reachable.is_some_and(|reachable| reachable.contains(&def_id))
                    && (tcx.generics_of(def_id).requires_monomorphization(tcx) || tcx.cross_crate_inlinable(def_id)));
            let opt = opt && !matches!(tcx.constness(def_id), hir::Constness::Const { always: true });
            (tcx.is_const_fn(def_id.to_def_id()), opt)
        }
        _ => (false, false),
    }
}

fn should_encode_variances(tcx: TyCtxt<'_>, def_id: rustc_hir::def_id::DefId, def_kind: DefKind) -> bool {
    match def_kind {
        DefKind::Struct
        | DefKind::Union
        | DefKind::Enum
        | DefKind::OpaqueTy
        | DefKind::Fn
        | DefKind::Ctor(..)
        | DefKind::AssocFn => true,
        DefKind::AssocTy => matches!(tcx.opt_rpitit_info(def_id), Some(ty::ImplTraitInTraitData::Trait { .. })),
        _ => false,
    }
}

fn should_encode_generics(def_kind: DefKind) -> bool {
    !matches!(
        def_kind,
        DefKind::Mod
            | DefKind::ForeignMod
            | DefKind::ConstParam
            | DefKind::Macro(..)
            | DefKind::Use
            | DefKind::LifetimeParam
            | DefKind::GlobalAsm
            | DefKind::ExternCrate
            | DefKind::TestBinderConstraints
    )
}

fn should_encode_type(tcx: TyCtxt<'_>, def_id: LocalDefId, def_kind: DefKind) -> bool {
    match def_kind {
        DefKind::Struct
        | DefKind::Union
        | DefKind::Enum
        | DefKind::Variant
        | DefKind::Ctor(..)
        | DefKind::Field
        | DefKind::Fn
        | DefKind::Const
        | DefKind::Static { nested: false, .. }
        | DefKind::TyAlias
        | DefKind::ForeignTy
        | DefKind::Impl { .. }
        | DefKind::AssocFn
        | DefKind::AssocConst
        | DefKind::Closure
        | DefKind::ConstParam
        | DefKind::AnonConst
        | DefKind::SyntheticCoroutineBody => true,
        DefKind::OpaqueTy => {
            let origin = tcx.local_opaque_ty_origin(def_id);
            !(if let hir::OpaqueTyOrigin::FnReturn { parent, .. } | hir::OpaqueTyOrigin::AsyncFn { parent, .. } =
                origin
                && let hir::Node::TraitItem(trait_item) = tcx.hir_node_by_def_id(parent)
                && let (_, hir::TraitFn::Required(..)) = trait_item.expect_fn()
            {
                true
            } else {
                false
            })
        }
        DefKind::AssocTy => {
            let item = tcx.associated_item(def_id);
            match item.container {
                AssocContainer::InherentImpl | AssocContainer::TraitImpl(_) => true,
                AssocContainer::Trait => item.defaultness(tcx).has_value(),
            }
        }
        DefKind::TyParam => {
            let hir::Node::GenericParam(param) = tcx.hir_node_by_def_id(def_id) else { unreachable!() };
            let hir::GenericParamKind::Type { default, .. } = param.kind else { unreachable!() };
            default.is_some()
        }
        _ => false,
    }
}

fn should_encode_fn_sig(def_kind: DefKind) -> bool {
    matches!(def_kind, DefKind::Fn | DefKind::AssocFn | DefKind::Ctor(_, CtorKind::Fn))
}

fn should_encode_constness(def_kind: DefKind) -> bool {
    matches!(
        def_kind,
        DefKind::Fn | DefKind::AssocFn | DefKind::Closure | DefKind::Ctor(_, CtorKind::Fn) | DefKind::Impl { of_trait: false }
    )
}

fn should_encode_const(def_kind: DefKind) -> bool {
    matches!(def_kind, DefKind::Const | DefKind::AssocConst | DefKind::AnonConst)
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeSet;
    use std::path::PathBuf;

    /// The pinned rustc's own source, which `rustc-dev` installs beside the libraries the shim links.
    fn rmeta_source(file: &str) -> String {
        let sysroot = std::process::Command::new("rustc").args(["--print", "sysroot"]).output().unwrap();
        let sysroot = PathBuf::from(String::from_utf8(sysroot.stdout).unwrap().trim());
        let path = sysroot.join("lib/rustlib/rustc-src/rust/compiler/rustc_metadata/src/rmeta").join(file);
        std::fs::read_to_string(&path).unwrap_or_else(|err| panic!("{}: {err}", path.display()))
    }

    /// The names of `name: Type,` lines whose type passes `kind`.
    fn names_in(block: &str, kind: impl Fn(&str) -> bool) -> BTreeSet<String> {
        block
            .lines()
            .filter_map(|line| {
                let (name, rest) = line.trim().split_once(':')?;
                let ok = name.chars().all(|c| c.is_ascii_lowercase() || c == '_') && kind(rest.trim());
                ok.then(|| name.to_owned())
            })
            .collect()
    }

    fn called(source: &str, function: &str) -> BTreeSet<String> {
        let pattern = format!("{function}(\n");
        let compact = format!("{function}(\"");
        let mut names = BTreeSet::new();
        for (at, _) in source.match_indices(&compact).chain(source.match_indices(&pattern)) {
            let rest = &source[at..];
            let start = rest.find('"').unwrap() + 1;
            let end = start + rest[start..].find('"').unwrap();
            names.insert(rest[start..end].to_owned());
        }
        names
    }

    fn between<'a>(source: &'a str, start: &str, end: &str) -> &'a str {
        let from = source.find(start).unwrap_or_else(|| panic!("no `{start}`"));
        let to = from + source[from..].find(end).unwrap();
        &source[from..to]
    }

    /// A table rustc writes and this does not hash would let a crate above keep code built against other metadata.
    #[test]
    fn every_table_of_the_metadata_is_hashed() {
        let rustc = rmeta_source("mod.rs");
        let tables = names_in(between(&rustc, "define_tables! {", "\n}\n"), |ty| ty.starts_with("Table<"));
        let ours = include_str!("interface_digest.rs");
        let hashed: BTreeSet<_> = called(ours, "put")
            .into_iter()
            .chain(called(ours, "put_absolute"))
            .chain(super::TABLES_OF_DEFINITIONS.iter().map(|name| (*name).to_owned()))
            .collect();
        assert!(tables.len() > 70, "{tables:?}");
        let missing: Vec<_> = tables.difference(&hashed).collect();
        assert!(missing.is_empty(), "tables written by rustc and not hashed: {missing:?}");
        let unknown: Vec<_> = hashed.difference(&tables).collect();
        assert!(unknown.is_empty(), "hashed tables rustc no longer has: {unknown:?}");
    }

    #[test]
    fn every_crate_root_field_is_hashed_or_follows() {
        let rustc = rmeta_source("mod.rs");
        let fields = names_in(between(&rustc, "pub(crate) struct CrateRoot {", "\n}\n"), |ty| ty.ends_with(','));
        let ours = include_str!("interface_digest.rs");
        let mut covered: BTreeSet<_> =
            called(ours, "root").into_iter().map(|name| name.split('.').next().unwrap().to_owned()).collect();
        covered.extend(super::DERIVED_ROOT_FIELDS.iter().map(|name| (*name).to_owned()));
        assert!(fields.len() > 40, "{fields:?}");
        let missing: Vec<_> = fields.difference(&covered).collect();
        assert!(missing.is_empty(), "crate root fields neither hashed nor derived: {missing:?}");
        let unknown: Vec<_> = covered.difference(&fields).collect();
        assert!(unknown.is_empty(), "covered fields rustc no longer has: {unknown:?}");
    }

    /// The conditions here are copies. A changed condition in rustc must be looked at here too.
    #[test]
    fn the_copied_conditions_are_those_of_the_pinned_rustc() {
        let rustc = rmeta_source("encoder.rs");
        let digest = fnv(&[
            between(&rustc, "fn should_encode_span(", "\nimpl<'a, 'tcx> EncodeContext<'a, 'tcx> {"),
            between(&rustc, "    fn encode_def_ids(&mut self) {", "    fn encode_externally_implementable_items("),
            between(&rustc, "    fn encode_info_for_adt(", "    fn encode_stability("),
            between(&rustc, "    fn encode_impls(&mut self)", "    fn encode_incoherent_impls("),
            between(&rustc, "    fn encode_crate_root(&mut self)", "        let total_bytes = self.position();"),
        ]);
        // Update after checking `interface_digest.rs` against the new `encoder.rs`.
        assert_eq!(digest, 4225385888931390707, "encoder.rs changed: compare it with interface_digest.rs, then update this number");
    }

    fn fnv(parts: &[&str]) -> u64 {
        // FNV-1a: stable across Rust versions, unlike `DefaultHasher`.
        let mut hash: u64 = 0xcbf29ce484222325;
        for byte in parts.iter().flat_map(|part| part.bytes()) {
            hash ^= u64::from(byte);
            hash = hash.wrapping_mul(0x100000001b3);
        }
        hash
    }
}
