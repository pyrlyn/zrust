#!/bin/sh
# Stands in for zrust-codegen where a test checks what the shim passes it: it says its arguments and fails.
echo "zrust-codegen was given: $*" >&2
exit 1
