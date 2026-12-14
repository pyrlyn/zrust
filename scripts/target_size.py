#!/usr/bin/env python3
"""What a Cargo target directory is made of, on macOS (the object files are read as 64-bit Mach-O).

    target_size.py kinds <target dir>                  bytes by kind of file
    target_size.py sections <target dir> <what>        bytes by section and link-edit table, summed over the files
    target_size.py names <target dir>                  what the symbol names of the executables are
    target_size.py storage <target dir>                lossless compression and dedup estimates
    target_size.py compressible <target dir>           bytes by kind after zlib over 64 KiB chunks

`<what>` is `executables`, `objects` or `rlibs`. A file with several hard links is counted once: rustc links the
object files of an incremental build into its incremental directory and back. Sizes are the bytes of the files, in
MB of 10^6 bytes; `du` counts allocated blocks and says a few percent more for a directory of many small files.

`docs/perf/2026-12-target-size.md` is the report these figures were taken for.
"""

import collections
import hashlib
import stat as stat_module
import os
import struct
import sys
import zlib

MB = 1e6

EXECUTABLES = "test and build-script executables"
INCREMENTAL_DATA = "rustc's incremental data (.bin)"
OBJECTS = "object files"
RLIBS = ".rlib"
RMETAS = ".rmeta"
DYLIBS = "proc-macro and other .dylib"
DSYMS = ".dSYM"
OTHER = "other"
KINDS = [EXECUTABLES, INCREMENTAL_DATA, OBJECTS, RLIBS, RMETAS, DYLIBS, DSYMS, OTHER]

# Cargo names an executable `<name>-<16 hex digits>`, so what follows the last dot of one is never this short.
LONGEST_EXTENSION = 8

MACH_O_64_MAGIC = b"\xcf\xfa\xed\xfe"
MACH_HEADER_64_SIZE = 32
SEGMENT_COMMAND_64_SIZE = 72
SECTION_64_SIZE = 80
NLIST_64_SIZE = 16
RELOCATION_SIZE = 8
INDIRECT_SYMBOL_SIZE = 4
LC_SEGMENT_64 = 0x19
LC_SYMTAB = 0x2
LC_DYSYMTAB = 0xB
LC_DYLD_INFO = 0x22
LC_REQ_DYLD = 0x80000000
# Load commands that name one blob of `__LINKEDIT` as (offset, size).
LINKEDIT_BLOBS = {
    0x1D: "code signature",
    0x26: "function starts",
    0x29: "data in code",
    0x33 | LC_REQ_DYLD: "exports trie",
    0x34 | LC_REQ_DYLD: "chained fixups",
}
# `LC_DYLD_INFO` holds five (offset, size) pairs, in this order.
DYLD_INFO_TABLES = ["rebase info", "bind info", "weak bind info", "lazy bind info", "exports trie"]
SECTION_TYPE_MASK = 0xFF
ZERO_FILL_SECTION_TYPES = (0x1, 0xC)
# An `nlist` entry with any of these bits in `n_type` is a debugging entry (a "stab"): the debug map of an
# executable, which says which object file holds the debug information of each function.
N_STAB = 0xE0

AR_MAGIC_SIZE = 8
AR_HEADER_SIZE = 60
AR_NAME = slice(0, 16)
AR_SIZE = slice(48, 58)
AR_LONG_NAME_PREFIX = "#1/"

# A file system that compresses files transparently compresses chunks of this size on their own.
COMPRESSION_CHUNK = 64 * 1024
COMPRESSION_LEVEL = 5

# Sections and tables under this share of the total are summed into one last row.
SMALLEST_ROW_SHARE = 0.002


def kind(path, name):
    if ".dSYM/" in path:
        return DSYMS
    extension = name.rsplit(".", 1)[1] if "." in name else ""
    if "/incremental/" in path:
        return {"bin": INCREMENTAL_DATA, "o": OBJECTS}.get(extension, OTHER)
    if extension in ("o", "dwo"):
        return OBJECTS
    if extension == "rlib":
        return RLIBS
    if extension == "rmeta":
        return RMETAS
    if extension == "dylib":
        return DYLIBS
    if (not extension or len(extension) > LONGEST_EXTENSION) and os.access(path, os.X_OK):
        return EXECUTABLES
    return OTHER


