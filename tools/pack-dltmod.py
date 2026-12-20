# Packs mod folders into one DLT mod package (read by the DLT Loader as data, never run).
#   python pack-dltmod.py <stub.dll | -> <out.dltmod> <src_dir>=<name> [<src_dir>=<name> ...]
# stub "-": a plain .dltmod data file (1.1.0+). A stub DLL in front (1.0.0 .dll packages) made antivirus ML flag
# the package as a dropper (a DLL carrying other DLLs in an overlay), so release packages no longer use one.
# Each src_dir is stored as ue4ss\Mods\<name>\... ; the name "__win64" stores loader/UE4SS update files
# (relative to Binaries\Win64; only honoured inside DLT-ModManager.dll).
import os, struct, sys

SKIP = {"enabled.txt", ".dltloader", "dep_installed.flag"}

def files_of(src, name):
    for root, _, files in os.walk(src):
        for f in sorted(files):
            if f in SKIP or f.endswith(".log"):
                continue
            full = os.path.join(root, f)
            rel = os.path.relpath(full, src).replace("\\", "/")
            yield f"{name}/{rel}", full

def main():
    stub, out, pairs = sys.argv[1], sys.argv[2], sys.argv[3:]
    entries = []
    for p in pairs:
        src, name = p.rsplit("=", 1)
        entries += list(files_of(src, name))
    body = bytearray(b"DLTA" + struct.pack("<I", len(entries)))
    for rel, full in entries:
        data = open(full, "rb").read()
        r = rel.encode("utf-8")
        body += struct.pack("<H", len(r)) + r + struct.pack("<I", len(data)) + data
    with open(out, "wb") as f:
        if stub != "-":
            f.write(open(stub, "rb").read())
        f.write(body)
        f.write(struct.pack("<Q", len(body)) + b"DLTMOD01")
    print(f"{out}: {len(entries)} files, {os.path.getsize(out) / 1048576:.1f} MB")

main()
