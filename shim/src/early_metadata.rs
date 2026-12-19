//! Lets the metadata of a debug library be written before its functions are collected.
//!
//! rustc's metadata of a library lists the generic functions the library has compiled, so that the crates above it
//! call those instead of compiling their own. The list is known only once every function of the crate is collected,
//! and Cargo starts the crates above when the metadata is there: along a chain of crates each collection delays all
//! that follow. So the metadata leaves with an empty list, and the list follows in a file of its own beside it. A
//! crate above reads it where it needs it, at its own collection, and waits there if the library is not done yet.
//!
//! A library holds a lock on its file from before its metadata is out until the list is written. The system drops the
//! lock with the process, so a library that failed holds nobody up: its list has no end mark and counts as empty.
//! Without a list a crate above compiles the generic functions it uses itself. That is always correct, as their names
//! carry the crate that compiles them.

use std::fs::File;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use rustc_data_structures::fx::FxHashMap;
use rustc_hir::def_id::{CrateNum, DefId, DefIndex, LOCAL_CRATE, StableCrateId};
use rustc_middle::dep_graph::DepNodeIndex;
use rustc_middle::middle::exported_symbols::{ExportedSymbol, SymbolExportInfo};
use rustc_middle::mir::interpret::AllocId;
use rustc_middle::query::LocalCrate;
use rustc_middle::ty::codec::{TyDecoder, TyEncoder, forward_all_decoder_methods_to};
use rustc_middle::ty::{self, Ty, TyCtxt};
use rustc_middle::util::Providers;
use rustc_serialize::opaque::MemDecoder;
use rustc_serialize::opaque::mem_encoder::MemEncoder;
use rustc_serialize::{Decodable, Decoder, Encodable, Encoder};
use rustc_span::{
    AttrId, BlobDecoder, ByteSymbol, ExpnId, Span, SpanDecoder, SpanEncoder, Symbol, SyntaxContext,
};
use rustc_structures::CrateType;

/// `1`: the metadata itself lists the generic functions, as rustc's does.
const IN_METADATA_ENV: &str = "ZRUST_GENERICS_IN_METADATA";
const EXTENSION: &str = "zrgenerics";
/// The last bytes of a whole file. A list this version of the shim cannot read has another mark; rustc's own version
/// needs none, as rustc refuses the metadata of another rustc before anybody asks for the list.
const END_MARK: &[u8] = b"zrust-generics-1";

type Exported<'tcx> = (ExportedSymbol<'tcx>, SymbolExportInfo);

/// The file of the crate being compiled, locked, from the metadata until `write_list`.
static PENDING: Mutex<Option<File>> = Mutex::new(None);

pub fn provide(providers: &mut Providers) {
    providers.queries.exported_generic_symbols = local_list;
    providers.extern_queries.exported_generic_symbols = upstream_list;
}

fn local_list<'tcx>(tcx: TyCtxt<'tcx>, key: LocalCrate) -> &'tcx [Exported<'tcx>] {
    // A dynamic library has to export what the crates above it use, and the linker takes that from this list.
    let only_rlib = tcx.crate_types().iter().all(|kind| *kind == CrateType::Rlib);
    if only_rlib
        && tcx.sess.opts.output_types.should_codegen()
        && crate::backend::zjit_debug(tcx.sess)
        && std::env::var_os(IN_METADATA_ENV).is_none_or(|value| value != "1")
    {
        // An incremental session would take the empty list from the last one without coming here, and the file of the
        // last compilation would stay.
        tcx.dep_graph.read_index(DepNodeIndex::FOREVER_RED_NODE);
        if let Some(file) = lock_list_file(tcx) {
            *PENDING.lock().unwrap() = Some(file);
            if std::env::var_os("ZRUST_BODY_LEAF").is_some_and(|value| value == "1") {
                crate::interface_hash::arm(tcx);
            }
            return &[];
        }
    }
    (rustc_interface::DEFAULT_QUERY_PROVIDERS.queries.exported_generic_symbols)(tcx, key)
}

/// `None` if the file cannot be had: the list then stays in the metadata.
fn lock_list_file(tcx: TyCtxt<'_>) -> Option<File> {
    let metadata = rustc_session::output::filename_for_metadata(tcx.sess, tcx.output_filenames(()));
    let path = metadata.as_path().with_extension(EXTENSION);
    // Never written over: it may be a hard link into a prepared set (docs/CARGO_SETS.md).
    let _ = std::fs::remove_file(&path);
    let file = File::create_new(&path).ok()?;
    file.lock().ok()?;
    Some(file)
}

