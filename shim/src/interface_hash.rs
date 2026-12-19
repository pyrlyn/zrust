//! Computes an interface-only crate hash for strict debug rlibs so that editing the body of a
//! non-generic, non-`#[inline]`, non-`const fn` function keeps the crate hash stable.
//!
//! By default rustc hashes the entire encoded metadata including local source file checksums.
//! After an edit to a regular function body (same line layout), the metadata differs only in the
//! source file checksums and the resulting crate hash, which causes rustc to reject unmodified
//! dependent crates with E0460. Here we hash the encoded metadata with the crate hash field and
//! local source checksums zeroed out, plus the compiler's `dep_tracking_hash`.
//!
//! Rewriting happens inside the diagnostic emitter's `emit_artifact_notification("metadata")`
//! callback, which runs right before Cargo notifies dependent units and before rustc packages
//! the `.rlib`. If any assumption fails (header mismatch, missing or duplicate checksum bytes),
//! we fall back cleanly to rustc's own hash before writing anything.

use std::fs::{File, OpenOptions};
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

/// Byte offset of the 16-byte crate hash inside `.rmeta` (`METADATA_HEADER` + two `u64` fields).
pub(crate) const HASH_OFFSET: usize = METADATA_HEADER.len() + 2 * size_of::<u64>();
pub(crate) const HASH_LEN: usize = 16;

/// Returns true when opt-in strict debug dependent reuse (`ZRUST_REUSE=1`) is enabled.
pub fn enabled() -> bool {
    static ENABLED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ENABLED.get_or_init(|| std::env::var_os("ZRUST_REUSE").is_some_and(|v| v == "1"))
}

/// Replaces rustc's JSON emitter with a wrapper that rewrites the crate hash on metadata emission
/// when opt-in dependent reuse (`ZRUST_REUSE=1`) is enabled.
/// Leaves default builds and non-JSON or non-artifact-notification builds untouched.
pub fn arm(tcx: TyCtxt<'_>) {
    if !enabled() {
        return;
    }
    let opts = &tcx.sess.opts;
    let ErrorOutputType::Json { pretty, json_rendered, color_config } = opts.error_format else { return };
    if !opts.json_artifact_notifications {
        return;
    }
    let json = JsonEmitter::new(
        Box::new(BufWriter::new(std::io::stderr())),
        Some(tcx.sess.psess.clone_source_map()),
        pretty,
        json_rendered,
        color_config,
    )
    .ui_testing(opts.unstable_opts.ui_testing)
    .ignored_directories_in_source_blocks(opts.unstable_opts.ignore_directory_in_diagnostics_source_blocks.clone())
    .diagnostic_width(opts.diagnostic_width)
    .macro_backtrace(opts.unstable_opts.macro_backtrace)
    .track_diagnostics(opts.unstable_opts.track_diagnostics)
    .terminal_url(TerminalUrl::No);
    tcx.dcx().set_emitter(Box::new(HashingEmitter { json }));
}

struct HashingEmitter {
    json: JsonEmitter,
}

