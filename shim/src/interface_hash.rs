//! Opt-in hash for a single-source leaf. Keep every source byte except a plain function's decimal tail literal.
//!
//! rustc hashes the whole encoded metadata and every body of the crate. After an edit of a private function the
//! metadata differs only in the checksum of the source file, and still the crate gets another hash, with which rustc
//! refuses every crate above it that was not compiled again. Here the hash covers the metadata without the checksums
//! of the source files, and the flags.
//!
//! The hash has to be in the file before Cargo hears of the metadata, as the crates above start right then. rustc
//! tells Cargo once the file has its final name, and reads back what goes into the library only after that: the same
//! file, or with `-Z embed-metadata=no`, as Cargo has it, a stub with the hash. So the moment of the message is the one
//! place where both can still be given the new hash, and an emitter of diagnostics of our own is how to be there.
//!
//! The list of generic functions (`early_metadata.rs`) is not part of the metadata. Whoever leaves a crate alone
//! because of an unchanged hash has to compare the list as well.

use std::fs::{File, OpenOptions};
use std::hash::Hasher;
use std::io::{BufWriter, Read, Seek, SeekFrom, Write};
use std::path::Path;

use rustc_data_structures::fingerprint::Fingerprint;
use rustc_data_structures::stable_hash::StableHasher;
use rustc_errors::emitter::{Emitter, TimingEvent};
use rustc_errors::json::JsonEmitter;
use rustc_errors::timings::TimingRecord;
use rustc_errors::{DiagInner, TerminalUrl};
use rustc_metadata::METADATA_HEADER;
use rustc_middle::ty::{TyCtxt, tls};
use rustc_session::output::ErrorOutputType;
use rustc_span::source_map::SourceMap;

/// Where rustc writes the crate hash: behind the header and two positions (`rustc_metadata/src/rmeta/mod.rs`).
const HASH_OFFSET: usize = METADATA_HEADER.len() + 2 * size_of::<u64>();
const HASH_LEN: usize = 16;

// Rustc decides where a body starts and whether other crates may instantiate it. Never
// guess from tokens in a comment, string, macro expansion or nested item.
fn source_key(tcx: TyCtxt<'_>) -> Option<[u8; HASH_LEN]> {
    use rustc_attr_ir::InlineAttr;
    use rustc_hir::{ExprKind, def::DefKind};
    use rustc_span::Pos;

    let map = tcx.sess.source_map();
    let file = {
        let files = map.files();
        let mut local = files.iter().filter(|f| !f.is_imported() && f.src.is_some());
        let first = local.next()?.clone();
        if local.next().is_some() {
            return None;
        }
        first
    };
    let mut bytes = file.src.as_ref()?.as_bytes().to_vec();
    let mut hasher = StableHasher::new();
    let mut found = false;
    for id in tcx.hir_body_owners() {
        if tcx.def_kind(id) != DefKind::Fn
            || tcx.is_const_fn(id)
            || tcx.generics_of(id).count() != 0
            || !matches!(tcx.codegen_fn_attrs(id).inline, InlineAttr::None)
        {
            continue;
        }
        let body = tcx.hir_body_owned_by(id);
        let ExprKind::Block(block, _) = body.value.kind else {
            continue;
        };
        let Some(tail) = block.expr else { continue };
        let literal = match tail.kind {
            ExprKind::Binary(_, _, rhs) => rhs,
            _ => tail,
        };
        let span = literal.span;
        if !matches!(literal.kind, ExprKind::Lit(_))
            || span.from_expansion()
            || body.value.span.from_expansion()
            || span.lo() < file.start_pos
            || span.hi() > file.end_position()
        {
            continue;
        }
        let lo = file.relative_position(span.lo()).to_usize();
        let hi = file.relative_position(span.hi()).to_usize();
        let digits = bytes.get_mut(lo..hi)?;
        if digits.is_empty() || !digits.iter().all(u8::is_ascii_digit) {
            continue;
        }
        hasher.write_usize(lo);
        hasher.write_usize(hi);
        digits.fill(0);
        found = true;
    }
    hasher.write(&bytes);
    found.then(|| hasher.finish::<Fingerprint>().to_le_bytes())
}

