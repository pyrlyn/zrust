//! Translates the mono items of one codegen unit into a ZRMIR module.
//!
//! Everything here is a lookup or a change of shape. Decisions about code generation belong to `zrust-codegen`.

use std::fmt::{Display, Write};
use std::hash::Hash;
use std::path::PathBuf;

use rustc_abi::CanonAbi;
use rustc_ast::expand::allocator::{
    AllocatorMethod, AllocatorTy, NO_ALLOC_SHIM_IS_UNSTABLE, SpecialAllocatorMethod, default_fn_name, global_fn_name,
};
use rustc_attr_ir::{InlineAttr, LangItem, Linkage, OptimizeAttr, find_attr};
use rustc_codegen_ssa::base::{wants_msvc_seh, wants_wasm_eh};
use rustc_codegen_ssa::debuginfo::type_names;
use rustc_data_structures::fx::{FxHashMap, FxHashSet};
use rustc_hir::def::DefKind;
use rustc_hir::intravisit::{self, Visitor};
use rustc_middle::middle::codegen_fn_attrs::CodegenFnAttrFlags;
use rustc_middle::mir::{AssertKind, BasicBlock, SourceInfo, TerminatorKind, UnwindTerminateReason};
use rustc_middle::mono::{self, CodegenUnit, MonoItemData};
use rustc_middle::ty::layout::ValidityRequirement;
use rustc_middle::ty::{self, TyCtxt, Unnormalized};
use rustc_public::abi as pabi;
use rustc_public::mir::alloc::{AllocId, GlobalAlloc};
use rustc_public::mir::mono::{Instance, InstanceKind, MonoItem, StaticDef};
use rustc_public::mir::{self, Mutability};
use rustc_public::rustc_internal::{internal, stable};
use rustc_public::target::{Endian, MachineInfo, MachineSize};
use rustc_public::ty::{self as pty, RigidTy, Ty, TyKind};
use rustc_public::{CrateDef, CrateDefType};
use rustc_public_bridge::IndexedVal;
use rustc_session::config::{DebugInfo, DebugInfoCompression, EntryFnType, OptLevel};
use rustc_span::def_id::{DefId, LOCAL_CRATE};
use rustc_span::{
    BytePos, DUMMY_SP, FileName, Pos, RemapPathScopeComponents, SourceFile, SourceFileAndLine, SourceFileHashAlgorithm,
    Span, StableSourceFileId, hygiene,
};
use rustc_structures::CrateType;
use rustc_symbol_mangling::mangle_internal_symbol;
use rustc_target::callconv::{self, FnAbi};
use rustc_target::spec::{
    DebuginfoKind, FramePointer, Os, PanicStrategy, RelocModel, StackProbeType, SymbolVisibility, TlsModel,
};

use crate::deferred_names::{self, Deferred};
use crate::zrmir as z;

/// How the modules name their types.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum TypeNaming {
    /// Each type with its name printed, as a dump has it for people and for `zrust-codegen` run on its own.
    Printed,
    /// No type with a name. The code generator reports a type by a placeholder with its id, which
    /// `deferred_names::resolve` replaces: a build prints only the names a report mentions.
    Deferred,
}

/// What encoding one codegen unit finds out that holds for every unit of the crate. Each module has tables of its own
/// (a file is self-contained), but the name of a type and the ABI of a function are the same in all of them, and a
/// crate's units name the same types and call the same functions over and over: printing a type's name is most of
/// what encoding it costs, when names are printed. Valid for one `rustc_public` run, whose handles it holds.
pub struct CrateCache<'tcx> {
    naming: TypeNaming,
    type_names: FxHashMap<Ty, String>,
    /// The ABI of a call of an instance that passes these extra arguments, as `rustc_public` describes it.
    fn_abis: FxHashMap<(ty::Instance<'tcx>, &'tcx ty::List<ty::Ty<'tcx>>), pabi::FnAbi>,
}

impl<'tcx> CrateCache<'tcx> {
    pub fn new(naming: TypeNaming) -> Self {
        CrateCache { naming, type_names: FxHashMap::default(), fn_abis: FxHashMap::default() }
    }
}

/// A module, and the types its placeholders name (none when its names are printed).
pub struct Encoded<'tcx> {
    pub module: z::Module,
    pub names: Deferred<'tcx>,
}

pub fn encode_cgu<'tcx>(tcx: TyCtxt<'tcx>, cgu: &CodegenUnit<'tcx>, cpu: String, cache: &mut CrateCache<'tcx>) -> Encoded<'tcx> {
    let mut encoder = Encoder::new(tcx, cache);
    let mut functions = Vec::new();
    let mut statics = Vec::new();
    for (item, data) in cgu.items_in_deterministic_order(tcx) {
        match stable(item) {
            MonoItem::Fn(instance) => functions.push(encoder.function(instance, &data)),
            MonoItem::Static(def) => statics.push(encoder.static_item(def, &data)),
            MonoItem::GlobalAsm(_) => encoder.unsupported("`global_asm!` is not supported yet"),
        }
    }
    let entry = encoder.entry(cgu);
    encoder.finish(cgu.name().to_string(), cpu, functions, statics, entry, Vec::new())
}

/// Keep std startup out of the private runner stream. Resolve exit by compiler identity so a
/// similarly named local function can never acquire the semantics of process termination.
pub fn for_runner<'tcx>(
    tcx: TyCtxt<'tcx>,
    cgu: &CodegenUnit<'tcx>,
    cpu: String,
) -> (Encoded<'tcx>, Option<z::SymbolId>) {
    let mut cache = CrateCache::new(TypeNaming::Deferred);
    let mut encoder = Encoder::new(tcx, &mut cache);
    let mut functions = Vec::new();
    for (item, data) in cgu.items_in_deterministic_order(tcx) {
        match item {
            mono::MonoItem::Fn(instance) if instance.def_id().is_local() => {
                functions.push(encoder.function(stable(instance), &data));
            }
            mono::MonoItem::Fn(_) => {}
            _ => encoder.unsupported("zrust-run-mir does not support statics or global assembly"),
        }
    }
    let exit = tcx
        .get_diagnostic_item(rustc_span::Symbol::intern("process_exit"))
        .and_then(|id| {
            encoder
                .symbols
                .get(&SymbolKey::Fn(stable(ty::Instance::mono(tcx, id))))
        });
    let entry = encoder.entry(cgu);
    let name = cgu.name().to_string();
    let encoded = encoder.finish(name, cpu, functions, Vec::new(), entry, Vec::new());
    (encoded, exit)
}

/// A library can contain unrelated unsafe code. Inspect the selected bodies in HIR,
/// where an unsafe block still has a boundary even if MIR no longer contains the operation.
struct SafeBody<'tcx>(TyCtxt<'tcx>);

impl<'tcx> Visitor<'tcx> for SafeBody<'tcx> {
    type NestedFilter = rustc_middle::hir::nested_filter::OnlyBodies;

    fn maybe_tcx(&mut self) -> Self::MaybeTyCtxt {
        self.0
    }

    fn visit_block(&mut self, block: &'tcx rustc_hir::Block<'tcx>) {
        if let rustc_hir::BlockCheckMode::UnsafeBlock(_) = block.rules {
            self.0.dcx().span_fatal(
                block.span,
                "zrust-run-mir: unsafe block in selected library code",
            );
        }
        intravisit::walk_block(self, block);
    }
}

pub(super) struct RunnerImport {
    pub slot: usize,
    pub symbol: z::SymbolId,
    pub artifact: Option<PathBuf>,
}

const PARSER_PREDICATE: &str = "parser::is_rust_whitespace";

fn definition_path(tcx: TyCtxt<'_>, id: DefId) -> String {
    format!(
        "{}{}",
        tcx.crate_name(id.krate),
        tcx.def_path(id).to_string_no_crate_verbose()
    )
}

/// The Sized lang item identifies the core crate even when another crate shares
/// its name. Check the primitive inherent impl to exclude same-named trait methods.
fn import_slot(tcx: TyCtxt<'_>, id: DefId) -> Option<usize> {
    match tcx.def_kind(id) {
        DefKind::Fn if !tcx.is_foreign_item(id) => {
            (definition_path(tcx, id) == PARSER_PREDICATE).then_some(0)
        }
        DefKind::AssocFn
            if tcx.lang_items().sized_trait()?.krate == id.krate
                && tcx.crate_name(id.krate).as_str() == "core"
                && tcx.associated_item(id).is_method() =>
        {
            let imp = tcx.inherent_impl_of_assoc(id)?;
            if !tcx
                .type_of(imp)
                .instantiate_identity()
                .skip_norm_wip()
                .is_char()
            {
                return None;
            }
            match tcx.item_name(id).as_str() {
                "is_lowercase" => Some(1),
                "is_uppercase" => Some(2),
                _ => None,
            }
        }
        _ => None,
    }
}

fn check_predicate(tcx: TyCtxt<'_>, id: DefId) {
    let sig = tcx.fn_sig(id).instantiate_identity().skip_norm_wip();
    let attrs = tcx.codegen_fn_attrs(id);
    if !tcx.visibility(id).is_public()
        || tcx.generics_of(id).count() != 0
        || !sig.bound_vars().is_empty()
        || !sig.safety().is_safe()
        || sig.abi() != rustc_abi::ExternAbi::Rust
        || sig.c_variadic()
        || sig.skip_binder().inputs() != [tcx.types.char]
        || !sig.skip_binder().output().is_bool()
        || attrs.flags.contains(CodegenFnAttrFlags::TRACK_CALLER)
        || !attrs.target_features.is_empty()
        || attrs.symbol_name.is_some()
    {
        tcx.dcx().fatal(format!(
            "zrust-run-mir: native import `{}` must be a safe non-generic Rust fn(char) -> bool",
            definition_path(tcx, id)
        ));
    }
}

/// Only the selected call graph and its explicitly requested imports may populate
/// the runner's type, symbol and allocation tables.
pub fn for_library_runner<'tcx>(
    tcx: TyCtxt<'tcx>,
    cgu: &CodegenUnit<'tcx>,
    cpu: String,
    root: &str,
    native: Option<&str>,
) -> (Encoded<'tcx>, Option<z::SymbolId>, Vec<RunnerImport>) {
    let mut cache = CrateCache::new(TypeNaming::Deferred);
    let mut encoder = Encoder::new(tcx, &mut cache);
    let crate_name = tcx.crate_name(LOCAL_CRATE);
    let visible = tcx.effective_visibilities(());
    let selected = tcx
        .hir_free_items()
        .map(|item| item.owner_id.def_id)
        .find(|&id| {
            tcx.def_kind(id) == DefKind::Fn
                && visible.is_directly_public(id)
                && root == definition_path(tcx, id.to_def_id())
        });
    let Some(selected) = selected else {
        encoder.unsupported(format!(
            "zrust-run-mir: no public library function `{root}` in `{crate_name}`"
        ));
    };

    let required: &[usize] = match native {
        None => &[],
        Some(PARSER_PREDICATE) => &[0],
        Some("core-char") => &[1, 2],
        Some(name) => encoder.unsupported(format!("zrust-run-mir: unknown native import `{name}`")),
    };
    let mut imports = [None; 3];
    let mut pending = vec![selected.to_def_id()];
    let mut seen = FxHashSet::default();
    let mut reachable = Vec::new();
    while let Some(id) = pending.pop() {
        if !seen.insert(id) {
            continue;
        }
        if !id.is_local() && native.is_some() {
            let Some(slot) = import_slot(tcx, id).filter(|slot| required.contains(slot)) else {
                encoder.unsupported(format!(
                    "zrust-run-mir: unsupported native import `{}`",
                    definition_path(tcx, id)
                ));
            };
            check_predicate(tcx, id);
            if imports[slot].replace(id).is_some() {
                encoder.unsupported("zrust-run-mir: ambiguous native import");
            }
            continue;
        }
        if !id.is_local() || tcx.def_kind(id) != DefKind::Fn || tcx.generics_of(id).count() != 0 {
            encoder.unsupported(format!(
                "zrust-run-mir: expected a local non-generic function, found `{}`",
                tcx.def_path_str(id)
            ));
        }
        let sig = tcx.fn_sig(id).instantiate_identity().skip_norm_wip();
        if !sig.safety().is_safe() || sig.abi() != rustc_abi::ExternAbi::Rust {
            encoder.unsupported(format!(
                "zrust-run-mir: expected a safe Rust function, found `{}`",
                tcx.def_path_str(id)
            ));
        }
        let Some(hir) = tcx.hir_maybe_body_owned_by(id.expect_local()) else {
            encoder.unsupported(format!(
                "zrust-run-mir: no local body for `{}`",
                tcx.def_path_str(id)
            ));
        };
        SafeBody(tcx).visit_body(hir);
        let instance = ty::Instance::mono(tcx, id);
        let Some(data) = cgu.items().get(&mono::MonoItem::Fn(instance)) else {
            encoder.unsupported(format!(
                "zrust-run-mir: missing local instance `{}`",
                tcx.def_path_str(id)
            ));
        };
        let body = tcx.instance_mir(instance.def);
        if body
            .source_scopes
            .iter()
            .any(|scope| scope.inlined.is_some())
        {
            encoder.unsupported(format!(
                "zrust-run-mir: inlined MIR in `{}` cannot be checked independently",
                tcx.def_path_str(id)
            ));
        }
        for block in body.basic_blocks.iter() {
            let term = block.terminator();
            match &term.kind {
                TerminatorKind::Goto { .. }
                | TerminatorKind::SwitchInt { .. }
                | TerminatorKind::Return => {}
                TerminatorKind::Call { func, .. } => {
                    let Some((callee, _)) = func.const_fn_def() else {
                        tcx.dcx().span_fatal(
                            term.source_info.span,
                            "zrust-run-mir: expected a direct local call",
                        );
                    };
                    pending.push(callee);
                }
                kind => tcx.dcx().span_fatal(
                    term.source_info.span,
                    format!(
                        "zrust-run-mir: unsupported library terminator `{}`",
                        kind.name()
                    ),
                ),
            }
        }
        reachable.push((instance, data));
    }
    // Encoding a call also resolves its ABI and symbol. All reachable edges must be checked first.
    let functions: Vec<_> = reachable
        .into_iter()
        .map(|(instance, data)| encoder.function(stable(instance), data))
        .collect();
    for key in encoder.symbols.ids.keys() {
        let SymbolKey::Fn(instance) = key else {
            encoder.unsupported("zrust-run-mir: static reference in selected library code");
        };
        // Function constants can introduce symbols that no direct call above visited.
        if native.is_some() {
            let target = internal(tcx, *instance);
            let id = target.def_id();
            if !seen.contains(&id) || target != ty::Instance::mono(tcx, id) {
                encoder.unsupported(format!(
                    "zrust-run-mir: unexpected function reference `{}`",
                    definition_path(tcx, id)
                ));
            }
        }
    }
    let mut bindings = Vec::new();
    for &slot in required {
        let Some(id) = imports[slot] else {
            encoder.unsupported(format!(
                "zrust-run-mir: native import slot {slot} is not reachable from `{root}`"
            ));
        };
        let artifact = if slot == 0 {
            let source = tcx.used_crate_source(id.krate);
            let Some(path) = source.rmeta.as_ref().or(source.rlib.as_ref()) else {
                encoder.unsupported("zrust-run-mir: missing parser rmeta or rlib");
            };
            Some(path.clone())
        } else {
            None
        };
        let symbol = encoder.fn_symbol(stable(ty::Instance::mono(tcx, id)));
        bindings.push(RunnerImport {
            slot,
            symbol,
            artifact,
        });
    }
    let symbol = functions[0].symbol;
    let encoded = encoder.finish(
        cgu.name().to_string(),
        cpu,
        functions,
        Vec::new(),
        None,
        Vec::new(),
    );
    (encoded, Some(symbol), bindings)
}

