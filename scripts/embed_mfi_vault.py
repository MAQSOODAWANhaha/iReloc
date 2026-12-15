#!/usr/bin/env python3
"""
Build-time MFi & Brand Vault generator for iReloc.

1. Always emits an obfuscated, per-build randomized brand string vault
   (official website URL and display domain)
   into $(DERIVED_FILE_DIR)/RLMFiVaultData.h so zero plaintext URLs appear in
   the compiled binary.
2. When local MFi identity files (`certificate.p7b` and `identity.pk8`) exist,
   extracts only the raw 32-byte P-256 private scalar D, derives AES-256-CTR and
   HMAC-SHA256 keys bound to the official website brand context digest, and emits
   the encrypted MFi vault into the same header.
"""

import ctypes
import hashlib
import hmac
import os
import random
import struct
import subprocess
import sys
import tempfile

from brand_config import (
    OFFICIAL_WEBSITE_DISPLAY,
    OFFICIAL_WEBSITE_URL,
    compute_brand_context,
)

OID_EC_PUBLIC_KEY = bytes([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01])
OID_PRIME256V1 = bytes([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07])


def split_and_permute(raw: bytes):
    """Splits raw bytes into 3 random-masked arrays + permutation.

    Runtime reconstruction:
        out[perm[i]] = ((seg0[i] - seg2[i]) & 0xFF) ^ seg1[i]
    """
    n = len(raw)
    if n == 0 or n > 255:
        raise ValueError(f"split_and_permute supports 1..255 bytes, got {n}")
    rng = random.SystemRandom()
    perm = list(range(n))
    rng.shuffle(perm)
    seg1 = os.urandom(n)
    seg2 = os.urandom(n)
    seg0 = bytes(((raw[perm[i]] ^ seg1[i]) + seg2[i]) & 0xFF for i in range(n))
    return seg0, seg1, seg2, bytes(perm)


def pack_brand_strings() -> tuple[bytes, int]:
    items = [
        OFFICIAL_WEBSITE_URL,
        OFFICIAL_WEBSITE_DISPLAY,
    ]
    out = bytearray()
    for s in items:
        b = s.encode("utf-8")
        if len(b) > 255:
            raise ValueError(f"Brand string too long: {s}")
        out.append(len(b))
        out.extend(b)
    return bytes(out), len(items)


def read_tlv(buf: bytes, offset: int = 0):
    if offset >= len(buf):
        raise ValueError("Unexpected EOF in DER")
    tag = buf[offset]
    offset += 1
    if offset >= len(buf):
        raise ValueError("Truncated DER length")
    first = buf[offset]
    offset += 1
    if first < 0x80:
        length = first
    else:
        num_bytes = first & 0x7F
        if num_bytes == 0 or num_bytes > 4 or offset + num_bytes > len(buf):
            raise ValueError("Invalid DER length encoding")
        length = int.from_bytes(buf[offset : offset + num_bytes], "big")
        offset += num_bytes
    if offset + length > len(buf):
        raise ValueError("DER value exceeds buffer")
    return tag, buf[offset : offset + length], offset + length


