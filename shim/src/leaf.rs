//! Only the private worker can omit writing throwaway rlib metadata.
//! The proof is relative to the first fully compiled crate. Never keep a
//! compiler context, MIR body or export in this snapshot.
use rustc_data_structures::fingerprint::Fingerprint;
use rustc_data_structures::stable_hash::{StableHash, StableHasher};
use rustc_hir::def::DefKind;
use rustc_middle::mono::{CodegenUnit, CollectionMode, MonoItem, MonoItemData};
use rustc_middle::ty::{Instance, TyCtxt};
use rustc_span::Symbol;
use rustc_span::def_id::{DefId, DefPathHash};
use rustc_span::{SourceFileHash, SourceFileHashAlgorithm, StableSourceFileId};
use std::path::PathBuf;
use std::sync::OnceLock;

// One fixed invocation per worker. Keep stable identities and placement
// only. All DefIds, instances and bodies belong to the new context.
static SEED: OnceLock<Seed> = OnceLock::new();

struct Seed {
    directory: PathBuf,
    root: String,
    name: String,
    placement: Vec<(DefPathHash, MonoItemData)>,
    owners: Vec<(DefPathHash, Fingerprint, Fingerprint)>,
    files: Vec<(StableSourceFileId, SourceFileHash)>,
    leaves: Vec<(DefPathHash, Boundary)>,
}

#[derive(PartialEq)]
struct Boundary {
    file: StableSourceFileId,
    header: Fingerprint,
    prefix: SourceFileHash,
    suffix: SourceFileHash,
}

// A non-const scalar leaf cannot change a caller's constant evaluation.
// Ask rustc for both used and mentioned items so dead code cannot hide
// additional monomorphization or a failing generic instantiation.
fn scalar_leaf(tcx: TyCtxt<'_>, id: DefId) -> Option<()> {
    let instance = Instance::mono(tcx, id);
    if !tcx.promoted_mir(id.expect_local()).is_empty() {
        return None;
    }
    let body = tcx.instance_mir(instance.def);
    if body
        .local_decls
        .iter()
        .any(|l| !l.ty.is_bool() && !l.ty.is_char())
    {
        return None;
    }
    let (used, mentioned) = tcx
        .items_of_instance((instance, CollectionMode::UsedItems))
        .ok()?;
    if !used.is_empty() || !mentioned.is_empty() {
        return None;
    }
    Some(())
}

fn boundary(tcx: TyCtxt<'_>, id: DefId) -> Option<Boundary> {
    if tcx.def_kind(id) != DefKind::Fn || tcx.is_const_fn(id) || tcx.generics_of(id).count() != 0 {
        return None;
    }
    let sig = tcx
        .fn_sig(id)
        .instantiate_identity()
        .skip_norm_wip()
        .skip_binder();
    if !sig.safety().is_safe() || !sig.output().is_bool() || sig.inputs() != [tcx.types.char] {
        return None;
    }
    let owner = tcx.lower_to_hir(id.expect_local()).as_owner()?;
    if owner.nodes.bodies.len() != 1 || owner.attrs.define_opaque.is_some() {
        return None;
    }
    // The module end span and macro-generated lint spans move with an edit.
    // Compare the actual declarations and attributes without their positions.
    // Other owners retain the compiler's normal span-sensitive fingerprints.
    let parent = tcx.lower_to_hir(tcx.parent(id).as_local()?).as_owner()?;
    let header = tcx.with_stable_hashing_context(|mut cx| {
        let mut hash = StableHasher::new();
        cx.while_hashing_spans(false, |hcx| {
            parent.nodes.node().stable_hash(hcx, &mut hash);
            tcx.fn_sig(id).stable_hash(hcx, &mut hash);
            // BodyId and expression-local attribute indexes are assigned
            // during lowering and can shift with an extra match pattern.
            for (local, attrs) in owner.attrs.map.iter() {
                (*local == rustc_hir::ItemLocalId::ZERO).stable_hash(hcx, &mut hash);
                attrs.stable_hash(hcx, &mut hash);
            }
        });
        hash.finish()
    });
    let span = tcx.hir_maybe_body_owned_by(id.expect_local())?.value.span;
    if span.from_expansion() || span.is_dummy() {
        return None;
    }
    let map = tcx.sess.source_map();
    let file = map.lookup_source_file(span.lo()).stable_id;
    let hash = |s: &str| SourceFileHash::new_in_memory(SourceFileHashAlgorithm::Blake3, s);
    map.span_to_source(span, |src, lo, hi| {
        Ok(Boundary {
            file,
            header,
            prefix: hash(&src[..lo]),
            suffix: hash(&src[hi..]),
        })
    })
    .ok()
}

