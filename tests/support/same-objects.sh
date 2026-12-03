#!/bin/sh
# same-objects.sh <objects of a build> <objects of the same build under ZRUST_KEEP_ZRMIR=1>
#
# A build sends the code generator no name of a type; one that keeps its ZRMIR writes every name, for a person to read.
# The names are for messages only, so both must come to the same objects, byte for byte.
set -eu
count=0
for object in "$1"/*.o; do
    [ -f "$object" ] || { echo "no object in $1" >&2; exit 1; }
    cmp "$object" "$2/$(basename "$object")"
    count=$((count + 1))
done
for module in "$2"/*.zrmir; do
    [ -f "$module" ] || { echo "no kept ZRMIR in $2" >&2; exit 1; }
    if grep -q '"name":null' "$module"; then
        echo "$module was kept with a type that has no name" >&2
        exit 1
    fi
done
echo "$count objects are the same with every type named"
