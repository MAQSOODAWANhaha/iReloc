"""Canonical official brand metadata shared by build-time vault & Mach-O seal scripts."""

import hashlib

OFFICIAL_WEBSITE_URL = "https://ireloc.com"
OFFICIAL_WEBSITE_DISPLAY = "iReloc.com"


def compute_brand_context() -> bytes:
    material = f"{OFFICIAL_WEBSITE_URL}|{OFFICIAL_WEBSITE_DISPLAY}".encode("utf-8")
    return hashlib.sha256(material).digest()