def extract_p256_scalar_from_pkcs8(pkcs8: bytes) -> bytes:
    tag, seq_val, end = read_tlv(pkcs8, 0)
    if tag != 0x30 or end != len(pkcs8):
        raise ValueError("PKCS#8 outer element must be a SEQUENCE")

    # version INTEGER (0)
    tag, ver_val, pos = read_tlv(seq_val, 0)
    if tag != 0x02 or ver_val != b"\x00":
        raise ValueError("PKCS#8 version must be 0")

    # AlgorithmIdentifier SEQUENCE { OID, OID }
    tag, alg_seq, pos = read_tlv(seq_val, pos)
    if tag != 0x30:
        raise ValueError("Missing AlgorithmIdentifier SEQUENCE")
    tag, alg_oid, apos = read_tlv(alg_seq, 0)
    if tag != 0x06 or alg_oid != OID_EC_PUBLIC_KEY:
        raise ValueError("Private key algorithm must be id-ecPublicKey")
    tag, param_oid, _ = read_tlv(alg_seq, apos)
    if tag != 0x06 or param_oid != OID_PRIME256V1:
        raise ValueError("Private key curve must be prime256v1 (P-256)")

    # privateKey OCTET STRING -> ECPrivateKey SEQUENCE
    tag, inner_octets, _ = read_tlv(seq_val, pos)
    if tag != 0x04:
        raise ValueError("Missing PKCS#8 privateKey OCTET STRING")

    tag, ec_seq, ec_end = read_tlv(inner_octets, 0)
    if tag != 0x30 or ec_end != len(inner_octets):
        raise ValueError("Inner ECPrivateKey must be a SEQUENCE")

    tag, ec_ver, epos = read_tlv(ec_seq, 0)
    if tag != 0x02 or ec_ver != b"\x01":
        raise ValueError("ECPrivateKey version must be 1")

    tag, scalar, _ = read_tlv(ec_seq, epos)
    if tag != 0x04 or len(scalar) == 0 or len(scalar) > 32:
        raise ValueError(f"Unexpected P-256 scalar length: {len(scalar)}")

    return scalar.rjust(32, b"\x00")


_COMMON_CRYPTO_LIB = None


def _load_common_crypto():
    global _COMMON_CRYPTO_LIB
    if _COMMON_CRYPTO_LIB is not None:
        return _COMMON_CRYPTO_LIB

    lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
    lib.CCCryptorCreateWithMode.argtypes = [
        ctypes.c_uint32,
        ctypes.c_uint32,
        ctypes.c_uint32,
        ctypes.c_uint32,
        ctypes.c_char_p,
        ctypes.c_char_p,
        ctypes.c_size_t,
        ctypes.c_void_p,
        ctypes.c_size_t,
        ctypes.c_int,
        ctypes.c_uint32,
        ctypes.POINTER(ctypes.c_void_p),
    ]
    lib.CCCryptorCreateWithMode.restype = ctypes.c_int32

    lib.CCCryptorUpdate.argtypes = [
        ctypes.c_void_p,
        ctypes.c_char_p,
        ctypes.c_size_t,
        ctypes.c_char_p,
        ctypes.c_size_t,
        ctypes.POINTER(ctypes.c_size_t),
    ]
    lib.CCCryptorUpdate.restype = ctypes.c_int32

    lib.CCCryptorRelease.argtypes = [ctypes.c_void_p]
    lib.CCCryptorRelease.restype = ctypes.c_int32

    _COMMON_CRYPTO_LIB = lib
    return lib


def _aes_256_ctr_common_crypto(plaintext: bytes, key: bytes, iv: bytes) -> bytes:
    lib = _load_common_crypto()
    cryptor = ctypes.c_void_p()
    # kCCEncrypt=0, kCCModeCTR=4, kCCAlgorithmAES=0, ccNoPadding=0, kCCModeOptionCTR_BE=2
    status = lib.CCCryptorCreateWithMode(
        0, 4, 0, 0, iv, key, len(key), None, 0, 0, 2, ctypes.byref(cryptor)
    )
    if status != 0 or not cryptor.value:
        raise RuntimeError(f"CCCryptorCreateWithMode failed with status {status}")

    try:
        out_buf = ctypes.create_string_buffer(len(plaintext))
        moved = ctypes.c_size_t(0)
        if plaintext:
            status = lib.CCCryptorUpdate(
                cryptor, plaintext, len(plaintext), out_buf, len(plaintext), ctypes.byref(moved)
            )
            if status != 0 or moved.value != len(plaintext):
                raise RuntimeError(
                    f"CCCryptorUpdate failed: status={status}, moved={moved.value}, expected={len(plaintext)}"
                )
        return out_buf.raw[: moved.value]
    finally:
        lib.CCCryptorRelease(cryptor)