/// The module of the functions the allocator is called through, which rustc asks a code generator to make up when
/// the program is the one to bring them: `methods` is rustc's list of what the module has to route where.
pub fn encode_allocator<'tcx>(
    tcx: TyCtxt<'tcx>,
    name: String,
    cpu: String,
    methods: &[AllocatorMethod],
    cache: &mut CrateCache<'tcx>,
) -> Encoded<'tcx> {
    let mut shims: Vec<_> = methods
        .iter()
        .map(|method| z::AllocatorShim {
            name: mangle_internal_symbol(tcx, &global_fn_name(method.name)),
            forwards_to: Some(mangle_internal_symbol(tcx, &default_fn_name(method.name))),
            params: method.inputs.iter().flat_map(|input| allocator_params(input.ty)).collect(),
            ret: match method.output {
                AllocatorTy::ResultPtr => z::AllocatorReturn::Ptr,
                AllocatorTy::Unit => z::AllocatorReturn::Unit,
                AllocatorTy::Never => z::AllocatorReturn::Never,
                AllocatorTy::Layout | AllocatorTy::Ptr | AllocatorTy::Usize => panic!("an allocator method returns an argument type"),
            },
            special: method.special.map(|special| match special {
                SpecialAllocatorMethod::Alloc => z::FnFlag::Allocator,
                SpecialAllocatorMethod::Dealloc => z::FnFlag::Deallocator,
                SpecialAllocatorMethod::Realloc => z::FnFlag::Reallocator,
                SpecialAllocatorMethod::AllocZeroed => z::FnFlag::AllocatorZeroed,
            }),
        })
        .collect();
    // The symbol code that allocates refers to, so that it only links where a compiler made this module.
    shims.push(z::AllocatorShim {
        name: mangle_internal_symbol(tcx, NO_ALLOC_SHIM_IS_UNSTABLE),
        forwards_to: None,
        params: Vec::new(),
        ret: z::AllocatorReturn::Unit,
        special: None,
    });
    Encoder::new(tcx, cache).finish(name, cpu, Vec::new(), Vec::new(), None, shims)
}

fn allocator_params(ty: AllocatorTy) -> Vec<z::AllocatorParam> {
    match ty {
        // A layout travels as its size and its alignment.
        AllocatorTy::Layout => vec![z::AllocatorParam::Usize, z::AllocatorParam::Usize],
        AllocatorTy::Ptr => vec![z::AllocatorParam::Ptr],
        AllocatorTy::Usize => vec![z::AllocatorParam::Usize],
        AllocatorTy::Never | AllocatorTy::ResultPtr | AllocatorTy::Unit => panic!("an allocator method takes a return type"),
    }
}

/// A table of the module under construction: `K` identifies an entry on the rustc side, the position is its id in the file.
/// The ids come from the order of insertion and the map is only looked up in, never walked, so how it hashes does not
/// show in the module: it hashes as rustc's own tables do, which costs a fraction of the standard library's SipHash.
struct Table<K, V> {
    ids: FxHashMap<K, u32>,
    items: Vec<Option<V>>,
}

impl<K: Hash + Eq, V> Table<K, V> {
    fn new() -> Self {
        Table { ids: FxHashMap::default(), items: Vec::new() }
    }

    fn get(&self, key: &K) -> Option<u32> {
        self.ids.get(key).copied()
    }

    /// Hands out the id before the entry exists, so an entry can refer to itself (a struct holding a pointer to itself).
    fn reserve(&mut self, key: K) -> u32 {
        let id = self.items.len() as u32;
        self.ids.insert(key, id);
        self.items.push(None);
        id
    }

    fn fill(&mut self, id: u32, value: V) {
        self.items[id as usize] = Some(value);
    }

    fn insert(&mut self, key: K, value: V) -> u32 {
        let id = self.reserve(key);
        self.fill(id, value);
        id
    }

    fn finish(self) -> Vec<V> {
        self.items.into_iter().map(|item| item.expect("every reserved entry is filled")).collect()
    }

    fn filled(&self, id: u32) -> &V {
        self.items[id as usize].as_ref().expect("every reserved entry is filled")
    }

    /// Hands every entry to `change` with its key.
    fn for_each_mut(&mut self, mut change: impl FnMut(&K, &mut V)) {
        for (key, &id) in &self.ids {
            change(key, self.items[id as usize].as_mut().expect("every reserved entry is filled"));
        }
    }
}

#[derive(PartialEq, Eq, Hash)]
enum SymbolKey {
    Fn(Instance),
    Static(StaticDef),
}

/// What encoding a body needs to know about the function around it.
struct BodyCx<'a, 'tcx> {
    body: &'a mir::Body,
    /// The same body as rustc holds it, block for block: `rustc_public` does not carry everything over.
    original: &'tcx rustc_middle::mir::Body<'tcx>,
    /// What the body is the code of, which is what the functions inlined into it are generic over.
    instance: ty::Instance<'tcx>,
    track_caller: bool,
}

struct Encoder<'c, 'tcx> {
    tcx: TyCtxt<'tcx>,
    cache: &'c mut CrateCache<'tcx>,
    /// By the file, and without one for the file of a place rustc has no source for.
    files: Table<Option<StableSourceFileId>, z::File>,
    spans: Table<Span, z::Span>,
    namespaces: Table<DefId, z::Namespace>,
    subprograms: Table<ty::Instance<'tcx>, z::Subprogram>,
    types: Table<Ty, z::Type>,
    /// The types the module does not name, by id, under `TypeNaming::Deferred`.
    deferred: Deferred<'tcx>,
    layouts: Table<pabi::Layout, z::Layout>,
    fn_abis: Table<z::FnAbi, z::FnAbi>,
    fn_attrs: Table<z::FnAttrs, z::FnAttrs>,
    instance_abis: FxHashMap<Instance, z::FnAbiId>,
    allocs: Table<AllocId, z::GlobalAlloc>,
    symbols: Table<SymbolKey, z::Symbol>,
    /// The types of the locals of the body being encoded, which the type of a place is worked out from.
    local_tys: Vec<Ty>,
}

impl<'c, 'tcx> Encoder<'c, 'tcx> {
    fn new(tcx: TyCtxt<'tcx>, cache: &'c mut CrateCache<'tcx>) -> Self {
        Encoder {
            tcx,
            cache,
            files: Table::new(),
            spans: Table::new(),
            namespaces: Table::new(),
            subprograms: Table::new(),
            types: Table::new(),
            deferred: Deferred::default(),
            layouts: Table::new(),
            fn_abis: Table::new(),
            fn_attrs: Table::new(),
            instance_abis: FxHashMap::default(),
            allocs: Table::new(),
            symbols: Table::new(),
            local_tys: Vec::new(),
        }
    }

    /// ZRMIR has no "unknown" escape hatch: what the encoder cannot express stops the build instead of being dropped.
    fn unsupported(&self, what: impl Display) -> ! {
        self.tcx.dcx().fatal(format!("zrust: {what}"))
    }

    fn expect<T>(&self, result: Result<T, rustc_public::Error>) -> T {
        result.unwrap_or_else(|error| self.unsupported(error))
    }