/// Takes over rustc's messages. Does nothing for a build that gets no message about the metadata: such a crate keeps
/// rustc's hash.
pub fn arm(tcx: TyCtxt<'_>) {
    let Some(source) = source_key(tcx) else {
        return;
    };
    let opts = &tcx.sess.opts;
    let ErrorOutputType::Json {
        pretty,
        json_rendered,
        color_config,
    } = opts.error_format
    else {
        return;
    };
    if !opts.json_artifact_notifications {
        return;
    }
    // As `rustc_session::session::default_emitter` makes it, which is private. Links in a terminal are left out.
    let json = JsonEmitter::new(
        Box::new(BufWriter::new(std::io::stderr())),
        Some(tcx.sess.psess.clone_source_map()),
        pretty,
        json_rendered,
        color_config,
    )
    .ui_testing(opts.unstable_opts.ui_testing)
    .ignored_directories_in_source_blocks(
        opts.unstable_opts
            .ignore_directory_in_diagnostics_source_blocks
            .clone(),
    )
    .diagnostic_width(opts.diagnostic_width)
    .macro_backtrace(opts.unstable_opts.macro_backtrace)
    .track_diagnostics(opts.unstable_opts.track_diagnostics)
    .terminal_url(TerminalUrl::No);
    tcx.dcx()
        .set_emitter(Box::new(HashingEmitter { json, source }));
}

struct HashingEmitter {
    json: JsonEmitter,
    source: [u8; HASH_LEN],
}

impl Emitter for HashingEmitter {
    fn emit_artifact_notification(&mut self, path: &Path, kind: &str) {
        if kind == "metadata" {
            // Only a refusal before the first write may keep rustc's own hash.
            tls::with_opt(|tcx| tcx.and_then(|tcx| rewrite(tcx, path, self.source)));
        }
        self.json.emit_artifact_notification(path, kind);
    }
    fn emit_diagnostic(&mut self, diag: DiagInner) {
        self.json.emit_diagnostic(diag);
    }
    fn emit_timing_section(&mut self, record: TimingRecord, event: TimingEvent) {
        self.json.emit_timing_section(record, event);
    }
    fn emit_future_breakage_report(&mut self, diags: Vec<DiagInner>) {
        self.json.emit_future_breakage_report(diags);
    }
    fn emit_unused_externs(&mut self, level: rustc_lint_defs::Level, unused: &[&str]) {
        self.json.emit_unused_externs(level, unused);
    }
    fn should_show_explain(&self) -> bool {
        self.json.should_show_explain()
    }
    fn supports_color(&self) -> bool {
        self.json.supports_color()
    }
    fn source_map(&self) -> Option<&SourceMap> {
        self.json.source_map()
    }
}

fn rewrite(tcx: TyCtxt<'_>, path: &Path, source: [u8; HASH_LEN]) -> Option<()> {
    let checksums: Vec<Vec<u8>> = tcx
        .sess
        .source_map()
        .files()
        .iter()
        .filter(|file| !file.is_imported())
        // The second is the one Cargo asks for to compare contents.
        .flat_map(|file| [Some(file.src_hash), file.checksum_hash])
        .flatten()
        .map(|hash| hash.hash_bytes().to_vec())
        .collect();
    // Into the same file, which has no other name yet and nobody has opened.
    let mut file = OpenOptions::new().read(true).write(true).open(path).ok()?;
    let mut metadata = Vec::new();
    file.read_to_end(&mut metadata).ok()?;
    let of_rustc: [u8; HASH_LEN] = metadata
        .get(HASH_OFFSET..HASH_OFFSET + HASH_LEN)?
        .try_into()
        .ok()?;
    let flags = tcx.sess.opts.dep_tracking_hash(true).as_u64();
    let mut combined = StableHasher::new();
    combined.write(&source);
    combined.write(&interface_hash(&mut metadata, &checksums, flags)?);
    let hash = combined.finish::<Fingerprint>().to_le_bytes();
    // The stub first: without it the library would not fit its metadata.
    if !tcx.sess.embed_metadata() {
        let mut stub = find_stub(path.parent()?, &of_rustc)?;
        write_hash(&mut stub, &hash);
        // Exercise the actual second write and emitter in the installed shim.
        if std::env::var_os("ZRUST_TEST_FAIL_RMETA").is_some() {
            file = File::open(path).unwrap_or_else(|err| publication_failed(err));
        }
    }
    write_hash(&mut file, &hash);
    Some(())
}

fn write_hash(file: &mut File, hash: &[u8; HASH_LEN]) {
    if let Err(err) = file
        .seek(SeekFrom::Start(HASH_OFFSET as u64))
        .and_then(|_| file.write_all(hash))
    {
        publication_failed(err);
    }
}

// Even a failed write can change a prefix. The diagnostic emitter is already locked, so reporting through tcx here
// would deadlock. Cargo must see neither a metadata notification nor a successful exit.
fn publication_failed(err: std::io::Error) -> ! {
    eprintln!("zrust: cannot publish metadata hash: {err}");
    std::process::exit(1)
}

