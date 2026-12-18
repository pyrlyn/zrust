# Stock cross-CGU control

This small deterministic fixture verifies that stock rustc's default local ThinLTO can eliminate a hot call which
actually crosses two codegen units, with no change to the answer. It is not a compiler speed benchmark or proof
that ZRust implements local or whole-program LTO.

The standard macOS ARM64 CI job runs the ordinary control and its gate unittest after installing the
pinned toolchain. Linux and Windows do not run the Mach-O control.

Run locally on Apple Silicon macOS with Apple's `nm` and `otool` and the pinned stock compiler:

```sh
python3 -B tests/support/cross-cgu-control/check.py \
  --rustc "$(rustup which --toolchain nightly-2026-11-24 rustc)"
```

Both compilations use ordinary `-O -Ccodegen-units=8` and the same input. With `-Clto=off`, the caller object's
external branch must name the leaf symbol; with `-Clto` omitted the branch must disappear. The caller and the
exported leaf symbols must still be defined in separate Mach-O objects in each case, and both executables must
print the same known checksum. The fixture refuses other hosts/toolchains; it does not silently skip those checks.

`--mechanism-control` is a separate optional test with `-Zinline-mir=no` to isolate the mechanism. It is not
evidence about unmodified default optimization. No ZRust/ZJIT result, speed gain, or cross-crate support is claimed.