    /// The module of everything encoded so far.
    fn finish(
        mut self,
        cgu_name: String,
        cpu: String,
        functions: Vec<z::Function>,
        statics: Vec<z::Static>,
        entry: Option<z::Entry>,
        allocator_shim: Vec<z::AllocatorShim>,
    ) -> Encoded<'tcx> {
        let tcx = self.tcx;
        let sess = tcx.sess;
        self.linkage_names();
        let module = z::Module {
            magic: z::MAGIC,
            version: z::VERSION,
            crate_name: tcx.crate_name(LOCAL_CRATE).to_string(),
            debug: self.debug(&cgu_name),
            cgu_name,
            target: z::Target {
                triple: sess.opts.target_triple.tuple().to_string(),
                llvm_target: rustc_codegen_ssa::back::versioned_llvm_target(sess).to_string(),
                data_layout: sess.target.data_layout.to_string(),
                cpu,
                features: sess.target.features.to_string(),
                relocation_model: match sess.relocation_model() {
                    RelocModel::Static => z::RelocModel::Static,
                    RelocModel::Pic => z::RelocModel::Pic,
                    RelocModel::Pie => z::RelocModel::Pie,
                    RelocModel::DynamicNoPic => z::RelocModel::DynamicNoPic,
                    RelocModel::Ropi => z::RelocModel::Ropi,
                    RelocModel::Rwpi => z::RelocModel::Rwpi,
                    RelocModel::RopiRwpi => z::RelocModel::RopiRwpi,
                },
                tls_model: match sess.tls_model() {
                    TlsModel::GeneralDynamic => z::TlsModel::GeneralDynamic,
                    TlsModel::LocalDynamic => z::TlsModel::LocalDynamic,
                    TlsModel::InitialExec => z::TlsModel::InitialExec,
                    TlsModel::LocalExec => z::TlsModel::LocalExec,
                    TlsModel::Emulated => z::TlsModel::Emulated,
                },
                pointer_width: sess.target.pointer_width.into(),
                c_int_width: sess.target.c_int_width.into(),
                endian: match MachineInfo::target_endianness() {
                    Endian::Little => z::Endian::Little,
                    Endian::Big => z::Endian::Big,
                },
                is_like_darwin: sess.target.is_like_darwin,
            },
            panic_strategy: match sess.panic_strategy() {
                PanicStrategy::Unwind => z::PanicStrategy::Unwind,
                PanicStrategy::Abort => z::PanicStrategy::Abort,
                PanicStrategy::ImmediateAbort => z::PanicStrategy::ImmediateAbort,
            },
            // The targets that unwind through funclets have no landing pads, which is all the code generator builds.
            eh_personality: (!wants_wasm_eh(&sess.target) && !wants_msvc_seh(&sess.target)).then(|| {
                match tcx.lang_items().eh_personality() {
                    Some(item) => tcx.symbol_name(ty::Instance::mono(tcx, item)).name.to_string(),
                    // What rustc's own code generators name when no crate so far has the lang item.
                    None => "rust_eh_personality".to_string(),
                }
            }),
            // A debug crate is compiled by zjit, which writes only unoptimized code, whatever level it asks for.
            opt_level: match if crate::backend::zjit_debug(sess) { OptLevel::No } else { sess.opts.optimize } {
                OptLevel::No => z::OptLevel::None,
                OptLevel::Less => z::OptLevel::Less,
                OptLevel::More => z::OptLevel::More,
                OptLevel::Aggressive => z::OptLevel::Aggressive,
                OptLevel::Size => z::OptLevel::Size,
                OptLevel::SizeMin => z::OptLevel::SizeMin,
            },
            overflow_checks: sess.overflow_checks(),
            default_visibility: match sess.default_visibility() {
                SymbolVisibility::Hidden => z::Visibility::Hidden,
                SymbolVisibility::Protected => z::Visibility::Protected,
                SymbolVisibility::Interposable => z::Visibility::Default,
            },
            unwind_tables: match (sess.must_emit_unwind_tables(), sess.opts.unstable_opts.use_sync_unwind) {
                (false, _) => z::UnwindTables::None,
                (true, Some(true)) => z::UnwindTables::Sync,
                (true, _) => z::UnwindTables::Async,
            },
            frame_pointer: {
                let mut wanted = sess.target.frame_pointer;
                wanted.ratchet(sess.opts.cg.force_frame_pointers);
                match wanted {
                    FramePointer::MayOmit => z::FramePointer::MayOmit,
                    FramePointer::NonLeaf => z::FramePointer::NonLeaf,
                    FramePointer::Always => z::FramePointer::Always,
                }
            },
            stack_probes: {
                let symbol = || mangle_internal_symbol(tcx, "__rust_probestack");
                match sess.target.stack_probes {
                    StackProbeType::None => z::StackProbes::None {},
                    StackProbeType::Inline => z::StackProbes::Inline {},
                    StackProbeType::Call => z::StackProbes::Call { symbol: symbol() },
                    StackProbeType::InlineOrCall { min_llvm_version_for_inline: (major, minor, patch) } => {
                        let min_llvm_version = z::LlvmVersion { major, minor, patch };
                        z::StackProbes::InlineOrCall { min_llvm_version, symbol: symbol() }
                    }
                }
            },
            no_redzone: sess.opts.cg.no_redzone.unwrap_or(sess.target.disable_redzone),
            needs_plt: sess.needs_plt(),
            all_executable: tcx.crate_types().iter().all(|kind| *kind == CrateType::Executable),
            direct_access_external_data: sess.direct_access_external_data(),
            files: self.files.finish(),
            spans: self.spans.finish(),
            namespaces: self.namespaces.finish(),
            subprograms: self.subprograms.finish(),
            types: self.types.finish(),
            layouts: self.layouts.finish(),
            fn_abis: self.fn_abis.finish(),
            fn_attrs: self.fn_attrs.finish(),
            allocs: self.allocs.finish(),
            symbols: self.symbols.finish(),
            functions,
            statics,
            entry,
            allocator_shim,
        };
        Encoded { module, names: self.deferred }
    }

    // Items

    /// The MIR of an instance `rustc_public` has no body for although rustc has one: the constructor of a tuple
    /// struct or of a tuple variant of another crate, used as a function (`.map(Some)`). rustc builds its MIR on
    /// demand, and it is made monomorphic here as `rustc_public` makes the bodies it does have.
    fn body_without_rustc_public(&mut self, instance: Instance) -> mir::Body {
        let tcx = self.tcx;
        let rustc = internal(tcx, instance);
        if !matches!(rustc.def, ty::InstanceKind::Item(def_id) if tcx.is_constructor(def_id)) {
            self.unsupported(format!("`{}` has no MIR body", instance.name()))
        }
        let generic = tcx.instance_mir(rustc.def).clone();
        let mono = rustc.instantiate_mir_and_normalize_erasing_regions(
            tcx,
            ty::TypingEnv::fully_monomorphized(),
            ty::EarlyBinder::bind(tcx, generic),
        );
        stable(&mono)
    }

    fn function(&mut self, instance: Instance, data: &MonoItemData) -> z::Function {
        let body = match instance.body() {
            Some(body) => body,
            None => self.body_without_rustc_public(instance),
        };
        let original = self.tcx.instance_mir(internal(self.tcx, instance).def);
        // Block for block and statement for statement, because each is read from both.
        let same = |(block, rustc): (&mir::BasicBlock, &rustc_middle::mir::BasicBlockData<'_>)| {
            block.statements.len() == rustc.statements.len()
        };
        let blocks = original.basic_blocks.iter();
        if blocks.len() != body.blocks.len() || !body.blocks.iter().zip(blocks).all(same) {
            self.unsupported(format!("`{}` has other blocks in `rustc_public` than in rustc", instance.name()))
        }
        let rustc = internal(self.tcx, instance);
        let cx = BodyCx { body: &body, original, instance: rustc, track_caller: instance.requires_caller_location() };
        z::Function {
            symbol: self.fn_symbol(instance),
            linkage: linkage(data.linkage),
            visibility: visibility(data.visibility),
            track_caller: cx.track_caller,
            subprogram: self.debug_info().then(|| self.subprogram(rustc)),
            body: self.body(&cx),
        }
    }

    fn static_item(&mut self, def: StaticDef, data: &MonoItemData) -> z::Static {
        let init = self.expect(def.eval_initializer());
        let attrs = self.tcx.codegen_fn_attrs(internal(self.tcx, def.def_id()));
        z::Static {
            symbol: self.static_symbol(def),
            linkage: linkage(data.linkage),
            visibility: visibility(data.visibility),
            link_section: attrs.link_section.map(|name| name.to_string()),
            // rustc never sets both.
            used: if attrs.flags.contains(CodegenFnAttrFlags::USED_LINKER) {
                z::Used::Linker
            } else if attrs.flags.contains(CodegenFnAttrFlags::USED_COMPILER) {
                z::Used::Compiler
            } else {
                z::Used::None
            },
            init: self.allocation(&init),
        }
    }

    fn entry(&mut self, cgu: &CodegenUnit<'tcx>) -> Option<z::Entry> {
        let (def_id, EntryFnType::Main { sigpipe }) = self.tcx.entry_fn(())?;
        let main = ty::Instance::mono(self.tcx, def_id);
        // The same rule as rustc_codegen_ssa: the entry wrapper lives next to a local `main`, or in the primary unit
        // when `main` is re-exported from another crate.
        let here = if def_id.is_local() { cgu.contains_item(&mono::MonoItem::Fn(main)) } else { cgu.is_primary() };
        if !here {
            return None;
        }

        let tcx = self.tcx;
        let target = &tcx.sess.target;
        // The one entry point there is a recipe for: `int main(int argc, char **argv)`.
        if target.os == Os::Uefi || !target.main_needs_argc_argv || target.entry_abi != CanonAbi::C {
            self.unsupported("the entry point of this target is not supported yet")
        }
        // The runtime is started by the `start` lang item, which is generic over what `main` returns. `main` has no
        // arguments, so nothing in its signature is bound late.
        let returned = tcx.fn_sig(def_id).no_bound_vars().unwrap().output().no_bound_vars().unwrap();
        let env = ty::TypingEnv::fully_monomorphized();
        let returned = tcx.normalize_erasing_regions(env, Unnormalized::new_wip(returned));
        let start = tcx.require_lang_item(LangItem::Start, DUMMY_SP);
        let start = ty::Instance::expect_resolve(tcx, env, start, tcx.mk_args(&[returned.into()]), DUMMY_SP);
        Some(z::Entry {
            name: target.entry_name.to_string(),
            main: self.fn_symbol(stable(main)),
            start: self.fn_symbol(stable(start)),
            sigpipe,
        })
    }

    fn fn_symbol(&mut self, instance: Instance) -> z::SymbolId {
        let key = SymbolKey::Fn(instance);
        if let Some(id) = self.symbols.get(&key) {
            return id;
        }
        let abi = self.instance_abi(instance);
        let attrs = self.fn_attrs(instance);
        self.symbols.insert(key, z::Symbol { name: instance.mangled_name(), kind: z::SymbolKind::Fn { abi, attrs } })
    }

    /// What the attributes of an item say about the code of an instance of it.
    fn fn_attrs(&mut self, instance: Instance) -> z::FnAttrsId {
        let tcx = self.tcx;
        let def = internal(tcx, instance).def;
        let attrs = tcx.codegen_instance_attrs(def);
        let flags = [
            (CodegenFnAttrFlags::COLD, z::FnFlag::Cold),
            (CodegenFnAttrFlags::FFI_PURE, z::FnFlag::FfiPure),
            (CodegenFnAttrFlags::FFI_CONST, z::FnFlag::FfiConst),
            (CodegenFnAttrFlags::ALLOCATOR, z::FnFlag::Allocator),
            (CodegenFnAttrFlags::ALLOCATOR_ZEROED, z::FnFlag::AllocatorZeroed),
            (CodegenFnAttrFlags::REALLOCATOR, z::FnFlag::Reallocator),
            (CodegenFnAttrFlags::DEALLOCATOR, z::FnFlag::Deallocator),
            (CodegenFnAttrFlags::NO_BUILTINS, z::FnFlag::NoBuiltins),
        ];
        let value = z::FnAttrs {
            inline: match attrs.inline {
                InlineAttr::None => z::InlineAttr::None,
                InlineAttr::Hint => z::InlineAttr::Hint,
                InlineAttr::Always => z::InlineAttr::Always,
                InlineAttr::Force { .. } => z::InlineAttr::Force,
                InlineAttr::Never => z::InlineAttr::Never,
            },
            requires_inline: def.requires_inline(tcx),
            optimize: match attrs.optimize {
                OptimizeAttr::Default => z::OptimizeAttr::Default,
                OptimizeAttr::DoNotOptimize => z::OptimizeAttr::None,
                OptimizeAttr::Size => z::OptimizeAttr::Size,
                OptimizeAttr::Speed => z::OptimizeAttr::Speed,
            },
            flags: flags.into_iter().filter_map(|(flag, name)| attrs.flags.contains(flag).then_some(name)).collect(),
            alloc_zeroed_variant: find_attr!(tcx, def.def_id(), RustcAllocatorZeroedVariant { name } => name)
                .map(|name| mangle_internal_symbol(tcx, name.as_str())),
            target_features: attrs.target_features.iter().map(|feature| feature.name.to_string()).collect(),
            alignment: attrs.alignment.map(|align| align.bytes()),
            link_section: attrs.link_section.map(|name| name.to_string()),
        };
        match self.fn_attrs.get(&value) {
            Some(id) => id,
            None => self.fn_attrs.insert(value.clone(), value),
        }
    }

    fn static_symbol(&mut self, def: StaticDef) -> z::SymbolId {
        let key = SymbolKey::Static(def);
        if let Some(id) = self.symbols.get(&key) {
            return id;
        }
        let def_id = internal(self.tcx, def.def_id());
        let name = Instance::from(def).mangled_name();
        // The static then holds the address of the symbol, null where nothing defines it, and is not at the symbol
        // itself, which is all a symbol says here.
        if self.tcx.codegen_fn_attrs(def_id).import_linkage.is_some() {
            self.unsupported(format!("the foreign static `{name}` has a `#[linkage]`, which is not supported yet"))
        }
        let thread_local = self.tcx.is_thread_local_static(def_id);
        self.symbols.insert(key, z::Symbol { name, kind: z::SymbolKind::Static { thread_local } })
    }

    // Spans

    fn span(&mut self, span: Span) -> z::SpanId {
        if let Some(id) = self.spans.get(&span) {
            return id;
        }
        let value = if span.is_dummy() {
            let unknown = || z::File { name: "<unknown>".to_string(), directory: String::new(), hash: None };
            let file = match self.files.get(&None) {
                Some(id) => id,
                None => self.files.insert(None, unknown()),
            };
            z::Span { file, start_line: 0, start_col: 0, end_line: 0, end_col: 0 }
        } else {
            let (file, start_line, start_col) = self.position(span.lo());
            let (_, end_line, end_col) = self.position(span.hi());
            z::Span { file, start_line, start_col, end_line, end_col }
        };
        self.spans.insert(span, value)
    }

    /// Where a position is, counted as rustc's debug info counts (`lookup_debug_loc`): lines from 1, columns in bytes
    /// from 1, and zeros where the file has no such line.
    fn position(&mut self, pos: BytePos) -> (z::FileId, u32, u32) {
        match self.tcx.sess.source_map().lookup_line(pos) {
            Ok(SourceFileAndLine { sf, line }) => {
                let col = (sf.relative_position(pos) - sf.lines()[line]).to_u32() + 1;
                (self.file(&sf), line as u32 + 1, col)
            }
            Err(sf) => (self.file(&sf), 0, 0),
        }
    }

    /// A source file under the name rustc's debug info gives it (`file_metadata`).
    fn file(&mut self, file: &SourceFile) -> z::FileId {
        let key = Some(file.stable_id);
        if let Some(id) = self.files.get(&key) {
            return id;
        }
        let (directory, name) = match &file.name {
            FileName::Real(name) => {
                let (working_dir, path) = name.embeddable_name(RemapPathScopeComponents::DEBUGINFO);
                let (directory, name) = match path.strip_prefix(working_dir) {
                    Ok(relative) => (working_dir.to_string_lossy().into_owned(), relative),
                    Err(_) => (String::new(), path),
                };
                (directory, name.to_string_lossy().into_owned())
            }
            other => (String::new(), other.display(RemapPathScopeComponents::DEBUGINFO).to_string()),
        };
        // A strict debug crate is left alone when only bodies below it changed (`interface_hash.rs`): the checksum it
        // has of a file of another crate would then be an old one, and a debugger would doubt the right source.
        let own = !file.is_imported() || !crate::backend::zjit_debug(self.tcx.sess);
        let kind = match file.src_hash.kind {
            _ if !own => None,
            SourceFileHashAlgorithm::Md5 => Some(z::HashKind::Md5),
            SourceFileHashAlgorithm::Sha1 => Some(z::HashKind::Sha1),
            SourceFileHashAlgorithm::Sha256 => Some(z::HashKind::Sha256),
            // Not a checksum DWARF has a name for.
            SourceFileHashAlgorithm::Blake3 => None,
        };
        let hash = kind.map(|kind| z::FileHash { kind, value: hex(file.src_hash.hash_bytes()) });
        self.files.insert(key, z::File { name, directory, hash })
    }

    // Debug info

    fn debug_info(&self) -> bool {
        self.tcx.sess.opts.debuginfo != DebugInfo::None
    }

    /// What the module tells a debugger about itself (rustc's `build_compile_unit_di_node`).
    fn debug(&self, unit: &str) -> Option<z::Debug> {
        let tcx = self.tcx;
        let sess = tcx.sess;
        let level = match sess.opts.debuginfo {
            DebugInfo::None => return None,
            DebugInfo::LineDirectivesOnly => z::DebugLevel::LineDirectivesOnly,
            DebugInfo::LineTablesOnly => z::DebugLevel::LineTablesOnly,
            DebugInfo::Limited => z::DebugLevel::Limited,
            DebugInfo::Full => z::DebugLevel::Full,
        };
        if sess.target.debuginfo_kind == DebuginfoKind::Pdb {
            self.unsupported("debug info for a target that takes it as CodeView is not supported yet")
        }
        let (split, kind) = (sess.split_debuginfo(), sess.opts.unstable_opts.split_dwarf_kind);
        let outputs = tcx.output_filenames(());
        if sess.target_can_use_split_dwarf() && outputs.split_dwarf_path(split, kind, unit).is_some() {
            self.unsupported("split DWARF is not supported yet")
        }
        let options = &sess.opts.unstable_opts;
        let compressed = options.debuginfo_compression != DebugInfoCompression::None;
        if options.embed_source || options.debuginfo_for_profiling || compressed {
            let flags = "`-Z embed-source`, `-Z debuginfo-for-profiling` and `-Z debuginfo-compression`";
            self.unsupported(format!("{flags} are not supported yet"))
        }
        let remapped = RemapPathScopeComponents::DEBUGINFO;
        // Not a file that exists: the name of the crate's source with the unit's after it, which keeps the units of
        // one crate apart for the linkers and debuggers that go by the name.
        let mut name = match sess.local_crate_source_file() {
            Some(source) => source.path(remapped).to_path_buf(),
            None => PathBuf::from(tcx.crate_name(LOCAL_CRATE).as_str()),
        };
        name.push("@");
        name.push(unit);
        Some(z::Debug {
            level,
            dwarf_version: sess.dwarf_version(),
            producer: format!("clang LLVM (rustc version {})", sess.cfg_version),
            unit_name: name.to_string_lossy().into_owned(),
            directory: sess.source_map().working_dir().path(remapped).to_string_lossy().into_owned(),
            split_inlining: sess.opts.unstable_opts.split_dwarf_inlining,
        })
    }

    /// One step of the path an item is found by, which is what a debugger groups functions under.
    fn namespace(&mut self, def_id: DefId) -> z::NamespaceId {
        if let Some(id) = self.namespaces.get(&def_id) {
            return id;
        }
        let parent = self.tcx.def_key(def_id).parent.map(|index| self.namespace(DefId { krate: def_id.krate, index }));
        let mut name = String::new();
        type_names::push_item_name(self.tcx, def_id, false, &mut name);
        self.namespaces.insert(def_id, z::Namespace { name, parent })
    }

    /// What a debugger is told about a function, whether its code is here as a function or inlined into one
    /// (rustc's `dbg_scope_fn`).
    fn subprogram(&mut self, instance: ty::Instance<'tcx>) -> z::SubprogramId {
        if let Some(id) = self.subprograms.get(&instance) {
            return id;
        }
        let tcx = self.tcx;
        let env = ty::TypingEnv::fully_monomorphized();
        let def_id = instance.def_id();
        let mut name = String::new();
        type_names::push_item_name(tcx, def_id, false, &mut name);
        let args = instance.args.truncate_to(tcx, tcx.generics_of(tcx.typeck_root_def_id(def_id)));
        type_names::push_generic_args(tcx, tcx.normalize_erasing_regions(env, Unnormalized::new_wip(args)), &mut name);
        // A method of a type is under the type, anything else under what it is written in.
        let of_type = tcx.inherent_impl_of_assoc(def_id).and_then(|imp| {
            match tcx.instantiate_and_normalize_erasing_regions(instance.args, env, tcx.type_of(imp)).kind() {
                ty::Adt(adt, ..) if !adt.is_box() => Some(adt.did()),
                _ => None,
            }
        });
        let written_in = tcx.def_key(def_id).parent.map(|index| DefId { krate: def_id.krate, index });
        let Some(scope) = of_type.or(written_in) else {
            self.unsupported(format!("debug info for `{instance}`, which is written in nothing"))
        };
        let abi = match tcx.fn_abi_of_instance(env.as_query_input((instance, ty::List::empty()))) {
            Ok(abi) => abi,
            Err(error) => self.unsupported(format!("cannot compute the ABI of `{instance}`: {error:?}")),
        };
        let value = z::Subprogram {
            name,
            // Said by `linkage_names` once the module has all its symbols.
            linkage_name: z::LinkageName::Text { name: String::new() },
            namespace: self.namespace(scope),
            span: self.span(tcx.def_span(def_id)),
            local_to_unit: !tcx.is_reachable_non_generic(def_id),
            no_return: abi.ret.layout.is_uninhabited(),
            main: tcx.entry_fn(()).is_some_and(|(main, _)| main == def_id),
        };
        self.subprograms.insert(instance, value)
    }

    /// Says the linkage name of every subprogram, which waits for the last symbol of the module: most subprograms are
    /// of a function the module defines or calls, whose mangled name (270 bytes on average) its symbol already holds.
    /// Such a subprogram refers to the symbol, and the others spell their name out.
    fn linkage_names(&mut self) {
        let tcx = self.tcx;
        let symbols = &self.symbols;
        self.subprograms.for_each_mut(|&instance, subprogram| {
            let name = tcx.symbol_name(instance).name;
            subprogram.linkage_name = match symbols.get(&SymbolKey::Fn(stable(instance))) {
                // Compared and not assumed equal: the symbol was named through `rustc_public`.
                Some(symbol) if symbols.filled(symbol).name == name => z::LinkageName::Symbol { id: symbol },
                _ => z::LinkageName::Text { name: name.to_string() },
            };
        });
    }

    /// The scopes of a body: rustc's, which say where the code of a statement was written and what it was inlined
    /// from. Only debug info needs them.
    fn scopes(&mut self, cx: &BodyCx<'_, 'tcx>) -> Vec<z::Scope> {
        if !self.debug_info() {
            return Vec::new();
        }
        let tcx = self.tcx;
        let env = ty::TypingEnv::fully_monomorphized();
        cx.original
            .source_scopes
            .iter()
            .map(|scope| z::Scope {
                span: self.span(scope.span),
                parent: scope.parent_scope.map(|parent| parent.as_u32()),
                inlined: scope.inlined.map(|(callee, call_site)| {
                    // The MIR names the callee as generic as the function it was inlined into.
                    let callee = ty::EarlyBinder::bind(tcx, callee);
                    let callee = cx.instance.instantiate_mir_and_normalize_erasing_regions(tcx, env, callee);
                    z::Inlined { callee: self.subprogram(callee), call_site: self.span(written(cx, call_site)) }
                }),
            })
            .collect()
    }

    /// Where a statement or a terminator was written, and the scope it is in when debug info asks.
    fn source_info(&mut self, cx: &BodyCx<'_, 'tcx>, info: SourceInfo) -> (z::SpanId, Option<z::ScopeId>) {
        (self.span(written(cx, info.span)), self.debug_info().then(|| info.scope.as_u32()))
    }

    // Types and layouts

    fn ty(&mut self, ty: Ty) -> z::TypeId {
        if let Some(id) = self.types.get(&ty) {
            return id;
        }
        let id = self.types.reserve(ty);
        let name = match self.cache.naming {
            TypeNaming::Printed => Some(self.type_name(ty)),
            TypeNaming::Deferred => {
                self.deferred.push(id, internal(self.tcx, ty));
                None
            }
        };
        // rustc refuses a layout only for types no value of which exists at run time (too large, for one).
        let layout = ty.layout().ok().map(|layout| self.layout(layout));
        let kind = self.ty_kind(ty);
        self.types.fill(id, z::Type { name, layout, kind });
        id
    }

    fn type_name(&mut self, ty: Ty) -> String {
        if let Some(name) = self.cache.type_names.get(&ty) {
            return name.clone();
        }
        let name = deferred_names::print(internal(self.tcx, ty));
        self.cache.type_names.insert(ty, name.clone());
        name
    }

    fn ty_kind(&mut self, ty: Ty) -> z::TypeKind {
        let TyKind::RigidTy(rigid) = ty.kind() else {
            let name = self.type_name(ty);
            self.unsupported(format!("type `{name}` is not monomorphic"))
        };
        match rigid {
            RigidTy::Bool => z::TypeKind::Bool {},
            RigidTy::Char => z::TypeKind::Char {},
            RigidTy::Never => z::TypeKind::Never {},
            RigidTy::Str => z::TypeKind::Str {},
            RigidTy::Int(width) => z::TypeKind::Int {
                width: match width {
                    pty::IntTy::Isize => z::IntWidth::Isize,
                    pty::IntTy::I8 => z::IntWidth::I8,
                    pty::IntTy::I16 => z::IntWidth::I16,
                    pty::IntTy::I32 => z::IntWidth::I32,
                    pty::IntTy::I64 => z::IntWidth::I64,
                    pty::IntTy::I128 => z::IntWidth::I128,
                },
            },
            RigidTy::Uint(width) => z::TypeKind::Uint {
                width: match width {
                    pty::UintTy::Usize => z::UintWidth::Usize,
                    pty::UintTy::U8 => z::UintWidth::U8,
                    pty::UintTy::U16 => z::UintWidth::U16,
                    pty::UintTy::U32 => z::UintWidth::U32,
                    pty::UintTy::U64 => z::UintWidth::U64,
                    pty::UintTy::U128 => z::UintWidth::U128,
                },
            },
            RigidTy::Float(width) => z::TypeKind::Float {
                width: match width {
                    pty::FloatTy::F16 => z::FloatWidth::F16,
                    pty::FloatTy::F32 => z::FloatWidth::F32,
                    pty::FloatTy::F64 => z::FloatWidth::F64,
                    pty::FloatTy::F128 => z::FloatWidth::F128,
                },
            },
            RigidTy::Adt(def, args) => {
                let kind = match def.kind() {
                    pty::AdtKind::Struct => z::AdtKind::Struct,
                    pty::AdtKind::Enum => z::AdtKind::Enum,
                    pty::AdtKind::Union => z::AdtKind::Union,
                };
                let variants = def
                    .variants_iter()
                    .map(|variant| z::Variant {
                        name: variant.name(),
                        // rustc only defines discriminants for enums.
                        discr: match kind {
                            z::AdtKind::Enum => def.discriminant_for_variant(variant.idx()).val,
                            z::AdtKind::Struct | z::AdtKind::Union => 0,
                        },
                        fields: variant
                            .fields()
                            .iter()
                            .map(|field| z::Field { name: field.name.clone(), ty: self.ty(field.ty_with_args(&args)) })
                            .collect(),
                    })
                    .collect();
                // How far `#[repr(packed)]` lowers the alignment of the fields, which decides where an unsized last
                // field starts and how large a value with it is.
                let repr = internal(self.tcx, def).repr();
                let pack = repr.pack.map(|align| align.bytes());
                // The lanes as rustc's own code generators find them: from the type, since the layout of a packed
                // vector whose lane count is no power of two is that of an aggregate. A type rustc lays out is a
                // well-formed vector, and only such a type has a value an operation may be done on.
                let simd = (repr.simd() && ty.layout().is_ok()).then(|| {
                    let (count, element) = internal(self.tcx, ty).simd_size_and_type(self.tcx);
                    z::SimdLanes { element: self.ty(stable(element)), count }
                });
                z::TypeKind::Adt { name: def.name(), kind, variants, pack, simd }
            }
            RigidTy::Foreign(def) => z::TypeKind::Foreign { name: def.name() },
            RigidTy::Array(elem, len) => {
                z::TypeKind::Array { elem: self.ty(elem), len: self.expect(len.eval_target_usize()) }
            }
            RigidTy::Pat(base, _) => z::TypeKind::Pat { base: self.ty(base) },
            RigidTy::Slice(elem) => z::TypeKind::Slice { elem: self.ty(elem) },
            RigidTy::RawPtr(pointee, mutability) => {
                z::TypeKind::RawPtr { pointee: self.ty(pointee), mutable: is_mut(mutability) }
            }
            RigidTy::Ref(_, pointee, mutability) => {
                z::TypeKind::Ref { pointee: self.ty(pointee), mutable: is_mut(mutability) }
            }
            RigidTy::FnDef(def, _) => z::TypeKind::FnDef { name: def.name() },
            RigidTy::FnPtr(_) => z::TypeKind::FnPtr {},
            RigidTy::Closure(def, _) => z::TypeKind::Closure { name: def.name() },
            RigidTy::Coroutine(def, _) => z::TypeKind::Coroutine { name: def.name() },
            RigidTy::CoroutineClosure(def, _) => z::TypeKind::CoroutineClosure { name: def.name() },
            RigidTy::CoroutineWitness(def, _) => z::TypeKind::CoroutineWitness { name: def.name() },
            RigidTy::Dynamic(..) => z::TypeKind::Dynamic {},
            RigidTy::Tuple(fields) => z::TypeKind::Tuple { fields: fields.into_iter().map(|field| self.ty(field)).collect() },
        }
    }

    fn layout(&mut self, layout: pabi::Layout) -> z::LayoutId {
        if let Some(id) = self.layouts.get(&layout) {
            return id;
        }
        let shape = layout.shape();
        let repr = match shape.value_repr {
            pabi::ValueRepr::Scalar(scalar) => z::ValueRepr::Scalar { scalar: self.scalar(scalar) },
            pabi::ValueRepr::ScalarPair { a, b, b_offset } => {
                z::ValueRepr::ScalarPair { a: self.scalar(a), b: self.scalar(b), b_offset: bytes(b_offset) }
            }
            pabi::ValueRepr::Vector { element, count } => z::ValueRepr::Vector { element: self.scalar(element), count },
            pabi::ValueRepr::ScalableVector { .. } => self.unsupported("scalable vector types are not supported yet"),
            pabi::ValueRepr::Aggregate { sized } => z::ValueRepr::Aggregate { sized },
        };
        let fields = match shape.fields {
            pabi::FieldsShape::Primitive => z::FieldsShape::Primitive {},
            pabi::FieldsShape::Union(count) => z::FieldsShape::Union { count: count.get() as u64 },
            pabi::FieldsShape::Array { stride, count } => z::FieldsShape::Array { stride: bytes(stride), count },
            pabi::FieldsShape::Arbitrary { offsets } => z::FieldsShape::Arbitrary { offsets: offsets_in_bytes(offsets) },
        };
        let variants = match shape.variants {
            pabi::VariantsShape::Empty => z::VariantsShape::Empty {},
            pabi::VariantsShape::Single { index } => z::VariantsShape::Single { index: index.to_index() as u32 },
            pabi::VariantsShape::Multiple { tag, tag_encoding, tag_field, variants } => z::VariantsShape::Multiple {
                tag: self.scalar(tag),
                tag_encoding: match tag_encoding {
                    pabi::TagEncoding::Direct => z::TagEncoding::Direct {},
                    pabi::TagEncoding::Niche { untagged_variant, niche_variants, niche_start } => z::TagEncoding::Niche {
                        untagged_variant: untagged_variant.to_index() as u32,
                        first_niche_variant: niche_variants.start().to_index() as u32,
                        last_niche_variant: niche_variants.end().to_index() as u32,
                        niche_start,
                    },
                },
                tag_field: tag_field as u32,
                variants: variants
                    .into_iter()
                    .map(|variant| z::VariantLayout { offsets: offsets_in_bytes(variant.offsets) })
                    .collect(),
            },
        };
        // `rustc_public` leaves this out of the shape.
        let uninhabited = internal(self.tcx, layout).is_uninhabited();
        self.layouts.insert(
            layout,
            z::Layout { size: bytes(shape.size), align: shape.abi_align, uninhabited, repr, fields, variants },
        )
    }

    fn scalar(&self, scalar: pabi::Scalar) -> z::Scalar {
        let (value, valid_range) = match scalar {
            pabi::Scalar::Initialized { value, valid_range } => {
                (value, Some(z::WrappingRange { start: valid_range.start, end: valid_range.end }))
            }
            pabi::Scalar::Union { value } => (value, None),
        };
        let primitive = match value {
            pabi::Primitive::Bool => z::Primitive::Bool {},
            pabi::Primitive::Int { length, signed } => z::Primitive::Int { bits: length.bits() as u32, signed },
            pabi::Primitive::Float { length } => z::Primitive::Float {
                format: match length {
                    pabi::FloatLength::F16 => z::FloatFormat::F16,
                    pabi::FloatLength::F16B => z::FloatFormat::F16b,
                    pabi::FloatLength::F32 => z::FloatFormat::F32,
                    pabi::FloatLength::F64 => z::FloatFormat::F64,
                    pabi::FloatLength::X87F80 => z::FloatFormat::X87F80,
                    pabi::FloatLength::F128 => z::FloatFormat::F128,
                    pabi::FloatLength::PpcF128 => z::FloatFormat::PpcF128,
                },
            },
            pabi::Primitive::Pointer(space) => z::Primitive::Pointer { address_space: space.0 },
        };
        z::Scalar { primitive, valid_range }
    }

    // Function ABIs

    fn instance_abi(&mut self, instance: Instance) -> z::FnAbiId {
        if let Some(id) = self.instance_abis.get(&instance) {
            return *id;
        }
        let id = self.abi_of_instance(internal(self.tcx, instance), ty::List::empty());
        self.instance_abis.insert(instance, id);
        id
    }

    /// The ABI of a call of `instance` that passes `extra` after the arguments its signature names.
    fn abi_of_instance(&mut self, instance: ty::Instance<'tcx>, extra: &'tcx ty::List<ty::Ty<'tcx>>) -> z::FnAbiId {
        let env = ty::TypingEnv::fully_monomorphized();
        let original = match self.tcx.fn_abi_of_instance(env.as_query_input((instance, extra))) {
            Ok(abi) => abi,
            Err(error) => self.unsupported(format!("cannot compute the ABI of `{instance}`: {error:?}")),
        };
        let abi = match self.cache.fn_abis.get(&(instance, extra)) {
            Some(abi) => abi.clone(),
            None => {
                let abi: pabi::FnAbi = stable(original);
                self.cache.fn_abis.insert((instance, extra), abi.clone());
                abi
            }
        };
        self.encode_fn_abi(original, &abi)
    }

    /// rustc's own ABI and not the one of `rustc_public`, which does not say whether the callee can unwind.
    fn fn_abi(&mut self, original: &FnAbi<'tcx, ty::Ty<'tcx>>) -> z::FnAbiId {
        let abi: pabi::FnAbi = stable(original);
        self.encode_fn_abi(original, &abi)
    }

    /// `abi` is `original` as `rustc_public` describes it.
    fn encode_fn_abi(&mut self, original: &FnAbi<'tcx, ty::Ty<'tcx>>, abi: &pabi::FnAbi) -> z::FnAbiId {
        let value = z::FnAbi {
            conv: call_conv(abi.conv),
            c_variadic: abi.c_variadic,
            fixed_count: abi.fixed_count,
            can_unwind: original.can_unwind,
            args: abi.args.iter().zip(&original.args).map(|(arg, rustc)| self.arg_abi(arg, &rustc.mode)).collect(),
            ret: self.arg_abi(&abi.ret, &original.ret.mode),
        };
        match self.fn_abis.get(&value) {
            Some(id) => id,
            None => self.fn_abis.insert(value.clone(), value),
        }
    }

    /// `original` is the mode as rustc holds it: `rustc_public` leaves out the attributes of a cast.
    fn arg_abi(&mut self, arg: &pabi::ArgAbi, original: &callconv::PassMode) -> z::ArgAbi {
        let mode = match &arg.mode {
            pabi::PassMode::Ignore => z::PassMode::Ignore {},
            pabi::PassMode::Direct(attrs) => z::PassMode::Direct { attrs: arg_attrs(attrs) },
            pabi::PassMode::Pair(a, b) => z::PassMode::Pair { a: arg_attrs(a), b: arg_attrs(b) },
            pabi::PassMode::Cast { pad_i32_count, cast } => z::PassMode::Cast {
                pad_i32_count: *pad_i32_count,
                prefix: cast.prefix.iter().map(reg).collect(),
                rest_offset: cast.rest_offset.map(bytes),
                rest: z::Uniform {
                    unit: reg(&cast.rest.unit),
                    total: bytes(cast.rest.total),
                    is_consecutive: cast.rest.is_consecutive,
                },
                attrs: match original {
                    callconv::PassMode::Cast { cast, .. } => arg_attrs(&stable(&cast.attrs)),
                    _ => self.unsupported("a pass mode of `rustc_public` that is not the one of rustc"),
                },
            },
            pabi::PassMode::Indirect { attrs, address_space, mode } => z::PassMode::Indirect {
                attrs: arg_attrs(attrs),
                address_space: address_space.map(|space| space.0),
                mode: match mode {
                    pabi::IndirectMode::Pointer => z::IndirectMode::Pointer,
                    pabi::IndirectMode::OnStack => z::IndirectMode::OnStack,
                    pabi::IndirectMode::AmdgpuKernelArg => z::IndirectMode::AmdgpuKernelArg,
                },
            },
            pabi::PassMode::IndirectUnsized { attrs, meta_attrs } => {
                z::PassMode::IndirectUnsized { attrs: arg_attrs(attrs), meta_attrs: arg_attrs(meta_attrs) }
            }
        };
        z::ArgAbi { ty: self.ty(arg.ty), layout: self.layout(arg.layout), mode }
    }

    /// The ABI of one call site. It differs from the callee's own ABI only for C-variadic calls, where the arguments
    /// past the fixed ones are classified per call.
    fn call_abi(
        &mut self,
        cx: &BodyCx<'_, 'tcx>,
        instance: Option<Instance>,
        func_ty: Ty,
        sig: &pty::PolyFnSig,
        args: &[mir::Operand],
    ) -> z::FnAbiId {
        let tcx = self.tcx;
        let fixed = sig.value.inputs().len();
        let extra: Vec<_> = if sig.value.c_variadic && args.len() > fixed {
            args[fixed..].iter().map(|arg| internal(tcx, self.expect(arg.ty(cx.body.locals())))).collect()
        } else {
            Vec::new()
        };
        match instance {
            Some(instance) if extra.is_empty() => self.instance_abi(instance),
            Some(instance) => self.abi_of_instance(internal(tcx, instance), tcx.mk_type_list(&extra)),
            None => {
                let env = ty::TypingEnv::fully_monomorphized();
                let sig = internal(tcx, func_ty).fn_sig(tcx);
                match tcx.fn_abi_of_fn_ptr(env.as_query_input((sig, tcx.mk_type_list(&extra)))) {
                    Ok(abi) => self.fn_abi(abi),
                    Err(error) => self.unsupported(format!("cannot compute the ABI of a call through a pointer: {error:?}")),
                }
            }
        }
    }

    // Constants and global memory

    fn constant(&mut self, constant: &pty::MirConst) -> z::Const {
        let value = match constant.kind() {
            pty::ConstantKind::Allocated(allocation) => z::ConstValue::Memory(self.memory(allocation)),
            pty::ConstantKind::ZeroSized => z::ConstValue::ZeroSized {},
            pty::ConstantKind::Ty(constant) => match constant.kind() {
                pty::TyConstKind::Value(_, allocation) => z::ConstValue::Memory(self.memory(allocation)),
                pty::TyConstKind::ZSTValue(_) => z::ConstValue::ZeroSized {},
                kind => self.unsupported(format!("constant `{kind:?}` reached code generation unevaluated")),
            },
            kind @ (pty::ConstantKind::Unevaluated(_) | pty::ConstantKind::Param(_)) => {
                self.unsupported(format!("constant `{kind:?}` reached code generation unevaluated"))
            }
        };
        z::Const { ty: self.ty(constant.ty()), value }
    }

    fn generic_arg(&mut self, arg: &pty::GenericArgKind) -> z::GenericArg {
        match arg {
            pty::GenericArgKind::Lifetime(_) => z::GenericArg::Lifetime {},
            pty::GenericArgKind::Type(ty) => z::GenericArg::Type { ty: self.ty(*ty) },
            pty::GenericArgKind::Const(constant) => {
                let (ty, value) = match constant.kind() {
                    pty::TyConstKind::Value(ty, allocation) => (*ty, z::ConstValue::Memory(self.memory(allocation))),
                    pty::TyConstKind::ZSTValue(ty) => (*ty, z::ConstValue::ZeroSized {}),
                    kind => self.unsupported(format!("constant `{kind:?}` reached code generation unevaluated")),
                };
                z::GenericArg::Const(z::Const { ty: self.ty(ty), value })
            }
        }
    }

    fn memory(&mut self, allocation: &pty::Allocation) -> z::Memory {
        let mut bytes = String::with_capacity(allocation.bytes.len() * 2);
        for byte in &allocation.bytes {
            match byte {
                Some(byte) => write!(bytes, "{byte:02x}").unwrap(),
                None => bytes.push_str("__"),
            }
        }
        let relocs = allocation
            .provenance
            .ptrs
            .iter()
            .map(|(offset, prov)| z::Reloc { offset: *offset as u64, alloc: self.global_alloc(prov.0) })
            .collect();
        z::Memory { bytes, relocs }
    }

    fn allocation(&mut self, allocation: &pty::Allocation) -> z::Allocation {
        z::Allocation {
            align: allocation.align,
            mutable: is_mut(allocation.mutability),
            memory: self.memory(allocation),
        }
    }

    fn global_alloc(&mut self, id: AllocId) -> z::AllocId {
        if let Some(known) = self.allocs.get(&id) {
            return known;
        }
        let slot = self.allocs.reserve(id);
        let value = match GlobalAlloc::from(id) {
            GlobalAlloc::Memory(allocation) => z::GlobalAlloc::Memory(self.allocation(&allocation)),
            GlobalAlloc::Function(instance) => z::GlobalAlloc::Function { symbol: self.fn_symbol(instance) },
            GlobalAlloc::Static(def) => z::GlobalAlloc::Static { symbol: self.static_symbol(def) },
            vtable @ GlobalAlloc::VTable(..) => {
                let Some(memory) = vtable.vtable_allocation() else {
                    self.unsupported(format!("no vtable exists for `{vtable:?}`"))
                };
                let GlobalAlloc::VTable(ty, _) = vtable else { unreachable!() };
                z::GlobalAlloc::Vtable { ty: self.ty(ty), alloc: self.global_alloc(memory) }
            }
            GlobalAlloc::TypeId { ty } => {
                z::GlobalAlloc::TypeId { ty: self.ty(ty), hash: self.tcx.type_id_hash(internal(self.tcx, ty)).as_u128() }
            }
        };
        self.allocs.fill(slot, value);
        slot
    }

    // Bodies

    fn body(&mut self, cx: &BodyCx<'_, 'tcx>) -> z::Body {
        let body = cx.body;
        let outer = std::mem::replace(&mut self.local_tys, body.locals().iter().map(|local| local.ty).collect());
        let encoded = self.body_of(cx);
        self.local_tys = outer;
        encoded
    }

    fn body_of(&mut self, cx: &BodyCx<'_, 'tcx>) -> z::Body {
        let body = cx.body;
        z::Body {
            span: self.span(cx.original.span),
            arg_count: body.arg_locals().len() as u32,
            spread_arg: body.spread_arg().map(|local| local as u32),
            locals: body.locals().iter().map(|local| z::Local { ty: self.ty(local.ty) }).collect(),
            scopes: self.scopes(cx),
            blocks: body
                .blocks
                .iter()
                .zip(cx.original.basic_blocks.iter())
                .enumerate()
                .map(|(index, (block, rustc))| z::Block {
                    cleanup: rustc.is_cleanup,
                    statements: block
                        .statements
                        .iter()
                        .zip(&rustc.statements)
                        .filter_map(|(statement, rustc)| self.statement(cx, statement, rustc.source_info))
                        .collect(),
                    terminator: self.terminator(cx, index, &block.terminator),
                })
                .collect(),
        }
    }

    fn statement(
        &mut self,
        cx: &BodyCx<'_, 'tcx>,
        statement: &mir::Statement,
        info: SourceInfo,
    ) -> Option<z::Statement> {
        let kind = match &statement.kind {
            mir::StatementKind::Assign(place, rvalue) => {
                z::StatementKind::Assign { place: self.place(place), rvalue: self.rvalue(cx, rvalue) }
            }
            mir::StatementKind::SetDiscriminant { place, variant_index } => {
                z::StatementKind::SetDiscriminant { place: self.place(place), variant: variant_index.to_index() as u32 }
            }
            mir::StatementKind::StorageLive(local) => z::StatementKind::StorageLive(*local as u32),
            mir::StatementKind::StorageDead(local) => z::StatementKind::StorageDead(*local as u32),
            mir::StatementKind::Intrinsic(mir::NonDivergingIntrinsic::Assume(cond)) => {
                z::StatementKind::Assume(self.operand(cond))
            }
            mir::StatementKind::Intrinsic(mir::NonDivergingIntrinsic::CopyNonOverlapping(copy)) => {
                z::StatementKind::CopyNonoverlapping {
                    src: self.operand(&copy.src),
                    dst: self.operand(&copy.dst),
                    count: self.operand(&copy.count),
                }
            }
            // These only matter to the borrow checker, the interpreter and coverage instrumentation, so no machine
            // code comes out of them.
            mir::StatementKind::FakeRead(..)
            | mir::StatementKind::PlaceMention(..)
            | mir::StatementKind::AscribeUserType { .. }
            | mir::StatementKind::Coverage(..)
            | mir::StatementKind::ConstEvalCounter
            | mir::StatementKind::Nop => return None,
        };
        let (span, scope) = self.source_info(cx, info);
        Some(z::Statement { span, scope, kind })
    }

    fn place(&mut self, place: &mir::Place) -> z::Place {
        // A fixed-array subslice does not name its result type, and the code generator takes it from the module's
        // types (`src/codegen/array_subslice.zig`): it must be there even when nothing else in the body has it.
        if place.projection.iter().any(|elem| matches!(elem, mir::ProjectionElem::Subslice { .. })) {
            if let Some(&start) = self.local_tys.get(place.local) {
                let mut ty = start;
                for elem in &place.projection {
                    let Ok(next) = elem.ty(ty) else { break };
                    if matches!(elem, mir::ProjectionElem::Subslice { .. }) {
                        self.ty(next);
                    }
                    ty = next;
                }
            }
        }
        z::Place {
            local: place.local as u32,
            projection: place
                .projection
                .iter()
                .map(|elem| match elem {
                    mir::ProjectionElem::Deref => z::ProjectionElem::Deref {},
                    mir::ProjectionElem::Field(index, ty) => {
                        z::ProjectionElem::Field { index: *index as u32, ty: self.ty(*ty) }
                    }
                    mir::ProjectionElem::Index(local) => z::ProjectionElem::Index { local: *local as u32 },
                    mir::ProjectionElem::ConstantIndex { offset, min_length, from_end } => {
                        z::ProjectionElem::ConstantIndex { offset: *offset, min_length: *min_length, from_end: *from_end }
                    }
                    mir::ProjectionElem::Subslice { from, to, from_end } => {
                        z::ProjectionElem::Subslice { from: *from, to: *to, from_end: *from_end }
                    }
                    mir::ProjectionElem::Downcast(variant) => {
                        z::ProjectionElem::Downcast { variant: variant.to_index() as u32 }
                    }
                    mir::ProjectionElem::OpaqueCast(ty) => z::ProjectionElem::OpaqueCast { ty: self.ty(*ty) },
                })
                .collect(),
        }
    }

    fn operand(&mut self, operand: &mir::Operand) -> z::Operand {
        match operand {
            mir::Operand::Copy(place) => z::Operand::Copy(self.place(place)),
            mir::Operand::Move(place) => z::Operand::Move(self.place(place)),
            mir::Operand::Constant(constant) => z::Operand::Constant(self.constant(&constant.const_)),
            // Whether a check is on is a session option, which only this side of the pipe knows.
            mir::Operand::RuntimeChecks(check) => {
                let sess = self.tcx.sess;
                let (kind, value) = match check {
                    mir::RuntimeChecks::UbChecks => (z::RuntimeCheck::UbChecks, sess.ub_checks()),
                    mir::RuntimeChecks::ContractChecks => (z::RuntimeCheck::ContractChecks, sess.contract_checks()),
                    mir::RuntimeChecks::OverflowChecks => (z::RuntimeCheck::OverflowChecks, sess.overflow_checks()),
                };
                z::Operand::RuntimeChecks { kind, value }
            }
        }
    }

    fn rvalue(&mut self, cx: &BodyCx<'_, 'tcx>, rvalue: &mir::Rvalue) -> z::Rvalue {
        match rvalue {
            mir::Rvalue::Use(operand, _) => z::Rvalue::Use(self.operand(operand)),
            mir::Rvalue::Repeat(operand, count) => {
                z::Rvalue::Repeat { operand: self.operand(operand), count: self.expect(count.eval_target_usize()) }
            }
            mir::Rvalue::Ref(_, kind, place) => z::Rvalue::Ref {
                kind: match kind {
                    mir::BorrowKind::Shared => z::BorrowKind::Shared,
                    mir::BorrowKind::Fake(_) => z::BorrowKind::Fake,
                    mir::BorrowKind::Mut { .. } => z::BorrowKind::Mut,
                },
                place: self.place(place),
            },
            mir::Rvalue::Reborrow(ty, mutability, place) => {
                z::Rvalue::Reborrow { ty: self.ty(*ty), mutable: is_mut(*mutability), place: self.place(place) }
            }
            mir::Rvalue::AddressOf(kind, place) => z::Rvalue::AddressOf {
                kind: match kind {
                    mir::RawPtrKind::Const => z::RawPtrKind::Const,
                    mir::RawPtrKind::Mut => z::RawPtrKind::Mut,
                    mir::RawPtrKind::FakeForPtrMetadata => z::RawPtrKind::FakeForPtrMetadata,
                },
                place: self.place(place),
            },
            mir::Rvalue::ThreadLocalRef(item) => {
                let def = self.expect(StaticDef::try_from(*item));
                let def_id = internal(self.tcx, def.def_id());
                // Such a target reaches another crate's thread-local through a function rustc makes for it.
                if !def_id.is_local() && self.tcx.needs_thread_local_shim(def_id) {
                    self.unsupported("a thread-local static of another crate on a target that cannot export one");
                }
                z::Rvalue::ThreadLocalRef { symbol: self.static_symbol(def) }
            }
            mir::Rvalue::Len(place) => z::Rvalue::Len(self.place(place)),
            mir::Rvalue::Cast(kind, operand, ty) => z::Rvalue::Cast {
                kind: self.cast_kind(cx, *kind, operand, *ty),
                operand: self.operand(operand),
                ty: self.ty(*ty),
            },
            mir::Rvalue::BinaryOp(op, left, right) => {
                z::Rvalue::BinaryOp { op: bin_op(*op), left: self.operand(left), right: self.operand(right) }
            }
            mir::Rvalue::CheckedBinaryOp(op, left, right) => {
                z::Rvalue::CheckedBinaryOp { op: bin_op(*op), left: self.operand(left), right: self.operand(right) }
            }
            mir::Rvalue::UnaryOp(op, operand) => z::Rvalue::UnaryOp {
                op: match op {
                    mir::UnOp::Not => z::UnOp::Not,
                    mir::UnOp::Neg => z::UnOp::Neg,
                    mir::UnOp::PtrMetadata => z::UnOp::PtrMetadata,
                },
                operand: self.operand(operand),
            },
            mir::Rvalue::Discriminant(place) => z::Rvalue::Discriminant(self.place(place)),
            mir::Rvalue::Aggregate(kind, operands) => z::Rvalue::Aggregate {
                kind: match kind {
                    mir::AggregateKind::Array(_) => z::AggregateKind::Array {},
                    mir::AggregateKind::Tuple => z::AggregateKind::Tuple {},
                    mir::AggregateKind::Adt(_, variant, _, _, active_field) => z::AggregateKind::Adt {
                        variant: variant.to_index() as u32,
                        active_field: active_field.map(|field| field as u32),
                    },
                    mir::AggregateKind::Closure(..) => z::AggregateKind::Closure {},
                    mir::AggregateKind::Coroutine(..) => z::AggregateKind::Coroutine {},
                    mir::AggregateKind::CoroutineClosure(..) => z::AggregateKind::CoroutineClosure {},
                    mir::AggregateKind::RawPtr(..) => z::AggregateKind::RawPtr {},
                },
                ty: {
                    let ty = self.expect(rvalue.ty(cx.body.locals()));
                    self.ty(ty)
                },
                operands: operands.iter().map(|operand| self.operand(operand)).collect(),
            },
            mir::Rvalue::CopyForDeref(place) => z::Rvalue::CopyForDeref(self.place(place)),
        }
    }

    fn cast_kind(&mut self, cx: &BodyCx<'_, 'tcx>, kind: mir::CastKind, operand: &mir::Operand, to: Ty) -> z::CastKind {
        use mir::PointerCoercion as Coercion;
        match kind {
            mir::CastKind::PointerExposeAddress => z::CastKind::PointerExposeAddress {},
            mir::CastKind::PointerWithExposedProvenance => z::CastKind::PointerWithExposedProvenance {},
            mir::CastKind::PointerCoercion(Coercion::ReifyFnPointer(_)) => {
                let from = self.expect(operand.ty(cx.body.locals())).kind();
                let Some((def, args)) = from.fn_def() else {
                    self.unsupported("a function pointer is made from something that is not a function item")
                };
                let instance = self.expect(Instance::resolve_for_fn_ptr(def, args));
                z::CastKind::ReifyFnPointer { symbol: self.fn_symbol(instance) }
            }
            mir::CastKind::PointerCoercion(Coercion::ClosureFnPointer(_)) => {
                let from = self.expect(operand.ty(cx.body.locals())).kind();
                let TyKind::RigidTy(RigidTy::Closure(def, args)) = from else {
                    self.unsupported("a closure is coerced to a function pointer, but the operand is not a closure")
                };
                let instance = self.expect(Instance::resolve_closure(def, &args, pty::ClosureKind::FnOnce));
                z::CastKind::ClosureFnPointer { symbol: self.fn_symbol(instance) }
            }
            mir::CastKind::PointerCoercion(Coercion::UnsafeFnPointer) => z::CastKind::UnsafeFnPointer {},
            mir::CastKind::PointerCoercion(Coercion::MutToConstPointer) => z::CastKind::MutToConstPointer {},
            mir::CastKind::PointerCoercion(Coercion::ArrayToPointer) => z::CastKind::ArrayToPointer {},
            mir::CastKind::PointerCoercion(Coercion::Unsize) => {
                let from = self.expect(operand.ty(cx.body.locals()));
                let (from, to) = self.pointees(internal(self.tcx, from), internal(self.tcx, to));
                z::CastKind::Unsize { metadata: self.unsize_metadata(from, to) }
            }
            mir::CastKind::IntToInt => z::CastKind::IntToInt {},
            mir::CastKind::FloatToInt => z::CastKind::FloatToInt {},
            mir::CastKind::FloatToFloat => z::CastKind::FloatToFloat {},
            mir::CastKind::IntToFloat => z::CastKind::IntToFloat {},
            mir::CastKind::PtrToPtr => z::CastKind::PtrToPtr {},
            mir::CastKind::FnPtrToPtr => z::CastKind::FnPtrToPtr {},
            mir::CastKind::Transmute => z::CastKind::Transmute {},
            mir::CastKind::BoxDerefTransmute => z::CastKind::BoxDerefTransmute {},
            mir::CastKind::Subtype => z::CastKind::Subtype {},
        }
    }

    /// What an unsizing cast adds to the pointer, by the types the pointers point at before and after it. Which
    /// vtable, and which of its slots, only rustc's own queries tell.
    fn unsize_metadata(&mut self, from: ty::Ty<'tcx>, to: ty::Ty<'tcx>) -> z::UnsizeMetadata {
        let tcx = self.tcx;
        let (from, to) = tcx.struct_lockstep_tails_for_codegen(from, to, ty::TypingEnv::fully_monomorphized());
        match (from.kind(), to.kind()) {
            (ty::Array(_, len), ty::Slice(_)) => match len.try_to_target_usize(tcx) {
                Some(count) => z::UnsizeMetadata::Length { count },
                None => self.unsupported(format!("`{from}` is made a slice, and its length is not known")),
            },
            (ty::Dynamic(old, _), ty::Dynamic(new, _)) => {
                let principal = new.principal_def_id();
                // An object that only gives up marker traits keeps its vtable.
                let same = principal.is_none() || principal == old.principal_def_id();
                let slot = if same { None } else { tcx.supertrait_vtable_slot((from, to)) };
                z::UnsizeMetadata::Upcast { slot: slot.map(|slot| slot as u64) }
            }
            (_, ty::Dynamic(data, _)) => {
                let principal = data.principal().map(|principal| tcx.instantiate_bound_regions_with_erased(principal));
                let vtable = tcx.vtable_allocation((from, principal));
                z::UnsizeMetadata::Vtable { alloc: self.global_alloc(stable(vtable)) }
            }
            _ => self.unsupported(format!("an unsizing cast from `{from}` to `{to}` is not supported yet")),
        }
    }

    /// What the pointers of an unsizing cast point at. The pointer may be wrapped in structs, as in `NonNull<T>`:
    /// then it is their one field that takes space, which may in turn be a pointer with a pattern on it.
    fn pointees(&self, from: ty::Ty<'tcx>, to: ty::Ty<'tcx>) -> (ty::Ty<'tcx>, ty::Ty<'tcx>) {
        let tcx = self.tcx;
        let env = ty::TypingEnv::fully_monomorphized();
        match (from.kind(), to.kind()) {
            (ty::Ref(_, from, _), ty::Ref(_, to, _) | ty::RawPtr(to, _)) | (ty::RawPtr(from, _), ty::RawPtr(to, _)) => {
                (*from, *to)
            }
            (ty::Pat(from, _), ty::Pat(to, _)) => self.pointees(*from, *to),
            (ty::Adt(old, old_args), ty::Adt(new, new_args)) if old == new && old.is_struct() => {
                let mut fields = old.non_enum_variant().fields.iter().filter_map(|field| {
                    let from = tcx.normalize_erasing_regions(env, field.ty(tcx, *old_args));
                    let takes_space = !tcx.layout_of(env.as_query_input(from)).is_ok_and(|layout| layout.is_1zst());
                    takes_space.then(|| (from, tcx.normalize_erasing_regions(env, field.ty(tcx, *new_args))))
                });
                match (fields.next(), fields.next()) {
                    (Some((from, to)), None) => self.pointees(from, to),
                    _ => self.unsupported(format!(
                        "an unsizing cast of `{from}`, which is not a pointer in a wrapper, is not supported yet"
                    )),
                }
            }
            _ => self.unsupported(format!("an unsizing cast from `{from}` to `{to}` is not supported yet")),
        }
    }

    fn terminator(&mut self, cx: &BodyCx<'_, 'tcx>, block: usize, terminator: &mir::Terminator) -> z::Terminator {
        let kind = match &terminator.kind {
            mir::TerminatorKind::Goto { target } => z::TerminatorKind::Goto { target: *target as u32 },
            mir::TerminatorKind::SwitchInt { discr, targets } => z::TerminatorKind::SwitchInt {
                discr: self.operand(discr),
                branches: targets
                    .branches()
                    .map(|(value, target)| z::SwitchBranch { value, target: target as u32 })
                    .collect(),
                otherwise: targets.otherwise() as u32,
            },
            mir::TerminatorKind::Resume => z::TerminatorKind::Resume {},
            mir::TerminatorKind::Abort => {
                let original = &cx.original.basic_blocks[BasicBlock::from_usize(block)].terminator().kind;
                let TerminatorKind::UnwindTerminate(reason) = original else {
                    self.unsupported("an abort of `rustc_public` that is not one in rustc's MIR")
                };
                z::TerminatorKind::Abort { panic: self.terminate_function(*reason) }
            }
            mir::TerminatorKind::Return => z::TerminatorKind::Return {},
            mir::TerminatorKind::Unreachable => z::TerminatorKind::Unreachable {},
            mir::TerminatorKind::Drop { place, target, unwind } => z::TerminatorKind::Drop {
                place: self.place(place),
                glue: self.drop_glue(cx, place),
                target: *target as u32,
                unwind: self.unwind_action(cx, block, unwind),
            },
            mir::TerminatorKind::Call { func, args, destination, target, unwind } => {
                let unwind = self.unwind_action(cx, block, unwind);
                let original = &cx.original.basic_blocks[BasicBlock::from_usize(block)].terminator().kind;
                let TerminatorKind::Call { fn_span, .. } = original else {
                    self.unsupported("a call of `rustc_public` that is not one in rustc's MIR")
                };
                self.call(cx, &terminator.source_info, func, args, destination, *target, unwind, *fn_span)
            }
            mir::TerminatorKind::Assert { cond, expected, msg, target, unwind } => z::TerminatorKind::Assert {
                cond: self.operand(cond),
                expected: *expected,
                msg: self.assert_message(msg),
                panic: self.panic_function(cx, block),
                caller_location: self.caller_location(cx, terminator.source_info.clone()),
                target: *target as u32,
                unwind: self.unwind_action(cx, block, unwind),
            },
            mir::TerminatorKind::InlineAsm { template, operands, options, line_spans, destination, unwind } => {
                let original = &cx.original.basic_blocks[BasicBlock::from_usize(block)].terminator().kind;
                let TerminatorKind::InlineAsm { template: pieces, operands: rustc_operands, options: rustc_options, .. } = original else {
                    self.unsupported("inline assembly of `rustc_public` that is not one in rustc's MIR")
                };
                z::TerminatorKind::InlineAsm {
                    template: template.clone(),
                    instruction_free: instruction_free(pieces, rustc_operands),
                    can_elide: rustc_options.contains(rustc_ast::InlineAsmOptions::PURE | rustc_ast::InlineAsmOptions::NOMEM),
                    operands: operands
                        .iter()
                        .map(|operand| z::InlineAsmOperand {
                            in_value: operand.in_value.as_ref().map(|value| self.operand(value)),
                            out_place: operand.out_place.as_ref().map(|place| self.place(place)),
                            raw: operand.raw_rpr.clone(),
                        })
                        .collect(),
                    options: options.clone(),
                    line_spans: line_spans.clone(),
                    destination: destination.map(|block| block as u32),
                    unwind: self.unwind_action(cx, block, unwind),
                }
            }
        };
        let info = cx.original.basic_blocks[BasicBlock::from_usize(block)].terminator().source_info;
        let (span, scope) = self.source_info(cx, info);
        z::Terminator { span, scope, kind }
    }

    fn drop_glue(&mut self, cx: &BodyCx<'_, 'tcx>, place: &mir::Place) -> z::DropGlue {
        let ty = self.expect(place.ty(cx.body.locals()));
        let glue = Instance::resolve_drop_in_place(ty);
        if matches!(ty.kind(), TyKind::RigidTy(RigidTy::Dynamic(..))) {
            // Which glue runs is found in the vtable of the object. What is known here is how it is called: as the
            // glue of the object type would be, through the first slot.
            let glue = internal(self.tcx, glue);
            let slot = ty::Instance { def: ty::InstanceKind::Virtual(glue.def_id(), 0), args: glue.args };
            return z::DropGlue::Virtual { abi: self.abi_of_instance(slot, ty::List::empty()) };
        }
        if glue.is_empty_shim() { z::DropGlue::None {} } else { z::DropGlue::Direct { symbol: self.fn_symbol(glue) } }
    }

    /// Whether `instance` is `assert_zero_valid` or `assert_mem_uninitialized_valid` of a type that meets what the
    /// intrinsic asks of it.
    fn validity_holds(&mut self, instance: Instance) -> bool {
        let rustc = internal(self.tcx, instance);
        let requirement = match ValidityRequirement::from_rustc_intrinsic(self.tcx.item_name(rustc.def_id())) {
            Some(requirement @ (ValidityRequirement::Zero | ValidityRequirement::UninitMitigated0x01Fill)) => requirement,
            _ => return false,
        };
        let ty = rustc.args.type_at(0);
        let env = ty::TypingEnv::fully_monomorphized();
        self.tcx.check_validity_requirement((requirement, env.as_query_input(ty))).unwrap_or(false)
    }

    #[allow(clippy::too_many_arguments)]
    fn call(
        &mut self,
        cx: &BodyCx<'_, 'tcx>,
        source_info: &mir::SourceInfo,
        func: &mir::Operand,
        args: &[mir::Operand],
        destination: &mir::Place,
        target: Option<usize>,
        unwind: z::UnwindAction,
        fn_span: Span,
    ) -> z::TerminatorKind {
        let func_ty = self.expect(func.ty(cx.body.locals()));
        let func_kind = func_ty.kind();
        let Some(sig) = func_kind.fn_sig() else { self.unsupported("a call through a value that is not a function") };

        let instance = func_kind.fn_def().map(|(def, generic_args)| self.expect(Instance::resolve(def, generic_args)));
        // Drop glue that does nothing, called by name as `drop_in_place`: rustc does not make the function for such
        // a call, so there is nothing to call.
        if let Some(instance) = instance
            && matches!(internal(self.tcx, instance).def, ty::InstanceKind::Shim(ty::ShimKind::DropGlue(_, None)))
        {
            let Some(target) = target else { self.unsupported("a call of drop glue that does not return") };
            return z::TerminatorKind::Goto { target: target as u32 };
        }
        // An assertion that a type may be left zeroed or uninitialised, which holds: rustc's backends emit nothing for
        // it. One that does not hold stays a call, which the code generator refuses.
        if let Some(instance) = instance
            && instance.kind == InstanceKind::Intrinsic
            && self.validity_holds(instance)
        {
            let Some(target) = target else { self.unsupported("a validity assertion that does not return") };
            return z::TerminatorKind::Goto { target: target as u32 };
        }
        let callee = match instance {
            None => z::Callee::Indirect {},
            Some(instance) => match instance.kind {
                InstanceKind::Item | InstanceKind::Shim => z::Callee::Direct { symbol: self.fn_symbol(instance) },
                InstanceKind::LlvmIntrinsic => z::Callee::LlvmIntrinsic { name: self.llvm_intrinsic_name(instance) },
                InstanceKind::Intrinsic => z::Callee::Intrinsic {
                    name: instance.intrinsic_name().expect("an intrinsic instance has an intrinsic name"),
                    generic_args: instance.args().0.iter().map(|arg| self.generic_arg(arg)).collect(),
                    // The fallback body is an item of its own (`InstanceKind::Item`), which is the instance rustc's
                    // collector makes and names: under shared generics it may be an upstream crate's.
                    fallback: instance.has_body().then(|| {
                        let rustc = internal(self.tcx, instance);
                        self.fn_symbol(stable(ty::Instance::new_raw(rustc.def_id(), rustc.args)))
                    }),
                },
                InstanceKind::Virtual { idx } => z::Callee::Virtual { index: idx as u64 },
            },
        };
        // The intrinsic gives back what a callee that asks where it is called from is passed.
        let asked = matches!(&callee, z::Callee::Intrinsic { name, .. } if name == "caller_location");
        // The name of the method and not the start of the expression: in a chain over several lines that is another line.
        let caller_location = (asked || instance.is_some_and(|instance| instance.requires_caller_location()))
            .then(|| self.caller_location(cx, mir::SourceInfo { span: stable(fn_span), ..source_info.clone() }));

        // An LLVM intrinsic has no Rust ABI: rustc refuses to compute one, LLVM alone says how it is called.
        let abi = match callee {
            z::Callee::LlvmIntrinsic { .. } => None,
            _ => Some(self.call_abi(cx, instance, func_ty, &sig, args)),
        };

        z::TerminatorKind::Call {
            func: self.operand(func),
            callee,
            abi,
            rust_call: matches!(sig.value.abi, pty::Abi::RustCall),
            fn_span: self.span(written(cx, fn_span)),
            caller_location,
            args: args.iter().map(|arg| self.operand(arg)).collect(),
            destination: self.place(destination),
            target: target.map(|block| block as u32),
            unwind,
        }
    }

    /// What a terminator does when its callee unwinds. `rustc_public` does not say why a callee must not, and rustc has
    /// a panic function for each reason.
    fn unwind_action(&mut self, cx: &BodyCx<'_, 'tcx>, block: usize, action: &mir::UnwindAction) -> z::UnwindAction {
        match action {
            mir::UnwindAction::Continue => z::UnwindAction::Continue {},
            mir::UnwindAction::Unreachable => z::UnwindAction::Unreachable {},
            mir::UnwindAction::Terminate => {
                let original = cx.original.basic_blocks[BasicBlock::from_usize(block)].terminator().unwind();
                let Some(&rustc_middle::mir::UnwindAction::Terminate(reason)) = original else {
                    self.unsupported("an unwind action of `rustc_public` that is not the one in rustc's MIR")
                };
                z::UnwindAction::Terminate { panic: self.terminate_function(reason) }
            }
            mir::UnwindAction::Cleanup(target) => z::UnwindAction::Cleanup { target: *target as u32 },
        }
    }

    /// The function that ends the program where unwinding must not go on.
    fn terminate_function(&mut self, reason: UnwindTerminateReason) -> z::SymbolId {
        let tcx = self.tcx;
        self.fn_symbol(stable(ty::Instance::mono(tcx, tcx.require_lang_item(reason.lang_item(), DUMMY_SP))))
    }

    /// The function a failed assertion calls. rustc picks it by the kind of the message, and `rustc_public` has no
    /// name for the choice.
    fn panic_function(&mut self, cx: &BodyCx<'_, 'tcx>, block: usize) -> z::SymbolId {
        let tcx = self.tcx;
        let terminator = cx.original.basic_blocks[BasicBlock::from_usize(block)].terminator();
        let TerminatorKind::Assert { msg, .. } = &terminator.kind else {
            self.unsupported("an assertion of `rustc_public` that is not one in rustc's MIR")
        };
        let item = match &**msg {
            // The two kinds whose functions take what was checked, which is why `panic_function` leaves them out.
            AssertKind::BoundsCheck { .. } => LangItem::PanicBoundsCheck,
            AssertKind::MisalignedPointerDereference { .. } => LangItem::PanicMisalignedPointerDereference,
            other => other.panic_function(),
        };
        let function = ty::Instance::mono(tcx, tcx.require_lang_item(item, terminator.source_info.span));
        self.fn_symbol(stable(function))
    }

    fn llvm_intrinsic_name(&mut self, instance: Instance) -> String {
        // rustc_public has no accessor for the link name; the stock backends read it from the same attribute.
        let def = internal(self.tcx, instance).def_id();
        match self.tcx.codegen_fn_attrs(def).symbol_name {
            Some(name) => name.to_string(),
            None => self.unsupported("an LLVM intrinsic without a link name"),
        }
    }

    fn caller_location(&mut self, cx: &BodyCx<'_, 'tcx>, source_info: mir::SourceInfo) -> z::CallerLocation {
        // `Body::caller_location` reads the place from a terminator and nothing else of it.
        let terminator = mir::Terminator { kind: mir::TerminatorKind::Unreachable, source_info };
        // `Body::caller_location` needs the inherited location as a constant and does not say whether it used it,
        // so a marker constant stands in for "the location this function received".
        let marker = cx.track_caller.then(|| pty::MirConst::from_bool(true));
        let location = cx.body.caller_location(&terminator, marker.clone());
        if marker.as_ref() == Some(&location) {
            z::CallerLocation::Inherited {}
        } else {
            z::CallerLocation::Const(self.constant(&location))
        }
    }

    fn assert_message(&mut self, message: &mir::AssertMessage) -> z::AssertMessage {
        use mir::AssertMessage as M;
        match message {
            M::BoundsCheck { len, index } => {
                z::AssertMessage::BoundsCheck { len: self.operand(len), index: self.operand(index) }
            }
            M::Overflow(op, left, right) => {
                z::AssertMessage::Overflow { op: bin_op(*op), left: self.operand(left), right: self.operand(right) }
            }
            M::OverflowNeg(operand) => z::AssertMessage::OverflowNeg { operand: self.operand(operand) },
            M::DivisionByZero(operand) => z::AssertMessage::DivisionByZero { operand: self.operand(operand) },
            M::RemainderByZero(operand) => z::AssertMessage::RemainderByZero { operand: self.operand(operand) },
            M::ResumedAfterReturn(kind) => z::AssertMessage::ResumedAfterReturn { coroutine: coroutine_kind(kind) },
            M::ResumedAfterPanic(kind) => z::AssertMessage::ResumedAfterPanic { coroutine: coroutine_kind(kind) },
            M::ResumedAfterDrop(kind) => z::AssertMessage::ResumedAfterDrop { coroutine: coroutine_kind(kind) },
            M::MisalignedPointerDereference { required, found } => z::AssertMessage::MisalignedPointerDereference {
                required: self.operand(required),
                found: self.operand(found),
            },
            M::NullPointerDereference => z::AssertMessage::NullPointerDereference {},
            M::NullReferenceConstructed => z::AssertMessage::NullReferenceConstructed {},
            M::InvalidEnumConstruction(operand) => {
                z::AssertMessage::InvalidEnumConstruction { operand: self.operand(operand) }
            }
        }
    }
}