def files(root):
    """Every file under `root` once, however many hard links it has: (path, name, stat)."""
    seen = set()
    for directory, _, names in os.walk(root):
        for name in names:
            path = os.path.join(directory, name)
            stat = os.lstat(path)
            if stat.st_ino not in seen:
                seen.add(stat.st_ino)
                yield path, name, stat


def print_kinds(root):
    size = collections.Counter()
    count = collections.Counter()
    for path, name, stat in files(root):
        size[kind(path, name)] += stat.st_size
        count[kind(path, name)] += 1
    print(f"{sum(size.values()) / MB:8.1f} MB total, {sum(count.values())} files")
    for k in KINDS:
        if count[k]:
            print(f"{size[k] / MB:8.1f} MB {count[k]:6} files  {k}")


def print_compressible(root):
    content = collections.Counter()
    compressed = collections.Counter()
    for path, name, _ in files(root):
        with open(path, "rb") as file:
            data = file.read()
        k = kind(path, name)
        content[k] += len(data)
        for start in range(0, len(data), COMPRESSION_CHUNK):
            chunk = data[start : start + COMPRESSION_CHUNK]
            # A chunk that does not shrink is stored as it is.
            compressed[k] += min(len(zlib.compress(chunk, COMPRESSION_LEVEL)), len(chunk))
    print(f"{sum(compressed.values()) / MB:8.1f} MB compressed, {sum(content.values()) / MB:8.1f} MB of content")
    for k in KINDS:
        if content[k]:
            ratio = content[k] / max(compressed[k], 1)
            print(f"{compressed[k] / MB:8.1f} MB compressed {content[k] / MB:8.1f} MB of content ({ratio:.2f}x)  {k}")


def raise_walk_error(error):
    # A partial inventory can falsely appear to meet the storage budget.
    raise error


def storage_estimate(root):
    """Read-only payload estimates; no files are replaced and no compressed store is created."""
    seen_inodes = set()
    seen_files = set()
    seen_chunks = set()
    rows = collections.defaultdict(collections.Counter)
    for directory, dirs, names in os.walk(root, followlinks=False, onerror=raise_walk_error):
        dirs.sort()
        for name in sorted(names):
            path = os.path.join(directory, name)
            st = os.lstat(path)
            if not stat_module.S_ISREG(st.st_mode):
                continue
            inode = (st.st_dev, st.st_ino)
            if inode in seen_inodes:
                continue
            seen_inodes.add(inode)
            row = rows[kind(path, name)]
            row["logical"] += st.st_size
            row["allocated"] += st.st_blocks * 512
            row["files"] += 1
            digest = hashlib.sha256()
            size = 0
            with open(path, "rb") as source:
                while chunk := source.read(COMPRESSION_CHUNK):
                    digest.update(chunk)
                    size += len(chunk)
                    packed = min(len(chunk), len(zlib.compress(chunk, COMPRESSION_LEVEL)))
                    row["compressed"] += packed
                    row["chunk_refs"] += 1
                    key = (len(chunk), hashlib.sha256(chunk).digest())
                    if key not in seen_chunks:
                        seen_chunks.add(key)
                        row["unique_chunks"] += 1
                        row["chunk_dedup"] += len(chunk)
                        row["combined"] += packed
            key = (size, digest.digest())
            if key not in seen_files:
                seen_files.add(key)
                row["file_dedup"] += size
            if size != st.st_size:
                raise ValueError(f"file changed while reading: {path}")
    return rows


def print_storage(root):
    rows = storage_estimate(root)
    fields = ("logical", "allocated", "compressed", "file_dedup", "chunk_dedup", "combined")
    total = sum(rows.values(), collections.Counter())
    print("MB (decimal); estimates exclude store metadata and do not establish debugger compatibility")
    print("Cross-kind duplicate payloads are attributed to the first visited kind.")
    print("kind".ljust(38) + "".join(f"{field:>13}" for field in fields))
    for label, row in [*sorted(rows.items()), ("TOTAL", total)]:
        print(f"{label:38}" + "".join(f"{row[field] / MB:13.2f}" for field in fields))
    print(f"Unique chunks: {total['unique_chunks']}; chunk references: {total['chunk_refs']}; files: {total['files']}")
    print("Allocated blocks may double-count APFS clones; combined is a fixed-grid payload estimate, not a lower bound.")