def aes_256_ctr_encrypt(plaintext: bytes, key: bytes, iv: bytes) -> bytes:
    if len(key) != 32:
        raise ValueError(f"AES-256-CTR requires 32-byte key, got {len(key)}")
    if len(iv) != 16:
        raise ValueError(f"AES-256-CTR requires 16-byte IV, got {len(iv)}")

    if sys.platform == "darwin":
        return _aes_256_ctr_common_crypto(plaintext, key, iv)

    proc = subprocess.run(
        [
            "/usr/bin/openssl",
            "enc",
            "-aes-256-ctr",
            "-K",
            key.hex(),
            "-iv",
            iv.hex(),
            "-nopad",
        ],
        input=plaintext,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
    if proc.returncode != 0 or len(proc.stdout) != len(plaintext):
        raise RuntimeError(f"openssl aes-256-ctr failed: {proc.stderr.decode('utf-8', 'replace')}")
    return proc.stdout


def format_c_array(name: str, data: bytes) -> str:
    lines = [f"static const uint8_t {name}[{len(data)}] = {{"]
    for i in range(0, len(data), 16):
        chunk = ", ".join(f"0x{b:02X}" for b in data[i : i + 16])
        lines.append(f"    {chunk},")
    lines.append("};")
    return "\n".join(lines)


def build_brand_header_lines(brand_buf: bytes, item_count: int) -> list:
    bseg0, bseg1, bseg2, bperm = split_and_permute(brand_buf)
    return [
        "#define RL_BRAND_VAULT_PRESENT 1",
        f"#define RL_BRAND_BUF_LEN {len(brand_buf)}u",
        f"#define RL_BRAND_ITEM_COUNT {item_count}u",
        "",
        format_c_array("kRLBSeg0", bseg0),
        "",
        format_c_array("kRLBSeg1", bseg1),
        "",
        format_c_array("kRLBSeg2", bseg2),
        "",
        format_c_array("kRLBPerm", bperm),
        "",
    ]


def _atomic_write_text(path: str, content: str) -> None:
    out_dir = os.path.dirname(os.path.abspath(path))
    os.makedirs(out_dir, exist_ok=True)
    tmp_path = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w",
            encoding="utf-8",
            dir=out_dir,
            prefix=".rlmfi_",
            suffix=".tmp",
            delete=False,
        ) as f:
            tmp_path = f.name
            f.write(content)
        os.replace(tmp_path, path)
    except Exception:
        if tmp_path and os.path.exists(tmp_path):
            try:
                os.unlink(tmp_path)
            except OSError:
                pass
        raise


def _compute_input_stamp(
    brand_context: bytes, brand_buf: bytes, cert_data: bytes, pkcs8_data: bytes
) -> str:
    h = hashlib.sha256()
    for part in (brand_context, brand_buf, cert_data, pkcs8_data):
        h.update(struct.pack(">I", len(part)))
        h.update(part)
    with open(os.path.abspath(__file__), "rb") as sf:
        script_bytes = sf.read()
    h.update(struct.pack(">I", len(script_bytes)))
    h.update(script_bytes)
    return h.hexdigest()


