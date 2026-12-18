"""External workspaces for scripts/bench_cargo.py, pinned by commit. See docs/perf/cargo.md."""
import io
from pathlib import Path
import re
import tarfile
import subprocess

# rust-analyzer at its weekly release tag 2026-12-07: about 40 workspace crates and 300 dependencies.
RUST_ANALYZER = dict(
    commit="ab4c80c6aaef780c7f046b53bf5ecb54be4715ea",
    package="rust-analyzer",
    binary="rust-analyzer",
    # A leaf edit whose effect the built program shows: `rust-analyzer --version` prints the marker.
    body=("crates/rust-analyzer/src/version.rs", 'write!(f, "{}", self.version)?;', 'write!(f, "{{}}{marker}", self.version)?;'),
    # A new public item in a crate that `ide` and `rust-analyzer` depend on: their metadata changes.
    api="crates/ide-ssr/src/lib.rs",
    # A private function below most of the workspace. The edit turns an alternative around: other code, the same
    # behaviour and length. With a line more, everything below it in the file moves.
    private=("crates/hir-ty/src/variance.rs", "(x, Variance::Bivariant) | (Variance::Bivariant, x) => x,",
             "(Variance::Bivariant, x) | (x, Variance::Bivariant) => x,"),
    private_line=("    match (v1, v2) {\n", "    // One more line.\n    match (v1, v2) {\n"),
    # A third-party package that `hir-ty` alone uses.
    dependency=("ena", "0.14.4"),
    # The file name alone is not enough: `project_model` has a `version.rs` with a line 28 of its own.
    breakpoint=("version.rs", 28, "<rust_analyzer::version::VersionInfo as core::fmt::Display>::fmt"),
)


def create(root: Path, source: Path):
    """A copy of the pinned checkout at `source`, without its `.git`. Refuses any other commit or local change."""
    # The path goes to git as its working directory, never as an argument, and must be the top of a checkout:
    # git would otherwise answer for a repository around it.
    source = Path(source).resolve(strict=True)
    def git(*command):
        return subprocess.check_output(["git", *command], cwd=source, text=True).strip()
    if Path(git("rev-parse", "--show-toplevel")).resolve() != source:
        raise ValueError(f"{source} is not the top of a git checkout")
    head = git("rev-parse", "HEAD")
    if head != RUST_ANALYZER["commit"]:
        raise ValueError(f"{source} is at {head}, not the pinned {RUST_ANALYZER['commit']}")
    if git("status", "--porcelain"):
        raise ValueError(f"{source} has local changes")
    # Status can hide tracked changes (assume-unchanged) and the worktree may
    # change after the check. Read bytes and modes from the verified tree.
    archive = subprocess.check_output(["git", "archive", "--format=tar", head], cwd=source)
    root.mkdir()
    with tarfile.open(fileobj=io.BytesIO(archive)) as snapshot:
        snapshot.extractall(root, filter="data")


def sequence(root: Path, edits: int):
    """Steps of (name, marker, flags): `marker` is what `rust-analyzer --version` must show after the step, `""` for
    the unedited version. Each body edit writes a marker no earlier step had, so a stale binary cannot pass."""
    path, old, new = RUST_ANALYZER["body"]
    body = root / path
    original = body.read_text()
    if original.count(old) != 1:
        raise ValueError(f"{path} no longer has the edited line")
    yield "clean", "", []
    yield "noop", "", []
    marker = ""
    for edit in range(1, edits + 1):
        marker = f"-zr{edit}"
        body.write_text(original.replace(old, new.format(marker=marker)))
        yield "body", marker, []
    api = root / RUST_ANALYZER["api"]
    api.write_text(api.read_text() + f"\npub fn zrust_bench_api() -> u32 {{\n    {edits}\n}}\n")
    yield "api", marker, []


def check_version(stdout: bytes, marker: str):
    """Raises unless the first line of `rust-analyzer --version` carries exactly `marker` after the version."""
    line = stdout.decode(errors="replace").splitlines()[0] if stdout else ""
    found = re.match(r"rust-analyzer [^\s(]*?(-zr\d+)?(?:\s|$)", line)
    if not found or (found.group(1) or "") != marker:
        raise RuntimeError(f"bad version line for marker {marker!r}: {line!r}")
