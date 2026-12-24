#!/usr/bin/env python3
"""Zero-dependency Warscape PFH5 (.pack) & UTF-16LE (.loc) builder for Total War: WARHAMMER III."""
import argparse
import os
import struct
import time

def build_pfh5(entries: dict[str, bytes], out_path: str, ptype: int = 3) -> None:
    """Compile VFS path -> raw bytes dictionary into an uncompressed PFH5 pack (ptype 3=Mod, 4=Movie)."""
    items = sorted(entries.items(), key=lambda kv: kv[0].lower())
    idx_chunks, data_chunks = [], []
    for vfs_path, blob in items:
        norm_path = vfs_path.replace("/", "\\").encode("utf-8") + b"\x00"
        idx_chunks.append(struct.pack("<IB", len(blob), 0) + norm_path)
        data_chunks.append(blob)
    idx_buf = b"".join(idx_chunks)
    header = struct.pack("<4sIIIIII", b"PFH5", ptype, 0, 0, len(items), len(idx_buf), int(time.time()))
    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
    with open(out_path, "wb") as wf:
        wf.write(header)
        wf.write(idx_buf)
        for chunk in data_chunks:
            wf.write(chunk)

def main() -> None:
    ap = argparse.ArgumentParser(description="Build !smart_arty_avoid_single.pack from Lua source.")
    ap.add_argument("--src", default=os.path.join(os.path.dirname(__file__), "..", "src", "smart_arty_avoid_single.lua"))
    ap.add_argument("--out", default="!smart_arty_avoid_single.pack")
    ap.add_argument("--movie", action="store_true", help="Emit ptype=4 Movie pack (auto-loads without Mod Manager)")
    args = ap.parse_args()

    lua_bytes = open(args.src, "rb").read().replace(b"\r\n", b"\n").replace(b"\n", b"\r\n")
    build_pfh5({r"script\battle\mod\smart_arty_avoid_single.lua": lua_bytes}, args.out, ptype=4 if args.movie else 3)
    print(f"Built {args.out} ({os.path.getsize(args.out):,} bytes, PFH5 ptype={4 if args.movie else 3})")

if __name__ == "__main__":
    main()
