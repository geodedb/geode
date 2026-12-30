"""Emit locale-neutral Zig case tables from a supplied, versioned Unicode UCD.

Conditional Final_Sigma must be handled by the runtime; language-specific
SpecialCasing rules are excluded from these default mappings.
"""

import argparse
import gzip
import hashlib
from pathlib import Path


def source_text(path):
    compressed = path.with_suffix(path.suffix + ".gz")
    if not compressed.exists():
        return path.read_text(encoding="utf-8")
    raw = gzip.decompress(compressed.read_bytes())
    checksums = {}
    for entry in (path.parent / "SHA256SUMS").read_text(encoding="utf-8").splitlines():
        digest, name = entry.split()
        checksums[Path(name).name] = digest
    if hashlib.sha256(raw).hexdigest() != checksums[path.name]:
        raise ValueError("UCD checksum mismatch: " + path.name)
    return raw.decode("utf-8")


def records(path):
    for line in source_text(path).splitlines():
        body = line.split("#", 1)[0].strip()
        if body:
            yield [field.strip() for field in body.split(";")]


def load(root):
    upper, lower = {}, {}
    for row in records(root / "UnicodeData.txt"):
        cp = int(row[0], 16)
        for table, field in ((upper, 12), (lower, 13)):
            if row[field]:
                table[cp] = (int(row[field], 16),)
    for row in records(root / "SpecialCasing.txt"):
        if row[4]:
            continue
        cp = int(row[0], 16)
        lower[cp] = tuple(int(x, 16) for x in row[1].split())
        upper[cp] = tuple(int(x, 16) for x in row[3].split())
    properties = {"Cased": [], "Case_Ignorable": []}
    for row in records(root / "DerivedCoreProperties.txt"):
        if row[1] in properties:
            bounds = row[0].split("..")
            properties[row[1]].append((int(bounds[0], 16), int(bounds[-1], 16)))
    return upper, lower, properties


def render(root, version):
    if not version or any(c not in "0123456789." for c in version):
        raise ValueError("version must be a numeric Unicode release")
    upper, lower, properties = load(root)
    out = [
        "// Generated from Unicode Character Database " + version,
        'pub const unicode_version = "' + version + '";',
        "pub const Mapping = struct { cp: u21, mapped: []const u21 };",
        "pub const Range = struct { first: u21, last: u21 };",
    ]
    for name, table in (("upper", upper), ("lower", lower)):
        out.append("pub const " + name + " = [_]Mapping{")
        for cp, mapping in sorted(table.items()):
            values = ", ".join(hex(x) for x in mapping)
            out.append("    .{ .cp = " + hex(cp) + ", .mapped = &.{ " + values + " } },")
        out.append("};")
    for name, ranges in properties.items():
        out.append("pub const " + name + " = [_]Range{")
        for first, last in sorted(ranges):
            out.append("    .{ .first = " + hex(first) + ", .last = " + hex(last) + " },")
        out.append("};")
    return "\n".join(out) + "\n"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ucd", type=Path)
    parser.add_argument("version")
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    result = render(args.ucd, args.version)
    if args.output:
        args.output.write_text(result, encoding="utf-8")
    else:
        print(result, end="")