/// Where the code at `span` was written: for the code of a macro, where the macro was used. This is the place rustc's
/// debug info gives for it.
fn written(cx: &BodyCx<'_, '_>, span: Span) -> Span {
    hygiene::walk_chain_collapsed(span, cx.original.span)
}

pub(super) fn hex(bytes: &[u8]) -> String {
    bytes
        .iter()
        .fold(String::with_capacity(2 * bytes.len()), |mut hex, byte| {
            write!(hex, "{byte:02x}").unwrap();
            hex
        })
}

fn bytes(size: MachineSize) -> u64 {
    size.bytes() as u64
}

fn offsets_in_bytes(offsets: Vec<MachineSize>) -> Vec<u64> {
    offsets.into_iter().map(bytes).collect()
}

fn is_mut(mutability: Mutability) -> bool {
    matches!(mutability, Mutability::Mut)
}

fn reg(reg: &pabi::Reg) -> z::Reg {
    z::Reg {
        kind: match reg.kind {
            pabi::RegKind::Integer => z::RegKind::Integer,
            pabi::RegKind::Float => z::RegKind::Float,
            pabi::RegKind::Vector => z::RegKind::Vector,
        },
        size: bytes(reg.size),
    }
}

fn arg_attrs(attrs: &pabi::ArgAttributes) -> z::ArgAttrs {
    let regular = attrs.regular();
    let flags = [
        (regular.captures_none, z::ArgFlag::CapturesNone),
        (regular.captures_address, z::ArgFlag::CapturesAddress),
        (regular.captures_read_only, z::ArgFlag::CapturesReadOnly),
        (regular.no_alias, z::ArgFlag::NoAlias),
        (regular.non_null, z::ArgFlag::NonNull),
        (regular.read_only, z::ArgFlag::ReadOnly),
        (regular.in_reg, z::ArgFlag::InReg),
        (regular.no_undef, z::ArgFlag::NoUndef),
        (regular.writable, z::ArgFlag::Writable),
        (regular.no_free, z::ArgFlag::NoFree),
    ];
    z::ArgAttrs {
        flags: flags.into_iter().filter_map(|(set, flag)| set.then_some(flag)).collect(),
        ext: match attrs.arg_extension() {
            pabi::ArgExtension::None => z::ArgExtension::None,
            pabi::ArgExtension::Zext => z::ArgExtension::Zext,
            pabi::ArgExtension::Sext => z::ArgExtension::Sext,
        },
        pointee_size: bytes(attrs.pointee_size()),
        pointee_align: attrs.pointee_align(),
    }
}