/// Writes the list that `local_list` left out, once the functions are collected, and lets the crates above read it.
pub fn write_list(tcx: TyCtxt<'_>) {
    let Some(mut file) = PENDING.lock().unwrap().take() else { return };
    let list = (rustc_interface::DEFAULT_QUERY_PROVIDERS.queries.exported_generic_symbols)(tcx, LocalCrate);
    let mut encoder = ListEncoder { out: MemEncoder::new(), types: FxHashMap::default(), predicates: FxHashMap::default() };
    // Crates are written as their place in this table: the numbers of this compilation mean nothing in another.
    let crates: Vec<StableCrateId> =
        std::iter::once(LOCAL_CRATE).chain(tcx.crates(()).iter().copied()).map(|cnum| tcx.stable_crate_id(cnum)).collect();
    crates.encode(&mut encoder);
    list.encode(&mut encoder);
    let mut bytes = encoder.out.finish();
    bytes.extend_from_slice(END_MARK);
    if let Err(error) = file.write_all(&bytes) {
        tcx.dcx().warn(format!("zrust: cannot write the list of generic functions: {error}"));
    }
}

fn upstream_list<'tcx>(tcx: TyCtxt<'tcx>, cnum: CrateNum) -> &'tcx [Exported<'tcx>] {
    let in_metadata = (rustc_interface::DEFAULT_QUERY_PROVIDERS.extern_queries.exported_generic_symbols)(tcx, cnum);
    // Only strict debug leaves the list out, and no other build looks for the file.
    if !in_metadata.is_empty() || !crate::backend::zjit_debug(tcx.sess) {
        return in_metadata;
    }
    // rustc's incremental compilation knows the metadata by its hash, and the file is not part of it: read the list
    // in every session, and let rustc compare it with the one of the last session.
    tcx.dep_graph.read_index(DepNodeIndex::FOREVER_RED_NODE);
    let source = tcx.used_crate_source(cnum);
    let Some(bytes) = source.paths().find_map(|path| read_list_file(path)) else { return &[] };
    // Decoding starts with the table of crates, which the list then refers to.
    let Ok(opaque) = MemDecoder::new(&bytes, 0) else { return &[] };
    let mut decoder = ListDecoder { tcx, opaque, crates: Vec::new(), types: FxHashMap::default() };
    decoder.crates = Decodable::decode(&mut decoder);
    let list: Vec<Exported<'tcx>> = Decodable::decode(&mut decoder);
    tcx.arena.alloc_from_iter(list)
}

/// The bytes of a whole list. `MemDecoder` wants rustc's own end mark behind them.
fn read_list_file(library: &Path) -> Option<Vec<u8>> {
    let path: PathBuf = library.with_extension(EXTENSION);
    let mut file = File::open(path).ok()?;
    // Waits for the library, if it is still collecting.
    file.lock_shared().ok()?;
    let mut bytes = Vec::new();
    std::io::Read::read_to_end(&mut file, &mut bytes).ok()?;
    bytes.truncate(bytes.strip_suffix(END_MARK)?.len());
    bytes.extend_from_slice(rustc_serialize::opaque::MAGIC_END_BYTES);
    Some(bytes)
}

struct ListEncoder<'tcx> {
    out: MemEncoder,
    types: FxHashMap<Ty<'tcx>, usize>,
    predicates: FxHashMap<ty::PredicateKind<'tcx>, usize>,
}

macro_rules! forward_encoder_methods {
    ($($name:ident: $ty:ty),* $(,)?) => {
        $(fn $name(&mut self, value: $ty) { self.out.$name(value) })*
    };
}

impl Encoder for ListEncoder<'_> {
    forward_encoder_methods! {
        emit_usize: usize, emit_u128: u128, emit_u64: u64, emit_u32: u32, emit_u16: u16, emit_u8: u8,
        emit_isize: isize, emit_i128: i128, emit_i64: i64, emit_i32: i32, emit_i16: i16, emit_raw_bytes: &[u8],
    }
}

/// What a type of a compiled function never holds. rustc writes the same types into its metadata.
#[cold]
fn unexpected(what: &str) -> ! {
    panic!("zrust: {what} in the list of generic functions")
}

