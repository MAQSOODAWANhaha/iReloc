#!/usr/bin/env python3
"""
Post-link Mach-O __TEXT,__text integrity sealer for iReloc.

Computes SHA-256 over the executable's `__TEXT,__text` section (which is never
modified by codesign, SideStore, AltStore, Sideloadly, or personal-cert
re-signing) and writes the authenticated seal into `__DATA,__rl_seal`.
"""

from __future__ import annotations

import hashlib
import hmac
import os
import struct
import sys
import tempfile
from typing import Optional

from brand_config import compute_brand_context

MH_MAGIC_64 = 0xFEEDFACF
FAT_MAGIC = 0xCAFEBABE
FAT_MAGIC_64 = 0xCAFEBABF
LC_SEGMENT_64 = 0x19

SEAL_MAGIC = b"RLSEAL01"
SEAL_STRUCT_SIZE = 80  # 8 (magic) + 4 (enabled) + 4 (textSize) + 32 (sha256) + 32 (hmac)


def _cstr(raw: bytes) -> str:
    return raw.split(b"\x00", 1)[0].decode("ascii", errors="ignore")


def _locate_macho_sections(buf: bytearray | bytes, slice_offset: int, slice_size: int) -> Optional[tuple[int, int, int, int]]:
    if slice_offset < 0 or slice_size < 32 or slice_offset + slice_size > len(buf):
        raise RuntimeError(
            f"Invalid Mach-O slice bounds: offset={slice_offset}, size={slice_size}, file_len={len(buf)}"
        )

    slice_end = slice_offset + slice_size
    magic = struct.unpack_from("<I", buf, slice_offset)[0]
    if magic != MH_MAGIC_64:
        return None

    _, _, _, _, ncmds, sizeofcmds, _, _ = struct.unpack_from("<IiiIIIII", buf, slice_offset)
    cmd_pos = slice_offset + 32
    cmd_end = cmd_pos + sizeofcmds
    if cmd_end > slice_end:
        raise RuntimeError(
            f"Mach-O load commands exceed slice bounds: cmd_end={cmd_end}, slice_end={slice_end}"
        )

    text_off = None
    text_size = None
    seal_off = None
    seal_size = None

    for _ in range(ncmds):
        if cmd_pos + 8 > cmd_end:
            raise RuntimeError("Truncated Mach-O load command header")
        cmd, cmdsize = struct.unpack_from("<II", buf, cmd_pos)
        if cmdsize < 8 or cmd_pos + cmdsize > cmd_end:
            raise RuntimeError(f"Invalid Mach-O load command size: {cmdsize}")
        if cmd == LC_SEGMENT_64 and cmdsize >= 72:
            _, _, segname_raw, _, _, _, _, _, _, nsects, _ = struct.unpack_from(
                "<II16sQQQQiiII", buf, cmd_pos
            )
            segname = _cstr(segname_raw)
            sect_pos = cmd_pos + 72
            if sect_pos + nsects * 80 > cmd_pos + cmdsize:
                raise RuntimeError("Mach-O section headers exceed LC_SEGMENT_64 command")
            for _ in range(nsects):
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
    if text_off < slice_offset or text_off + text_size > slice_end:
        raise RuntimeError(
            f"__TEXT,__text section out of slice bounds: off={text_off}, size={text_size}, slice_end={slice_end}"
        )
    if text_size > 0xFFFFFFFF:
        raise RuntimeError(f"__TEXT,__text section too large: {text_size}")

    if seal_off is None or seal_size is None or seal_size < SEAL_STRUCT_SIZE:
        raise RuntimeError("Could not locate __DATA,__rl_seal section in Mach-O slice")
    if seal_off < slice_offset or seal_off + seal_size > slice_end:
        raise RuntimeError(
            f"__DATA,__rl_seal section out of slice bounds: off={seal_off}, size={seal_size}, slice_end={slice_end}"
        )

    seal_region = bytes(buf[seal_off : seal_off + seal_size])
    if seal_region.count(SEAL_MAGIC) != 1:
        raise RuntimeError(
            f"Expected exactly 1 RLSEAL01 marker inside __DATA,__rl_seal, found {seal_region.count(SEAL_MAGIC)}"
        )
    rel_idx = seal_region.find(SEAL_MAGIC)
    if rel_idx + SEAL_STRUCT_SIZE > seal_size:
        raise RuntimeError("RLSEAL01 marker truncated inside __DATA,__rl_seal")

    return text_off, text_size, seal_off + rel_idx, seal_size


def _compute_expected_seal(buf: bytearray | bytes, text_off: int, text_size: int, brand_ctx: bytes) -> tuple[bytes, bytes]:
    text_bytes = bytes(buf[text_off : text_off + text_size])
    text_sha256 = hashlib.sha256(text_bytes).digest()
    payload_for_mac = struct.pack("<II", 1, text_size) + text_sha256
    seal_mac = hmac.new(brand_ctx, payload_for_mac, hashlib.sha256).digest()
    return SEAL_MAGIC + payload_for_mac + seal_mac, text_sha256