fn call_conv(conv: pabi::CallConvention) -> z::CallConv {
    use pabi::CallConvention as C;
    match conv {
        C::C => z::CallConv::C,
        C::Rust => z::CallConv::Rust,
        C::Cold => z::CallConv::Cold,
        C::PreserveMost => z::CallConv::PreserveMost,
        C::PreserveAll => z::CallConv::PreserveAll,
        C::PreserveNone => z::CallConv::PreserveNone,
        C::Tail => z::CallConv::Tail,
        C::Custom => z::CallConv::Custom,
        C::Swift => z::CallConv::Swift,
        C::ArmAapcs => z::CallConv::ArmAapcs,
        C::CCmseNonSecureCall => z::CallConv::CCmseNonSecureCall,
        C::CCmseNonSecureEntry => z::CallConv::CCmseNonSecureEntry,
        C::Msp430Intr => z::CallConv::Msp430Intr,
        C::PtxKernel => z::CallConv::PtxKernel,
        C::GpuKernel => z::CallConv::GpuKernel,
        C::X86Fastcall => z::CallConv::X86Fastcall,
        C::X86Intr => z::CallConv::X86Intr,
        C::X86Stdcall => z::CallConv::X86Stdcall,
        C::X86ThisCall => z::CallConv::X86ThisCall,
        C::X86VectorCall => z::CallConv::X86VectorCall,
        C::X86_64SysV => z::CallConv::X86_64SysV,
        C::X86_64Win64 => z::CallConv::X86_64Win64,
        C::AvrInterrupt => z::CallConv::AvrInterrupt,
        C::AvrNonBlockingInterrupt => z::CallConv::AvrNonBlockingInterrupt,
        C::RiscvInterrupt => z::CallConv::RiscvInterrupt,
    }
}

