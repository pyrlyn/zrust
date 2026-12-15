#!/usr/bin/env python3
"""Inspect ZRUST_BACKEND_AUDIT=1 process summaries, independently of refusal coverage.

Reads audit lines from stdin and prints JSON totals. The native gate applies only to the reported
zrust-codegen invocations, not rustc, a linker, JIT runner, or CGUs rustc reused without codegen.
Use a fresh target, no object cache or legacy JIT, a successful build and a complete log; supply
independent expected process/unit counts where known. An unaccounted process is not evidence.
"""

import argparse
import collections
import json
import re
import sys

PREFIX = "zrust-backend-audit-v1:"
FIELDS = ("success", "units", "native", "cache", "llvm_load", "llvm_compile", "llvm_helpers", "llvm_inspect", "llvm_version")
PATTERN = re.compile(re.escape(PREFIX) + " " + " ".join(f"{name}=(?P<{name}>[0-9]+)" for name in FIELDS))


def read(lines):
    invocations = []
    for number, line in enumerate(lines, 1):
        line = line.strip()
        if not line.startswith(PREFIX):
            continue
        match = PATTERN.fullmatch(line)
        if not match:
            raise ValueError(f"line {number}: malformed backend audit summary")
        entry = {name: int(value) for name, value in match.groupdict().items()}
        if entry["success"] not in (0, 1):
            raise ValueError(f"line {number}: invalid success value")
        invocations.append(entry)
    return invocations


def native_invocation(entry):
    return (entry["success"] == 1 and entry["units"] > 0 and entry["native"] == entry["units"]
            and all(entry[name] == 0 for name in FIELDS[3:]))


def summarize(invocations):
    totals = collections.Counter(dict.fromkeys(FIELDS, 0))
    for entry in invocations:
        totals.update(entry)
    return {"invocations": len(invocations), "native_invocations": sum(map(native_invocation, invocations)),
            "totals": dict(totals)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--require-native", action="store_true", help="fail unless each reported process successfully writes all requested units natively without cache or any LLVM request")
    parser.add_argument("--expected-processes", type=int, help="independent expected number of audited processes")
    parser.add_argument("--expected-units", type=int, help="independent expected number of input units")
    args = parser.parse_args()
    try:
        entries = read(sys.stdin)
    except ValueError as error:
        print(f"backend_audit: {error}", file=sys.stderr)
        return 1
    result = summarize(entries)
    print(json.dumps(result, indent=2))
    if not entries:
        print("backend_audit: no process summaries", file=sys.stderr)
        return 1
    if args.expected_processes is not None and args.expected_processes != len(entries):
        print("backend_audit: unexpected process count", file=sys.stderr)
        return 1
    if args.expected_units is not None and args.expected_units != result["totals"]["units"]:
        print("backend_audit: unexpected unit count", file=sys.stderr)
        return 1
    if args.require_native and result["native_invocations"] != result["invocations"]:
        print("backend_audit: non-native, cached, failed, or unaccounted work in the reported processes", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
