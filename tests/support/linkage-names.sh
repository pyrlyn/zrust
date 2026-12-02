#!/bin/sh
# linkage-names.sh <LLVM's bin directory> <directory of objects>
#
# Reads the debug info of every object in the directory and checks the name each function is described under against
# the object's symbols. A function with code is at the address of the symbol of its linkage name, or of its plain name
# where it has no other; a description that fits no symbol fails the script. It says what it found, one function a
# line, for a test to look for the functions it knows:
#
#   code <name> <linkage name>      a function with code, at the symbol of its linkage name
#   code <name> (its only name)     the same for a function that is not mangled
#   inlined <name> <linkage name>   a function described for the places it is inlined into, with no code of its own
#   absent <name> <linkage name>    a function described without code, such as one another object defines
#
# Addresses are compared as the object has them, within a section. Where functions share one, as they do in what
# zrust writes, that tells them apart; an object with a section for each function would have them all at zero.
set -eu
bin=$1
for object in "$2"/*.o; do
    [ -f "$object" ] || { echo "no object in $2" >&2; exit 1; }
    {
        "$bin/llvm-nm" --defined-only "$object"
        echo "debug info"
        "$bin/llvm-dwarfdump" --debug-info "$object"
    } | awk -v object="$object" '
        # An address as both tools print it, without what differs: the prefix and the leading zeros.
        function address(text) {
            sub(/^0x/, "", text)
            sub(/^0+/, "", text)
            return text == "" ? "0" : tolower(text)
        }
        function quoted(line) {
            match(line, /\("[^"]*"\)/)
            return substr(line, RSTART + 2, RLENGTH - 4)
        }
        function fail(message) {
            print object ": " message > "/dev/stderr"
            failed = 1
        }
        function finish(   symbol, found) {
            if (!subprogram) return
            subprogram = 0
            if (!code) {
                if (linkage != "") print (inline ? "inlined" : "absent"), name, linkage
                return
            }
            # Code that stands for a description elsewhere (an abstract origin) carries no name of its own.
            if (linkage == "" && name == "") return
            symbol = linkage == "" ? name : linkage
            # Mach-O puts an underscore in front of every symbol.
            if (symbol in symbols) found = symbols[symbol]
            else if (("_" symbol) in symbols) found = symbols["_" symbol]
            else return fail("`" symbol "` has code and is no symbol the object defines")
            if (found != low) return fail("`" symbol "` is at " found " and its debug info is of the code at " low)
            print "code", name, (linkage == "" ? "(its only name)" : linkage)
        }
        !debug && $0 == "debug info" { debug = 1; next }
        !debug { if (NF == 3) symbols[$3] = address($1); next }
        /DW_TAG_/ {
            finish()
            if ($0 ~ /DW_TAG_subprogram/) { subprogram = 1; code = 0; inline = 0; linkage = ""; name = ""; low = "" }
            next
        }
        /^[ \t]*$/ { finish(); next }
        subprogram && /DW_AT_low_pc/ { match($0, /0x[0-9a-fA-F]+/); low = address(substr($0, RSTART, RLENGTH)); code = 1 }
        subprogram && /DW_AT_inline/ { inline = 1 }
        subprogram && /DW_AT_linkage_name/ { linkage = quoted($0) }
        subprogram && /DW_AT_name/ { name = quoted($0) }
        END { finish(); exit failed }
    '
done
