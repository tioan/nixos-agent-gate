"""Archives for tests/agent-gate-dispatcher.nix: one good tree, one archive
per thing the gate must refuse, and uploads around the size limit.

Usage: agent-gate-fixtures.py <directory> <limit in bytes> <unpacked limit in bytes> <members>
Plain Python tarfile, so it runs the same on Linux and macOS and needs no
root for device nodes, fifos or links: only the archive is written.
"""

import gzip
import io
import os
import random
import sys
import tarfile

out = sys.argv[1]
limit = int(sys.argv[2])
unpacked = int(sys.argv[3])
members = int(sys.argv[4])


def reg(name, data=b"x\n", mode=0o644):
    ti = tarfile.TarInfo(name)
    ti.size = len(data)
    ti.mode = mode
    return ti, data


def other(name, kind, linkname="", **kw):
    ti = tarfile.TarInfo(name)
    ti.type = kind
    ti.linkname = linkname
    ti.mode = 0o644
    for k, v in kw.items():
        setattr(ti, k, v)
    return ti, None


def directory(name):
    ti = tarfile.TarInfo(name)
    ti.type = tarfile.DIRTYPE
    ti.mode = 0o755
    return ti, None


def tgz(members):
    buf = io.BytesIO()
    with gzip.GzipFile(fileobj=buf, mode="wb", mtime=0) as g:
        with tarfile.open(fileobj=g, mode="w", format=tarfile.GNU_FORMAT) as t:
            for ti, data in members:
                t.addfile(ti, io.BytesIO(data) if data is not None else None)
    return buf.getvalue()


def write(name, data):
    with open(os.path.join(out, name), "wb") as f:
        f.write(data)


write(
    "good.tgz",
    tgz(
        [
            reg("a.txt", b"alpha\n"),
            directory("d"),
            reg("d/b.txt", b"beta\n"),
            reg("._junk", b"apple double"),
            reg("d/._b.txt", b"apple double"),
            reg("run.sh", b"#!/bin/sh\n", 0o755),
        ]
    ),
)
write("dotdot.tgz", tgz([reg("a.txt"), reg("../escape")]))
write("dotdot-nested.tgz", tgz([reg("a.txt"), reg("a/../../escape")]))
write("dotdot-dir.tgz", tgz([other("..", tarfile.DIRTYPE)]))
write("absolute.tgz", tgz([reg("/escape-absolute")]))
write(
    "symlink.tgz",
    tgz([other("link", tarfile.SYMTYPE, "/tmp"), reg("a.txt")]),
)
write(
    "hardlink.tgz",
    tgz([reg("a.txt"), other("hard", tarfile.LNKTYPE, "a.txt")]),
)
write("fifo.tgz", tgz([reg("a.txt"), other("pipe", tarfile.FIFOTYPE)]))
write(
    "chardev.tgz",
    tgz([reg("a.txt"), other("dev", tarfile.CHRTYPE, devmajor=1, devminor=3)]),
)
write("dotgit.tgz", tgz([reg("a.txt"), reg(".git/config", b"[core]\n")]))
write("dotgit-upper.tgz", tgz([reg("a.txt"), reg(".GIT/config", b"[core]\n\tfsmonitor = false\n")]))
write("dotgit-nested.tgz", tgz([reg("sub/.git/config", b"[core]\n")]))
write("garbage.tgz", b"this is not an archive\n")
# Names that are not plain printable ASCII: tar lists them as escapes.
write("nonascii.tgz", tgz([reg("a.txt"), reg("caf\u00e9.txt")]))
write("backslash.tgz", tgz([reg("a.txt"), reg("a\\b.txt")]))
# Highly compressible, so the upload limit does not get in the way: the
# members add up to exactly the unpacked limit, or one byte more.
write("unpacked-exact.tgz", tgz([reg("zeros", b"\0" * unpacked)]))
write("unpacked-over.tgz", tgz([reg("zeros", b"\0" * (unpacked + 1))]))
write(
    "unpacked-split-over.tgz",
    tgz([reg("z1", b"\0" * (unpacked // 2)), reg("z2", b"\0" * (unpacked // 2 + 1))]),
)
# Exactly `members` members, and one more.
write("members-exact.tgz", tgz([reg("f%d" % i) for i in range(members)]))
write("members-over.tgz", tgz([reg("f%d" % i) for i in range(members + 1)]))


def sized(n):
    # Incompressible content, so the archive is about n bytes long.
    data = random.Random(n).randbytes(n)
    return tgz([reg("blob", data)])


# An archive of exactly `limit` bytes: the largest upload that is accepted.
n = limit - 1024
for _ in range(50):
    blob = sized(n)
    if len(blob) == limit:
        break
    n += limit - len(blob)
else:
    sys.exit("cannot build an archive of exactly %d bytes" % limit)
write("exact.tgz", blob)
# One byte more: a valid archive plus a byte, refused for its size alone.
write("over-by-one.tgz", blob + b"\0")
write("below.tgz", sized(limit // 2))
# A stream far over the limit; the gate must stop reading and refuse.
write("huge.bin", b"\0" * (3 * limit))