fn linkage(linkage: Linkage) -> z::Linkage {
    use Linkage as L;
    match linkage {
        L::External => z::Linkage::External,
        L::AvailableExternally => z::Linkage::AvailableExternally,
        L::LinkOnceAny => z::Linkage::LinkOnceAny,
        L::LinkOnceODR => z::Linkage::LinkOnceOdr,
        L::WeakAny => z::Linkage::WeakAny,
        L::WeakODR => z::Linkage::WeakOdr,
        L::Internal => z::Linkage::Internal,
        L::ExternalWeak => z::Linkage::ExternalWeak,
    }
}

fn visibility(visibility: mono::Visibility) -> z::Visibility {
    match visibility {
        mono::Visibility::Default => z::Visibility::Default,
        mono::Visibility::Hidden => z::Visibility::Hidden,
        mono::Visibility::Protected => z::Visibility::Protected,
    }
}

fn coroutine_kind(kind: &mir::CoroutineKind) -> z::CoroutineKind {
    match kind {
        mir::CoroutineKind::Coroutine(_) => z::CoroutineKind::Coroutine,
        mir::CoroutineKind::Desugared(mir::CoroutineDesugaring::Async, _) => z::CoroutineKind::Async,
        mir::CoroutineKind::Desugared(mir::CoroutineDesugaring::Gen, _) => z::CoroutineKind::Gen,
        mir::CoroutineKind::Desugared(mir::CoroutineDesugaring::AsyncGen, _) => z::CoroutineKind::AsyncGen,
    }
}