def load_commands(data, base):
    """The load commands of the Mach-O file at `base`: (command, offset of the command)."""
    (count,) = struct.unpack_from("<I", data, base + 16)
    offset = base + MACH_HEADER_64_SIZE
    for _ in range(count):
        command, size = struct.unpack_from("<II", data, offset)
        yield command, offset
        offset += size


def add_segment(data, offset, into):
    (section_count,) = struct.unpack_from("<I", data, offset + 64)
    for index in range(section_count):
        section = offset + SEGMENT_COMMAND_64_SIZE + index * SECTION_64_SIZE
        name = data[section : section + 16].rstrip(b"\0").decode()
        segment = data[section + 16 : section + 32].rstrip(b"\0").decode()
        (section_size,) = struct.unpack_from("<Q", data, section + 40)
        relocations, flags = struct.unpack_from("<II", data, section + 60)
        if flags & SECTION_TYPE_MASK not in ZERO_FILL_SECTION_TYPES:
            into[f"{segment},{name}"] += section_size
        into["relocations"] += relocations * RELOCATION_SIZE


def add_symbol_table(data, base, offset, into):
    symbols, symbol_count, _, strings_size = struct.unpack_from("<IIII", data, offset + 8)
    stabs = sum(1 for index in range(symbol_count) if data[base + symbols + index * NLIST_64_SIZE + 4] & N_STAB)
    into["symbol table: debug map entries (stabs)"] += stabs * NLIST_64_SIZE
    into["symbol table: other entries"] += (symbol_count - stabs) * NLIST_64_SIZE
    into["string table (symbol names)"] += strings_size
    into["#symbols"] += symbol_count
    into["#stabs"] += stabs


def add_dyld_info(data, offset, into):
    for index, table in enumerate(DYLD_INFO_TABLES):
        into[table] += struct.unpack_from("<I", data, offset + 12 + index * 8)[0]


def add_mach_o(data, base, into):
    """Adds the parts of the Mach-O file at `base` to `into`; false if there is none there."""
    if data[base : base + len(MACH_O_64_MAGIC)] != MACH_O_64_MAGIC:
        return False
    into["header and load commands"] += MACH_HEADER_64_SIZE + struct.unpack_from("<I", data, base + 20)[0]
    for command, offset in load_commands(data, base):
        if command == LC_SEGMENT_64:
            add_segment(data, offset, into)
        elif command == LC_SYMTAB:
            add_symbol_table(data, base, offset, into)
        elif command == LC_DYSYMTAB:
            into["indirect symbols"] += struct.unpack_from("<I", data, offset + 60)[0] * INDIRECT_SYMBOL_SIZE
        elif command in LINKEDIT_BLOBS:
            into[LINKEDIT_BLOBS[command]] += struct.unpack_from("<I", data, offset + 12)[0]
        elif command & ~LC_REQ_DYLD == LC_DYLD_INFO:
            add_dyld_info(data, offset, into)
    into["#files"] += 1
    return True


def archive_member_kind(name):
    if name.endswith(".rmeta"):
        return "archive member: metadata"
    if name.startswith("__.SYMDEF"):
        return "archive member: symbol index"
    return "archive member: other"


def add_archive(data, into):
    """Adds the members of an `ar` archive (an `.rlib`) to `into`."""
    offset = AR_MAGIC_SIZE
    while offset + AR_HEADER_SIZE <= len(data):
        header = data[offset : offset + AR_HEADER_SIZE]
        name = header[AR_NAME].decode().strip()
        size = int(header[AR_SIZE])
        body = offset + AR_HEADER_SIZE
        if name.startswith(AR_LONG_NAME_PREFIX):
            name_size = int(name[len(AR_LONG_NAME_PREFIX) :])
            name = data[body : body + name_size].rstrip(b"\0").decode()
            body += name_size
            size -= name_size
        if not add_mach_o(data, body, into):
            into[archive_member_kind(name)] += size
        offset = body + size
        offset += offset % 2