/// The stub waits in a directory with a random name beside the metadata (`rustc_metadata/src/fs.rs`). Its hash says
/// that it is the one of this compilation.
fn find_stub(directory: &Path, hash: &[u8; HASH_LEN]) -> Option<File> {
    // An interrupted compile may have left another stub with the same
    // hash. In that case leave both and the full metadata untouched.
    let mut found = None;
    for entry in std::fs::read_dir(directory).ok()? {
        let entry = entry.ok()?;
        if !entry.file_name().as_encoded_bytes().starts_with(b"rmeta") {
            continue;
        }
        let mut file = OpenOptions::new()
            .read(true)
            .write(true)
            .open(entry.path().join("stub.rmeta"))
            .ok()?;
        let mut start = [0; HASH_OFFSET + HASH_LEN];
        file.read_exact(&mut start).ok()?;
        if start.starts_with(METADATA_HEADER) && start[HASH_OFFSET..] == hash[..] {
            if found.is_some() {
                return None;
            }
            found = Some(file);
        }
    }
    found
}

/// The hash of `metadata` with its own hash and the `checksums` taken out. `None` when the bytes are not what this
/// was written for: no header, or a checksum that stands in more than one place.
fn interface_hash(
    metadata: &mut [u8],
    checksums: &[Vec<u8>],
    flags: u64,
) -> Option<[u8; HASH_LEN]> {
    if !metadata.starts_with(METADATA_HEADER) || metadata.len() < HASH_OFFSET + HASH_LEN {
        return None;
    }
    metadata[HASH_OFFSET..HASH_OFFSET + HASH_LEN].fill(0);
    let mut starts = [false; 1 << 16];
    for checksum in checksums {
        starts[usize::from(u16::from_le_bytes([checksum[0], checksum[1]]))] = true;
    }
    let mut seen = vec![false; checksums.len()];
    let mut at = HASH_OFFSET + HASH_LEN;
    while at + 1 < metadata.len() {
        if starts[usize::from(u16::from_le_bytes([metadata[at], metadata[at + 1]]))]
            && let Some(which) = checksums
                .iter()
                .position(|checksum| metadata[at..].starts_with(checksum))
        {
            if std::mem::replace(&mut seen[which], true) {
                return None;
            }
            let len = checksums[which].len();
            metadata[at..at + len].fill(0);
            at += len;
        } else {
            at += 1;
        }
    }
    let mut hasher = StableHasher::new();
    std::hash::Hasher::write(&mut hasher, metadata);
    std::hash::Hasher::write_u64(&mut hasher, flags);
    Some(hasher.finish::<Fingerprint>().to_le_bytes())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn metadata(hash: u8, checksum: &[u8], rest: &[u8]) -> Vec<u8> {
        [
            METADATA_HEADER,
            &[7; 16],
            &[hash; HASH_LEN],
            b"before",
            checksum,
            rest,
        ]
        .concat()
    }

    #[test]
    fn only_the_hash_and_the_checksums_are_left_out() {
        let of = |hash, checksum: &[u8], rest: &[u8], flags| {
            interface_hash(
                &mut metadata(hash, checksum, rest),
                &[checksum.to_vec()],
                flags,
            )
        };
        let first = of(1, &[0xaa; 16], b"interface", 0);
        assert!(first.is_some());
        assert_eq!(first, of(2, &[0xbb; 16], b"interface", 0));
        assert_ne!(first, of(1, &[0xaa; 16], b"interfacf", 0));
        assert_ne!(first, of(1, &[0xaa; 16], b"interface", 1));
        // A checksum nobody named is content like any other.
        assert_ne!(
            interface_hash(&mut metadata(1, &[0xaa; 16], b""), &[], 0),
            interface_hash(&mut metadata(1, &[0xbb; 16], b""), &[], 0)
        );
    }

    #[test]
    fn ambiguous_stubs_keep_the_original_hash() {
        let dir = std::env::temp_dir().join(format!("zrust-stubs-{}", std::process::id()));
        std::fs::create_dir(&dir).unwrap();
        for name in ["rmetaA", "rmetaB"] {
            let folder = dir.join(name);
            std::fs::create_dir(&folder).unwrap();
            std::fs::write(folder.join("stub.rmeta"), metadata(9, &[], &[])).unwrap();
            assert_eq!(find_stub(&dir, &[9; HASH_LEN]).is_some(), name == "rmetaA");
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn unexpected_bytes_keep_the_hash_of_rustc() {
        let checksum = vec![0xaa; 16];
        let twice = metadata(1, &checksum, &checksum);
        assert_eq!(interface_hash(&mut twice.clone(), &[checksum], 0), None);
        assert_eq!(
            interface_hash(&mut b"something else".to_vec(), &[], 0),
            None
        );
    }
}
