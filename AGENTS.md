# AGENTS.md

Instructions for AI agents and contributors working in this repository.

- Read `docs/PLAN.md` (overall plan) and `docs/AGENT_PROMPT.md` (implementation instructions for the recommended Track A) before changing anything.
- All documentation, comments, commit messages and PR descriptions are in **English**.
- Every change goes through a **pull request**. No direct pushes to `main`, no force-push, no merging without the owner's explicit request and green CI.
- Compiler and driver code is written in **Zig** (pinned 0.17.1) with **LLVM 22**. Rust code is allowed only in the thin `shim/` crate that implements rustc's `CodegenBackend`.
- Set up the environment with `mise install` at the repository root (`mise.toml` pins Zig, LLVM and the Rust nightly). Run builds, tests and the scripts in `scripts/` through `mise run` (see the Building section of `README.md` and `toolchain.md`).
- No new third-party dependencies without the owner's approval.
- This is an unofficial project, not affiliated with the official Rust project or Rust Foundation. Keep that notice in `README.md`.
- If an `AGENTS.md` or `CLAUDE.md` exists higher in the directory tree, follow it too; on conflict, ask the owner.
- Tasks live in `plan/` (one folder per task), approved future work in `roadmap.md`, unapproved ideas in `ideas.md`, tools and versions in `toolchain.md`.

## Documentation

Docs and specs are kept in Obsidian format. The repository root is the vault (`.obsidian/`);
notes live in `docs/` and start from `docs/Home.md`.

- Every note starts with YAML frontmatter: `title` and `tags` (the repository name plus the note
  type: `moc`, `overview`, `architecture`, `module`, `guide`, `reference`, `spec`, `research` or
  `adr`).
- Link notes with relative Markdown links (`[text](Other.md#heading)`), not wiki-links:
  `tests/support/docs.py`, which `mise run smoke` runs in CI, checks every relative link and anchor
  under `docs/`. `.obsidian/app.json` sets `useMarkdownLinks` so Obsidian writes them this way.
- Every new note is linked from `docs/Home.md` or from a note it links to. No orphan notes and no
  broken links.
- `README.md`, `AGENTS.md`, `CONTRIBUTING.md`, the changelog and the plan files stay plain GitHub
  Markdown.
- A change that alters behavior a note describes updates that note in the same pull request.

## CI workflows

`.github/workflows/*.yml` are generated from the CUE package in `ci/cue`, which takes the shared
rules from [pyrlyn/ci](https://github.com/pyrlyn/ci). Edit the CUE, never the YAML:

```bash
bash ci/cue/gen.sh         # write the workflows
bash ci/cue/gen.sh check   # fail when they differ
bash ci/cue/gen.sh update  # take the newest pyrlyn/ci, then write them
```
