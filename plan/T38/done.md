# T38. Bound incremental identity hashing memory

Merged in [#70](https://github.com/pyrlyn/zrust/pull/70) (`3e92551`). The shim hashes the three backend images through one 64 KiB buffer in place of
allocations of up to 3 MB, and still reads every byte (`hash_image` in `shim/src/backend.rs`). Its peak RSS is 1.1 to
1.4 MiB lower. The build times differ by no more than the noise; a slower CLI edit in the first five rounds did not
come back in 20 ([rows](../../docs/perf/t38/README.md)).

Two things differ from the task. It names rustc's streaming digest, which was measured and is slower here (3.80 against
2.43 ms), so the buffer is the shim's own. And the unit test `streamed_identity_matches_whole_images` compares the
digest with that of the whole images and rejects a wrong size; no test is named for a change that keeps the size.
