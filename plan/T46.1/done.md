# T46.1. Verify strict selection under load

In #94 the strict tests use a private installation without the LLVM provider
and reject cached fallback objects. The salt fixture now controls file age.
The original failed with a three-second delay before the cold probe.
The revised check passed with the delay and in eight concurrent runs.
The native unwind and LLDB tests passed on Apple Silicon.