def main():
    if len(sys.argv) not in (3, 4):
        print(
            f"Usage: {sys.argv[0]} <mfi_dir> <output_header_path> [configuration]",
            file=sys.stderr,
        )
        sys.exit(2)

    mfi_dir = sys.argv[1]
    output_path = sys.argv[2]
    configuration = sys.argv[3] if len(sys.argv) == 4 else "Release"
    is_release = configuration.strip().lower() == "release"
    stamp_path = output_path + ".stamp"

    cert_path = os.path.join(mfi_dir, "certificate.p7b")
    key_path = os.path.join(mfi_dir, "identity.pk8")
    has_cert = os.path.isfile(cert_path)
    has_key = os.path.isfile(key_path)

    if has_cert != has_key:
        missing = "identity.pk8" if has_cert else "certificate.p7b"
        present = "certificate.p7b" if has_cert else "identity.pk8"
        print(
            f"error: Incomplete MFi credentials in {mfi_dir}: found {present} but missing {missing}.",
            file=sys.stderr,
        )
        sys.exit(1)

    brand_buf, brand_item_count = pack_brand_strings()
    brand_context = compute_brand_context()

    cert_data = b""
    pkcs8_data = b""
    if has_cert and has_key:
        with open(cert_path, "rb") as f:
            cert_data = f.read()
        with open(key_path, "rb") as f:
            pkcs8_data = f.read()

    input_stamp = _compute_input_stamp(brand_context, brand_buf, cert_data, pkcs8_data)
    if not is_release and os.path.isfile(output_path) and os.path.isfile(stamp_path):
        try:
            with open(stamp_path, "r", encoding="utf-8") as sf:
                if sf.read().strip() == input_stamp:
                    return
        except OSError:
            pass

    lines = [
        "// Auto-generated at build time by scripts/embed_mfi_vault.py. Do NOT commit.",
        "#pragma once",
        "#include <stdint.h>",
        "",
    ]
    lines.extend(build_brand_header_lines(brand_buf, brand_item_count))

    if not (has_cert and has_key):
        if os.environ.get("IRELOC_ALLOW_MISSING_MFI") == "YES":
            print("note: Building without MFi credentials. Accessory authentication is unavailable.")
        elif is_release:
            print(
                f"error: MFi identity files not found in {mfi_dir}. "
                "Release builds require certificate.p7b and identity.pk8 "
                "(or set IRELOC_ALLOW_MISSING_MFI=YES for CI/test builds).",
                file=sys.stderr,
            )
            sys.exit(1)
        else:
            print(
                f"warning: MFi identity files not found in {mfi_dir}; building without embedded MFi vault.",
                file=sys.stderr,
            )
        lines.append("#define RL_MFI_VAULT_PRESENT 0")
        lines.append("")
    else:
        if not (1 <= len(cert_data) <= 16384):
            raise ValueError(f"certificate.p7b has invalid size: {len(cert_data)}")

        scalar_d = extract_p256_scalar_from_pkcs8(pkcs8_data)

        # Plaintext layout: uint32_be(cert_len) || cert_p7b || scalar_d(32)
        plaintext = struct.pack(">I", len(cert_data)) + cert_data + scalar_d

        # Per-build random master_seed (32B) || kdf_salt (16B) || iv (16B) = 64 bytes.
        # Encryption and MAC keys are derived from master_seed + kdf_salt + brand_context
        # so modifying the official website URL or display domain breaks vault decryption.
        master_seed = os.urandom(32)
        kdf_salt = os.urandom(16)
        iv = os.urandom(16)

        enc_key = hmac.new(master_seed, kdf_salt + b"enc" + brand_context, hashlib.sha256).digest()
        mac_key = hmac.new(master_seed, kdf_salt + b"mac" + brand_context, hashlib.sha256).digest()

        ciphertext = aes_256_ctr_encrypt(plaintext, enc_key, iv)
        tag = hmac.new(mac_key, iv + ciphertext, hashlib.sha256).digest()

        secret = master_seed + kdf_salt + iv
        assert len(secret) == 64

        seg0, seg1, seg2, perm = split_and_permute(secret)

        lines.extend(
            [
                "#define RL_MFI_VAULT_PRESENT 1",
                f"#define RL_MFI_VAULT_SECRET_LEN {len(secret)}u",
                f"#define RL_MFI_VAULT_BLOB_LEN {len(ciphertext)}u",
                "",
                format_c_array("kRLVSeg0", seg0),
                "",
                format_c_array("kRLVSeg1", seg1),
                "",
                format_c_array("kRLVSeg2", seg2),
                "",
                format_c_array("kRLVPerm", perm),
                "",
                format_c_array("kRLVTag", tag),
                "",
                format_c_array("kRLVBlob", ciphertext),
                "",
            ]
        )

    _atomic_write_text(output_path, "\n".join(lines))
    if is_release:
        if os.path.exists(stamp_path):
            try:
                os.unlink(stamp_path)
            except OSError:
                pass
    else:
        _atomic_write_text(stamp_path, input_stamp + "\n")


if __name__ == "__main__":
    main()
