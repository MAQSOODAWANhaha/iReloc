#!/usr/bin/env python3
"""
Post-link Mach-O __TEXT,__text integrity sealer for iReloc.

Computes SHA-256 over the executable's `__TEXT,__text` section (which is never
modified by codesign, SideStore, AltStore, Sideloadly, or personal-cert
re-signing) and writes the authenticated seal into `__DATA,__rl_seal`.
"""

import hashlib
import hmac
import os
import struct
import sys

from brand_config import compute_brand_context

MH_MAGIC_64 = 0xFEEDFACF
FAT_MAGIC = 0xCAFEBABE
FAT_MAGIC_64 = 0xCAFEBABF
LC_SEGMENT_64 = 0x19

SEAL_MAGIC = b"RLSEAL01"
SEAL_STRUCT_SIZE = 80  # 8 (magic) + 4 (enabled) + 4 (textSize) + 32 (sha256) + 32 (hmac)


def _cstr(raw: bytes) -> str:
    return raw.split(b"\x00", 1)[0].decode("ascii", errors="ignore")


def seal_macho_slice(buf: bytearray, slice_offset: int, slice_size: int, brand_ctx: bytes) -> bool:
    if slice_size < 32:
        return False
    magic = struct.unpack_from("<I", buf, slice_offset)[0]
    if magic != MH_MAGIC_64:
        return False

    _, _, _, _, ncmds, sizeofcmds, _, _ = struct.unpack_from("<IiiIIIII", buf, slice_offset)
    cmd_pos = slice_offset + 32
    cmd_end = cmd_pos + sizeofcmds

    text_off = None
    text_size = None
    seal_off = None
    seal_size = None

    for _ in range(ncmds):
        if cmd_pos + 8 > cmd_end:
            break
        cmd, cmdsize = struct.unpack_from("<II", buf, cmd_pos)
        if cmdsize < 8 or cmd_pos + cmdsize > cmd_end:
            break
        if cmd == LC_SEGMENT_64 and cmdsize >= 72:
            _, _, segname_raw, _, _, _, _, _, _, nsects, _ = struct.unpack_from(
                "<II16sQQQQiiII", buf, cmd_pos
            )
            segname = _cstr(segname_raw)
            sect_pos = cmd_pos + 72
            for _ in range(nsects):
                if sect_pos + 80 > cmd_pos + cmdsize:
                    break
                sectname_raw, s_seg_raw, _, s_size, s_offset, _, _, _, _, _, _, _ = struct.unpack_from(
                    "<16s16sQQIIIIIIII", buf, sect_pos
                )
                sectname = _cstr(sectname_raw)
                s_seg = _cstr(s_seg_raw) or segname
                if s_seg == "__TEXT" and sectname == "__text":
                    text_off = slice_offset + s_offset
                    text_size = s_size
                elif s_seg == "__DATA" and sectname == "__rl_seal":
                    seal_off = slice_offset + s_offset
                    seal_size = s_size
                sect_pos += 80
        cmd_pos += cmdsize

    if text_off is None or text_size is None or text_size == 0:
        raise RuntimeError("Could not locate __TEXT,__text section in Mach-O slice")
    if seal_off is None or seal_size is None or seal_size < SEAL_STRUCT_SIZE:
        raise RuntimeError("Could not locate __DATA,__rl_seal section in Mach-O slice")

    seal_region = bytes(buf[seal_off : seal_off + seal_size])
    rel_idx = seal_region.find(SEAL_MAGIC)
    if rel_idx < 0 or rel_idx + SEAL_STRUCT_SIZE > seal_size:
        raise RuntimeError("RLSEAL01 marker not found inside __DATA,__rl_seal")

    if text_size > 0xFFFFFFFF:
        raise RuntimeError(f"__TEXT,__text section too large: {text_size}")

    text_bytes = bytes(buf[text_off : text_off + text_size])
    text_sha256 = hashlib.sha256(text_bytes).digest()
    payload_for_mac = struct.pack("<II", 1, text_size) + text_sha256
    seal_mac = hmac.new(brand_ctx, payload_for_mac, hashlib.sha256).digest()

    new_seal = SEAL_MAGIC + payload_for_mac + seal_mac
    assert len(new_seal) == SEAL_STRUCT_SIZE

    patch_at = seal_off + rel_idx
    buf[patch_at : patch_at + SEAL_STRUCT_SIZE] = new_seal
    print(
        f"Sealed Mach-O slice @0x{slice_offset:X}: __TEXT,__text={text_size}B "
        f"sha256={text_sha256.hex()[:16]}..."
    )
    return True


def main():
    if len(sys.argv) != 2:
        print(f"Usage: {sys.argv[0]} <macho_binary_path>", file=sys.stderr)
        sys.exit(2)

    binary_path = sys.argv[1]
    if not os.path.isfile(binary_path):
        print(f"Error: Mach-O binary not found: {binary_path}", file=sys.stderr)
        sys.exit(1)

    with open(binary_path, "rb") as f:
        buf = bytearray(f.read())

    if len(buf) < 32:
        print(f"Error: File too small to be a Mach-O binary: {binary_path}", file=sys.stderr)
        sys.exit(1)

    brand_ctx = compute_brand_context()
    be_magic = struct.unpack_from(">I", buf, 0)[0]
    sealed_count = 0

    if be_magic == FAT_MAGIC:
        nfat = struct.unpack_from(">I", buf, 4)[0]
        pos = 8
        for _ in range(nfat):
            _, _, offset, size, _ = struct.unpack_from(">IIIII", buf, pos)
            if seal_macho_slice(buf, offset, size, brand_ctx):
                sealed_count += 1
            pos += 20
    elif be_magic == FAT_MAGIC_64:
        nfat = struct.unpack_from(">I", buf, 4)[0]
        pos = 8
        for _ in range(nfat):
            _, _, offset, size, _, _ = struct.unpack_from(">IIQQII", buf, pos)
            if seal_macho_slice(buf, offset, size, brand_ctx):
                sealed_count += 1
            pos += 32
    else:
        if seal_macho_slice(buf, 0, len(buf), brand_ctx):
            sealed_count += 1

    if sealed_count == 0:
        print(f"Error: No 64-bit Mach-O slices sealed in {binary_path}", file=sys.stderr)
        sys.exit(1)

    tmp_path = binary_path + ".seal.tmp"
    with open(tmp_path, "wb") as f:
        f.write(buf)
    os.chmod(tmp_path, os.stat(binary_path).st_mode)
    os.replace(tmp_path, binary_path)


if __name__ == "__main__":
    main()