fn bin_op(op: mir::BinOp) -> z::BinOp {
    use mir::BinOp as B;
    match op {
        B::Add => z::BinOp::Add,
        B::AddUnchecked => z::BinOp::AddUnchecked,
        B::Sub => z::BinOp::Sub,
        B::SubUnchecked => z::BinOp::SubUnchecked,
        B::Mul => z::BinOp::Mul,
        B::MulUnchecked => z::BinOp::MulUnchecked,
        B::Div => z::BinOp::Div,
        B::Rem => z::BinOp::Rem,
        B::BitXor => z::BinOp::BitXor,
        B::BitAnd => z::BinOp::BitAnd,
        B::BitOr => z::BinOp::BitOr,
        B::Shl => z::BinOp::Shl,
        B::ShlUnchecked => z::BinOp::ShlUnchecked,
        B::Shr => z::BinOp::Shr,
        B::ShrUnchecked => z::BinOp::ShrUnchecked,
        B::Eq => z::BinOp::Eq,
        B::Lt => z::BinOp::Lt,
        B::Le => z::BinOp::Le,
        B::Ne => z::BinOp::Ne,
        B::Ge => z::BinOp::Ge,
        B::Gt => z::BinOp::Gt,
        B::Cmp => z::BinOp::Cmp,
        B::Offset => z::BinOp::Offset,
    }
}