def wanted(what, path, name):
    if what == "objects":
        return name.endswith(".o")
    if what == "rlibs":
        return name.endswith(".rlib")
    return "/incremental/" not in path and kind(path, name) == EXECUTABLES


def print_sections(root, what):
    parts = collections.Counter()
    total = 0
    for path, name, _ in files(root):
        if not wanted(what, path, name):
            continue
        with open(path, "rb") as file:
            data = file.read()
        total += len(data)
        if what == "rlibs":
            add_archive(data, parts)
        else:
            add_mach_o(data, 0, parts)
    print(
        f"{what}: {parts['#files']} Mach-O files, {total / MB:.1f} MB; "
        f"{parts['#symbols']} symbols, {parts['#stabs']} of them stabs"
    )
    rows = sorted(((size, part) for part, size in parts.items() if not part.startswith("#")), reverse=True)
    shown = 0
    for size, part in rows:
        if size >= SMALLEST_ROW_SHARE * total:
            shown += size
            print(f"{size / MB:8.1f} MB {100 * size / total:5.1f}%  {part}")
    print(f"{(total - shown) / MB:8.1f} MB {100 * (total - shown) / total:5.1f}%  smaller parts and padding")


def name_class(name):
    if name.startswith(b"__R"):
        return "Rust, v0 mangling (_R...)"
    if name.startswith(b"__ZN"):
        return "Rust, legacy mangling (_ZN...)"
    if name.startswith(b"___zjit_") or name.startswith(b"_zjit."):
        return "zjit's local names (__zjit_alloc_N, __zjit_const_N, zjit.lsda.N)"
    if name.endswith(b".o") or b"/" in name:
        return "paths of object files, source files and directories"
    return "other, most of them the nameless stabs that open and close a function"


def add_names(data, symbols, stabs, name_bytes):
    """Adds the symbol table entries of the Mach-O file `data` to the counters, by class of name."""
    for command, offset in load_commands(data, 0):
        if command != LC_SYMTAB:
            continue
        table, symbol_count, strings, _ = struct.unpack_from("<IIII", data, offset + 8)
        # The class of the name at each string offset: several entries may share one name.
        classes = {}
        for index in range(symbol_count):
            string, n_type = struct.unpack_from("<IB", data, table + index * NLIST_64_SIZE)
            cls = classes.get(string)
            if cls is None:
                text = data[strings + string : data.index(b"\0", strings + string)]
                cls = classes[string] = name_class(text)
                name_bytes[cls] += len(text) + 1
            (stabs if n_type & N_STAB else symbols)[cls] += 1


def print_names(root):
    symbols = collections.Counter()
    stabs = collections.Counter()
    name_bytes = collections.Counter()
    count = 0
    for path, name, _ in files(root):
        if not wanted("executables", path, name):
            continue
        with open(path, "rb") as file:
            data = file.read()
        if data[: len(MACH_O_64_MAGIC)] == MACH_O_64_MAGIC:
            count += 1
            add_names(data, symbols, stabs, name_bytes)
    print(f"{count} executables")
    print(f"{'symbols':>9} {'stabs':>9} {'entries, MB':>11} {'names, MB':>9}  names")
    for cls in sorted(name_bytes, key=lambda c: -name_bytes[c]):
        entries = (symbols[cls] + stabs[cls]) * NLIST_64_SIZE
        print(f"{symbols[cls]:9} {stabs[cls]:9} {entries / MB:11.1f} {name_bytes[cls] / MB:9.1f}  {cls}")


def main(arguments):
    if len(arguments) == 2 and arguments[0] == "kinds":
        print_kinds(arguments[1])
    elif len(arguments) == 2 and arguments[0] == "storage":
        print_storage(arguments[1])
    elif len(arguments) == 2 and arguments[0] == "compressible":
        print_compressible(arguments[1])
    elif len(arguments) == 2 and arguments[0] == "names":
        print_names(arguments[1])
    elif len(arguments) == 3 and arguments[0] == "sections" and arguments[2] in ("executables", "objects", "rlibs"):
        print_sections(arguments[1], arguments[2])
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
