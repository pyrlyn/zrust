# T46. Strict debug through a verified editor response

The [measurements](../../docs/perf/t46/results.md) cover the strict Apple
Silicon development path, cold and incremental Cargo builds, native loading,
the first verified Vim response and the optimized controls. See #93 through
#97 for implementation and tests. The independent libtest change in #93
reduced the measured target size. The 200 MB target remains open in #51.
