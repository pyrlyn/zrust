#!/bin/sh
# Stands in for zrust-codegen where a test checks what a build's stream holds: it reads the stream to its end, says how
# many modules it carried and how many placeholders for a type's name, and fails as `codegen-args.sh` does.
#
# The stream is binary: `-a` has grep read it as text, and `-o` gives one line for every match, not for every line
# that has one.
LC_ALL=C grep -a -o -e 'ZRMIRBIN' -e '<<zrust-type ' | awk '
    /ZRMIRBIN/ { modules += 1 }
    /<<zrust-type / { placeholders += 1 }
    END {
        # Nothing to count in is not the same as nothing found.
        if (!modules) print "zrust-codegen was sent no module"
        else printf "zrust-codegen was sent %d modules with %d placeholders for a type name\n", modules, placeholders
    }
' >&2
exit 1