impl SpanEncoder for ListEncoder<'_> {
    fn encode_span(&mut self, _: Span) {
        unexpected("a span")
    }
    fn encode_symbol(&mut self, symbol: Symbol) {
        self.emit_str(symbol.as_str());
    }
    fn encode_byte_symbol(&mut self, symbol: ByteSymbol) {
        self.emit_byte_str(symbol.as_byte_str());
    }
    fn encode_expn_id(&mut self, _: ExpnId) {
        unexpected("an expansion")
    }
    fn encode_syntax_context(&mut self, _: SyntaxContext) {
        unexpected("a syntax context")
    }
    fn encode_crate_num(&mut self, cnum: CrateNum) {
        self.emit_u32(cnum.as_u32());
    }
    fn encode_def_index(&mut self, index: DefIndex) {
        self.emit_u32(index.as_u32());
    }
    fn encode_def_id(&mut self, id: DefId) {
        self.encode_crate_num(id.krate);
        self.encode_def_index(id.index);
    }
}

impl<'tcx> TyEncoder<'tcx> for ListEncoder<'tcx> {
    const CLEAR_CROSS_CRATE: bool = true;

    fn position(&self) -> usize {
        self.out.position()
    }
    fn type_shorthands(&mut self) -> &mut FxHashMap<Ty<'tcx>, usize> {
        &mut self.types
    }
    fn predicate_shorthands(&mut self) -> &mut FxHashMap<ty::PredicateKind<'tcx>, usize> {
        &mut self.predicates
    }
    fn encode_alloc_id(&mut self, _: &AllocId) {
        unexpected("an allocation")
    }
}

struct ListDecoder<'a, 'tcx> {
    tcx: TyCtxt<'tcx>,
    opaque: MemDecoder<'a>,
    crates: Vec<StableCrateId>,
    types: FxHashMap<usize, Ty<'tcx>>,
}

impl Decoder for ListDecoder<'_, '_> {
    forward_all_decoder_methods_to!(|self| self.opaque);
}

impl BlobDecoder for ListDecoder<'_, '_> {
    fn decode_symbol(&mut self) -> Symbol {
        Symbol::intern(self.read_str())
    }
    fn decode_byte_symbol(&mut self) -> ByteSymbol {
        ByteSymbol::intern(self.read_byte_str())
    }
    fn decode_def_index(&mut self) -> DefIndex {
        DefIndex::from_u32(self.read_u32())
    }
    fn decode_local_def_id(&mut self) -> rustc_hir::def_id::LocalDefId {
        unexpected("a local definition")
    }
}

impl SpanDecoder for ListDecoder<'_, '_> {
    fn decode_span(&mut self) -> Span {
        unexpected("a span")
    }
    fn decode_expn_id(&mut self) -> ExpnId {
        unexpected("an expansion")
    }
    fn decode_syntax_context(&mut self) -> SyntaxContext {
        unexpected("a syntax context")
    }
    fn decode_crate_num(&mut self) -> CrateNum {
        let place = self.read_u32() as usize;
        self.tcx.stable_crate_id_to_crate_num(self.crates[place])
    }
    fn decode_def_id(&mut self) -> DefId {
        let krate = self.decode_crate_num();
        DefId { krate, index: self.decode_def_index() }
    }
    fn decode_attr_id(&mut self) -> AttrId {
        unexpected("an attribute")
    }
}

impl<'tcx> rustc_type_ir::InternerDecoder for ListDecoder<'_, 'tcx> {
    type Interner = TyCtxt<'tcx>;

    fn interner(&self) -> TyCtxt<'tcx> {
        self.tcx
    }
}

impl<'tcx> TyDecoder<'tcx> for ListDecoder<'_, 'tcx> {
    const CLEAR_CROSS_CRATE: bool = true;

    fn cached_ty_for_shorthand<F>(&mut self, shorthand: usize, or_insert_with: F) -> Ty<'tcx>
    where
        F: FnOnce(&mut Self) -> Ty<'tcx>,
    {
        if let Some(&ty) = self.types.get(&shorthand) {
            return ty;
        }
        let ty = or_insert_with(self);
        self.types.insert(shorthand, ty);
        ty
    }

    fn with_position<F, R>(&mut self, position: usize, read: F) -> R
    where
        F: FnOnce(&mut Self) -> R,
    {
        let elsewhere = self.opaque.split_at(position);
        let here = std::mem::replace(&mut self.opaque, elsewhere);
        let value = read(self);
        self.opaque = here;
        value
    }

    fn decode_alloc_id(&mut self) -> AllocId {
        unexpected("an allocation")
    }
}