impl Emitter for HashingEmitter {
    fn emit_artifact_notification(&mut self, path: &Path, kind: &str) {
        if kind == "metadata" {
            tls::with_opt(|tcx| tcx.and_then(|tcx| rewrite(tcx, path)));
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

fn rewrite(tcx: TyCtxt<'_>, path: &Path) -> Option<()> {
    let checksums: Vec<Vec<u8>> = tcx
        .sess
        .source_map()
        .files()
        .iter()
        .filter(|file| !file.is_imported())
        .flat_map(|file| [Some(file.src_hash), file.checksum_hash])
        .flatten()
        .map(|hash| hash.hash_bytes().to_vec())
        .filter(|bytes| bytes.len() >= 16)
        .collect();
    let mut file = OpenOptions::new().read(true).write(true).open(path).ok()?;
    let mut metadata = Vec::new();
    file.read_to_end(&mut metadata).ok()?;
    let of_rustc: [u8; HASH_LEN] = metadata.get(HASH_OFFSET..HASH_OFFSET + HASH_LEN)?.try_into().ok()?;
    let flags = tcx.sess.opts.dep_tracking_hash(true).as_u64();
    let hash = interface_hash(&mut metadata, &checksums, flags)?;
    // When `-Zembed-metadata=no`, rustc writes a separate `stub.rmeta` that goes into `.rlib`.
    // Update the stub first so `.rlib` and `.rmeta` cannot diverge.
    if !tcx.sess.embed_metadata() {
        let mut stub = find_stub(path.parent()?, &of_rustc)?;
        write_hash(&mut stub, &hash);
        if std::env::var_os("ZRUST_TEST_FAIL_RMETA").is_some() {
            file = File::open(path).unwrap_or_else(|err| publication_failed(err));
        }
    }
    write_hash(&mut file, &hash);
    Some(())
}

fn write_hash(file: &mut File, hash: &[u8; HASH_LEN]) {
    if let Err(err) = file.seek(SeekFrom::Start(HASH_OFFSET as u64)).and_then(|_| file.write_all(hash)) {
        publication_failed(err);
    }
}

/// Fail hard before emitting Cargo's metadata notification if a partial write could leave
/// `.rmeta` and `.rlib` inconsistent.
fn publication_failed(err: std::io::Error) -> ! {
    eprintln!("zrust: cannot publish metadata hash: {err}");
    std::process::exit(1)
}

/// Finds rustc's temporary `rmeta*/stub.rmeta` belonging to this compilation by matching its
/// original rustc crate hash.
fn find_stub(directory: &Path, hash: &[u8; HASH_LEN]) -> Option<File> {
    std::fs::read_dir(directory).ok()?.flatten().find_map(|entry| {
        if !entry.file_name().as_encoded_bytes().starts_with(b"rmeta") {
            return None;
        }
        let mut file = OpenOptions::new().read(true).write(true).open(entry.path().join("stub.rmeta")).ok()?;
        let mut start = [0; HASH_OFFSET + HASH_LEN];
        file.read_exact(&mut start).ok()?;
        (start.starts_with(METADATA_HEADER) && start[HASH_OFFSET..] == hash[..]).then_some(file)
    })
}

/// Hashes `metadata` with its own crate hash slot and local source checksums zeroed out, plus
/// `flags`. Returns `None` on unexpected header or if any checksum occurs more than once.
fn interface_hash(metadata: &mut [u8], checksums: &[Vec<u8>], flags: u64) -> Option<[u8; HASH_LEN]> {
    if !metadata.starts_with(METADATA_HEADER) || metadata.len() < HASH_OFFSET + HASH_LEN {
        return None;
    }
    metadata[HASH_OFFSET..HASH_OFFSET + HASH_LEN].fill(0);
    if !checksums.is_empty() {
        let mut starts = [false; 1 << 16];
        for checksum in checksums {
            if checksum.len() < 2 {
                return None;
            }
            starts[usize::from(u16::from_le_bytes([checksum[0], checksum[1]]))] = true;
        }
        let mut seen = vec![false; checksums.len()];
        let mut at = HASH_OFFSET + HASH_LEN;
        while at + 1 < metadata.len() {
            if starts[usize::from(u16::from_le_bytes([metadata[at], metadata[at + 1]]))]
                && let Some(which) = checksums.iter().position(|checksum| metadata[at..].starts_with(checksum))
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
        [METADATA_HEADER, &[7; 16], &[hash; HASH_LEN], b"before", checksum, rest].concat()
    }

    #[test]
    fn only_hash_and_local_checksums_are_stripped() {
        let of = |hash, checksum: &[u8], rest: &[u8], flags| {
            interface_hash(&mut metadata(hash, checksum, rest), &[checksum.to_vec()], flags)
        };
        let first = of(1, &[0xaa; 16], b"interface", 0);
        assert!(first.is_some());
        assert_eq!(first, of(2, &[0xbb; 16], b"interface", 0));
        assert_ne!(first, of(1, &[0xaa; 16], b"interfacf", 0));
        assert_ne!(first, of(1, &[0xaa; 16], b"interface", 1));
        assert_ne!(
            interface_hash(&mut metadata(1, &[0xaa; 16], b""), &[], 0),
            interface_hash(&mut metadata(1, &[0xbb; 16], b""), &[], 0)
        );
    }

    #[test]
    fn unexpected_or_duplicate_checksums_fall_back_to_rustc_hash() {
        let checksum = vec![0xaa; 16];
        let twice = metadata(1, &checksum, &checksum);
        assert_eq!(interface_hash(&mut twice.clone(), &[checksum], 0), None);
        assert_eq!(interface_hash(&mut b"not metadata".to_vec(), &[], 0), None);
    }
}