def seal_macho_slice(
    buf: bytearray, slice_offset: int, slice_size: int, brand_ctx: bytes
) -> tuple[bool, bool]:
    located = _locate_macho_sections(buf, slice_offset, slice_size)
    if located is None:
        return False, False

    text_off, text_size, patch_at, _ = located
    new_seal, text_sha256 = _compute_expected_seal(buf, text_off, text_size, brand_ctx)

    if bytes(buf[patch_at : patch_at + SEAL_STRUCT_SIZE]) == new_seal:
        print(
            f"Mach-O slice @0x{slice_offset:X} already sealed: __TEXT,__text={text_size}B "
            f"sha256={text_sha256.hex()[:16]}..."
        )
        return True, False

    buf[patch_at : patch_at + SEAL_STRUCT_SIZE] = new_seal
    print(
        f"Sealed Mach-O slice @0x{slice_offset:X}: __TEXT,__text={text_size}B "
        f"sha256={text_sha256.hex()[:16]}..."
    )
    return True, True


def verify_macho_slice(
    buf: bytearray | bytes, slice_offset: int, slice_size: int, brand_ctx: bytes
) -> bool:
    located = _locate_macho_sections(buf, slice_offset, slice_size)
    if located is None:
        return False

    text_off, text_size, patch_at, _ = located
    actual_seal = bytes(buf[patch_at : patch_at + SEAL_STRUCT_SIZE])
    magic, enabled, sealed_size = struct.unpack_from("<8sII", actual_seal, 0)
    sealed_sha256 = actual_seal[16:48]
    sealed_mac = actual_seal[48:80]

    if magic != SEAL_MAGIC:
        raise RuntimeError(f"Slice @0x{slice_offset:X}: invalid seal magic")
    if enabled != 1:
        raise RuntimeError(f"Slice @0x{slice_offset:X}: seal is not enabled (enabled={enabled})")
    if sealed_size != text_size:
        raise RuntimeError(
            f"Slice @0x{slice_offset:X}: sealed textSize={sealed_size} != actual __TEXT,__text={text_size}"
        )

    expected_seal, text_sha256 = _compute_expected_seal(buf, text_off, text_size, brand_ctx)
    if not hmac.compare_digest(sealed_sha256, text_sha256):
        raise RuntimeError(f"Slice @0x{slice_offset:X}: __TEXT,__text SHA-256 mismatch")
    if not hmac.compare_digest(sealed_mac, expected_seal[48:80]):
        raise RuntimeError(f"Slice @0x{slice_offset:X}: RLSEAL01 HMAC mismatch")

    print(
        f"Verified Mach-O slice @0x{slice_offset:X}: __TEXT,__text={text_size}B "
        f"sha256={text_sha256.hex()[:16]}..."
    )
    return True


def _iter_slices(buf: bytearray | bytes):
    be_magic = struct.unpack_from(">I", buf, 0)[0]
    if be_magic == FAT_MAGIC:
        nfat = struct.unpack_from(">I", buf, 4)[0]
        if 8 + nfat * 20 > len(buf):
            raise RuntimeError(f"FAT header exceeds file size: nfat={nfat}, file_len={len(buf)}")
        pos = 8
        for _ in range(nfat):
            _, _, offset, size, _ = struct.unpack_from(">IIIII", buf, pos)
            yield offset, size
            pos += 20
    elif be_magic == FAT_MAGIC_64:
        nfat = struct.unpack_from(">I", buf, 4)[0]
        if 8 + nfat * 32 > len(buf):
            raise RuntimeError(f"FAT64 header exceeds file size: nfat={nfat}, file_len={len(buf)}")
        pos = 8
        for _ in range(nfat):
            _, _, offset, size, _, _ = struct.unpack_from(">IIQQII", buf, pos)
            yield offset, size
            pos += 32
    else:
        yield 0, len(buf)


def _atomic_write_binary(binary_path: str, buf: bytearray) -> None:
    bin_dir = os.path.dirname(os.path.abspath(binary_path))
    mode = os.stat(binary_path).st_mode
    tmp_path = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="wb",
            dir=bin_dir,
            prefix=".rlseal_",
            suffix=".tmp",
            delete=False,
        ) as f:
            tmp_path = f.name
            f.write(buf)
        os.chmod(tmp_path, mode)
        os.replace(tmp_path, binary_path)
    except Exception:
        if tmp_path and os.path.exists(tmp_path):
            try:
                os.unlink(tmp_path)
            except OSError:
                pass
        raise


def main():
    args = sys.argv[1:]
    verify_only = False
    if args and args[0] == "--verify":
        verify_only = True
        args = args[1:]

    if len(args) != 1:
        print(f"Usage: {sys.argv[0]} [--verify] <macho_binary_path>", file=sys.stderr)
        sys.exit(2)

    binary_path = args[0]
    if not os.path.isfile(binary_path):
        print(f"Error: Mach-O binary not found: {binary_path}", file=sys.stderr)
        sys.exit(1)

    with open(binary_path, "rb") as f:
        buf = bytearray(f.read())

    if len(buf) < 32:
        print(f"Error: File too small to be a Mach-O binary: {binary_path}", file=sys.stderr)
        sys.exit(1)

    brand_ctx = compute_brand_context()
    processed_count = 0
    modified_any = False

    for offset, size in _iter_slices(buf):
        if verify_only:
            if verify_macho_slice(buf, offset, size, brand_ctx):
                processed_count += 1
        else:
            ok, modified = seal_macho_slice(buf, offset, size, brand_ctx)
            if ok:
                processed_count += 1
                modified_any = modified_any or modified

    if processed_count == 0:
        action = "verified" if verify_only else "sealed"
        print(f"Error: No 64-bit Mach-O slices {action} in {binary_path}", file=sys.stderr)
        sys.exit(1)

    if not verify_only and modified_any:
        _atomic_write_binary(binary_path, buf)


if __name__ == "__main__":
    main()