fn files(tcx: TyCtxt<'_>) -> Vec<(StableSourceFileId, SourceFileHash)> {
    tcx.sess
        .source_map()
        .files()
        .iter()
        .filter(|f| !f.is_imported())
        .map(|f| (f.stable_id, f.checksum_hash.unwrap_or(f.src_hash)))
        .collect()
}

pub fn prime<'tcx>(
    tcx: TyCtxt<'tcx>,
    unit: &CodegenUnit<'tcx>,
    root: &str,
    reachable: &[(Instance<'tcx>, &MonoItemData)],
) -> Option<()> {
    let directory = tcx.sess.opts.incremental.clone()?;
    if tcx.sess.opts.unstable_opts.assert_incr_state.is_some() || SEED.get().is_some() {
        return None;
    }
    let mut placement = Vec::new();
    let mut leaves = Vec::new();
    for &(instance, data) in reachable {
        let id = instance.def_id();
        let path = tcx.def_path_hash(id);
        placement.push((path, *data));
        if let Some(b) = boundary(tcx, id)
            && scalar_leaf(tcx, id).is_some()
        {
            leaves.push((path, b));
        }
    }
    if leaves.is_empty() {
        return None;
    }
    let mut owners = Vec::new();
    for o in tcx.hir_crate_items(()).owners() {
        let owner = tcx.lower_to_hir(o.def_id).as_owner()?;
        owners.push((
            tcx.def_path_hash(o.def_id.to_def_id()),
            owner.nodes.opt_hash?,
            owner.attrs.opt_hash?,
        ));
    }
    SEED.set(Seed {
        directory,
        root: root.to_owned(),
        name: unit.name().to_string(),
        placement,
        owners,
        files: files(tcx),
        leaves,
    })
    .ok()
}

pub fn checked_unit<'tcx>(tcx: TyCtxt<'tcx>, root: &str) -> Option<CodegenUnit<'tcx>> {
    let seed = SEED.get()?;
    if tcx.sess.opts.unstable_opts.assert_incr_state.is_none()
        || tcx.sess.opts.incremental.as_ref()? != &seed.directory
        || seed.root != root
    {
        return None;
    }
    let mut changed = None;
    let mut module = None;
    let mut owners = tcx.hir_crate_items(()).owners();
    for &(path, nodes, attrs) in &seed.owners {
        let owner = owners.next()?.def_id;
        let id = owner.to_def_id();
        let info = tcx.lower_to_hir(owner).as_owner()?;
        if tcx.def_path_hash(id) != path {
            return None;
        }
        if info.nodes.opt_hash? != nodes || info.attrs.opt_hash? != attrs {
            match tcx.def_kind(id) {
                DefKind::Fn if changed.is_none() => changed = Some(id),
                // A changed file length moves the module's closing span.
                DefKind::Mod if module.is_none() && info.attrs.opt_hash? == attrs => {
                    module = Some(id)
                }
                _ => return None,
            }
        }
    }
    let id = changed?;
    if owners.next().is_some() || module.is_some_and(|m| m != tcx.parent(id)) {
        return None;
    }
    let (_, old) = seed
        .leaves
        .iter()
        .find(|(path, _)| *path == tcx.def_path_hash(id))?;
    if boundary(tcx, id)? != *old {
        return None;
    }
    let now = files(tcx);
    if now.len() != seed.files.len()
        || now
            .iter()
            .zip(&seed.files)
            .any(|(a, b)| a.0 != b.0 || (a.0 != old.file && a.1 != b.1))
    {
        return None;
    }

    scalar_leaf(tcx, id)?;

    // A partial unit is private to the library encoder. Its normal walk
    // resolves the selected function and checks each reachable edge again.
    let mut unit = CodegenUnit::new(Symbol::intern(&seed.name));
    for &(path, data) in &seed.placement {
        let def = tcx.def_path_hash_to_def_id(path)?;
        unit.items_mut()
            .insert(MonoItem::Fn(Instance::mono(tcx, def)), data);
    }
    Some(unit)
}