#[cfg(test)]
mod tests {
    use super::Table;

    #[test]
    fn a_table_numbers_its_entries_in_the_order_they_come() {
        // Keys whose hashes are in no particular order: an id is a position, whatever the map does with the key.
        let keys = ["types", "layouts", "fn_abis", "symbols", "spans", "files", "allocs"];
        let mut table = Table::new();
        for (position, key) in keys.iter().enumerate() {
            assert_eq!(table.get(key), None);
            assert_eq!(table.insert(*key, key.len()), position as u32);
        }
        // An entry can be referred to before it is filled.
        let reserved = table.reserve("subprograms");
        assert_eq!(reserved, keys.len() as u32);
        assert_eq!(table.get(&"subprograms"), Some(reserved));
        table.fill(reserved, 0);
        for (position, key) in keys.iter().enumerate() {
            assert_eq!(table.get(key), Some(position as u32));
        }
        let lengths: Vec<usize> = keys.iter().map(|key| key.len()).chain([0]).collect();
        assert_eq!(table.finish(), lengths);
    }
}

/// Whether inline assembly assembles to nothing: a template of comments and white space only, whose operands are all
/// registers. For a tied output the bits pass through unchanged, but a non-elidable block still needs its
/// optimisation barrier. Anything else in the template,
/// a `//` comment included, which not every assembler takes as one, counts as an instruction.
fn instruction_free(
    template: &[rustc_ast::InlineAsmTemplatePiece],
    operands: &[rustc_middle::mir::InlineAsmOperand<'_>],
) -> bool {
    use rustc_ast::InlineAsmTemplatePiece;
    use rustc_middle::mir::InlineAsmOperand;
    let registers = operands.iter().all(|operand| {
        matches!(operand, InlineAsmOperand::In { .. } | InlineAsmOperand::Out { .. } | InlineAsmOperand::InOut { .. })
    });
    if !registers {
        return false;
    }
    // A placeholder stands for a register name, which is an instruction's operand unless a comment holds it.
    let text: String = template
        .iter()
        .map(|piece| match piece {
            InlineAsmTemplatePiece::String(text) => text.as_ref(),
            InlineAsmTemplatePiece::Placeholder { .. } => "x",
        })
        .collect();
    let mut rest = text.as_str();
    loop {
        rest = rest.trim_start();
        if rest.is_empty() {
            return true;
        }
        let Some(comment) = rest.strip_prefix("/*") else { return false };
        let Some(end) = comment.find("*/") else { return false };
        rest = &comment[end + 2..];
    }
}
