#!/usr/bin/env python3
"""Deterministic cross-language test vector generator for Sidecarchy Phase 0.

Generates TEST-ONLY P-256 keypairs, 91-byte DER SPKI + SHA-256 pins,
RFC 5280 self-signed X.509 v3 DER certs (UTCTime notBefore, GeneralizedTime
99991231235959Z notAfter), deterministic device IDs, pairing discovery tags,
and pv-3 framing/demux/Annex-B fixtures.

DO NOT use these deterministic keys outside automated test suites.
"""

from __future__ import annotations

import base64
import datetime
import hashlib
import json
import struct
from pathlib import Path

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID

SPKI_P256_PREFIX = bytes.fromhex(
    "3059301306072a8648ce3d020106082a8648ce3d030107034200"
)
ID_DOMAIN = b"sidecarchy-id-v1"
PAIR_TAG_DOMAIN = b"sidecarchy-pair-tag-v1"


def b64url_nopad(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def derive_id(spki_der: bytes) -> str:
    digest = bytearray(hashlib.sha256(ID_DOMAIN + spki_der).digest()[:16])
    digest[6] = (digest[6] & 0x0F) | 0x40
    digest[8] = (digest[8] & 0x3F) | 0x80
    h = digest.hex()
    return f"{h[0:8]}-{h[8:12]}-{h[12:16]}-{h[16:20]}-{h[20:32]}"


def pair_tag(tok_bytes: bytes) -> str:
    assert len(tok_bytes) == 16
    return hashlib.sha256(PAIR_TAG_DOMAIN + tok_bytes).digest()[:8].hex()


def short_fp(spki_sha256: bytes) -> str:
    h = spki_sha256[:4].hex().upper()
    return f"{h[0:4]}-{h[4:8]}"


def make_identity(label: str, private_scalar: int, serial: int) -> dict:
    key = ec.derive_private_key(private_scalar, ec.SECP256R1())
    pub = key.public_key()
    spki_der = pub.public_bytes(
        serialization.Encoding.DER,
        serialization.PublicFormat.SubjectPublicKeyInfo,
    )
    sec1_uncompressed = pub.public_bytes(
        serialization.Encoding.X962,
        serialization.PublicFormat.UncompressedPoint,
    )
    assert len(spki_der) == 91, f"expected 91-byte SPKI, got {len(spki_der)}"
    assert spki_der == SPKI_P256_PREFIX + sec1_uncompressed

    spki_sha256 = hashlib.sha256(spki_der).digest()
    dev_id = derive_id(spki_der)

    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "sidecarchy")])
    not_before = datetime.datetime(2025, 1, 1, 0, 0, 0, tzinfo=datetime.timezone.utc)
    not_after = datetime.datetime(9999, 12, 31, 23, 59, 59, tzinfo=datetime.timezone.utc)

    cert = (
        x509.CertificateBuilder()
        .subject_name(name)
        .issuer_name(name)
        .public_key(pub)
        .serial_number(serial)
        .not_valid_before(not_before)
        .not_valid_after(not_after)
        .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
        .add_extension(
            x509.KeyUsage(
                digital_signature=True,
                content_commitment=False,
                key_encipherment=False,
                data_encipherment=False,
                key_agreement=False,
                key_cert_sign=False,
                crl_sign=False,
                encipher_only=False,
                decipher_only=False,
            ),
            critical=True,
        )
        .add_extension(
            x509.ExtendedKeyUsage(
                [ExtendedKeyUsageOID.SERVER_AUTH, ExtendedKeyUsageOID.CLIENT_AUTH]
            ),
            critical=False,
        )
        .add_extension(
            x509.SubjectAlternativeName([x509.DNSName(f"{dev_id}.sidecarchy.local")]),
            critical=False,
        )
        .sign(key, hashes.SHA256())
    )

    cert_der = cert.public_bytes(serialization.Encoding.DER)
    cert_pem = cert.public_bytes(serialization.Encoding.PEM).decode("ascii")
    pkcs8_der = key.private_bytes(
        serialization.Encoding.DER,
        serialization.PrivateFormat.PKCS8,
        serialization.NoEncryption(),
    )
    pkcs8_pem = key.private_bytes(
        serialization.Encoding.PEM,
        serialization.PrivateFormat.PKCS8,
        serialization.NoEncryption(),
    ).decode("ascii")

    return {
        "label": label,
        "test_only_warning": "DETERMINISTIC TEST VECTOR KEY — NEVER USE IN PRODUCTION",
        "serial_hex": f"{serial:032x}",
        "raw_public_key_sec1_hex": sec1_uncompressed.hex(),
        "spki_der_hex": spki_der.hex(),
        "spki_sha256_hex": spki_sha256.hex(),
        "spki_sha256_b64url": b64url_nopad(spki_sha256),
        "spki_short_fp": short_fp(spki_sha256),
        "derived_id": dev_id,
        "san_dns": f"{dev_id}.sidecarchy.local",
        "cert_der_b64": base64.b64encode(cert_der).decode("ascii"),
        "cert_pem": cert_pem,
        "private_key_pkcs8_der_b64": base64.b64encode(pkcs8_der).decode("ascii"),
        "private_key_pkcs8_pem": pkcs8_pem,
    }


def encode_frame(payload: bytes) -> bytes:
    return struct.pack(">I", len(payload)) + payload


def main() -> None:
    sender = make_identity(
        label="test-sender",
        private_scalar=int(
            "11223344556677889900aabbccddeeff11223344556677889900aabbccddeeff", 16
        ),
        serial=int("0102030405060708090a0b0c0d0e0f10", 16),
    )
    receiver = make_identity(
        label="test-receiver",
        private_scalar=int(
            "223344556677889900aabbccddeeff11223344556677889900aabbccddeeff11", 16
        ),
        serial=int("1112131415161718191a1b1c1d1e1f20", 16),
    )
    rogue = make_identity(
        label="test-rogue-wrong-key",
        private_scalar=int(
            "3344556677889900aabbccddeeff11223344556677889900aabbccddeeff1122", 16
        ),
        serial=int("2122232425262728292a2b2c2d2e2f30", 16),
    )

    tokens = [
        bytes.fromhex("000102030405060708090a0b0c0d0e0f"),
        bytes.fromhex("ffeeddccbbaa99887766554433221100"),
        bytes.fromhex("4a7f91c2b80e35d6a0147bc95e23f810"),
    ]
    pairing_vectors = []
    for tok in tokens:
        tok_b64 = b64url_nopad(tok)
        pairing_vectors.append(
            {
                "tok_bytes_hex": tok.hex(),
                "tok_b64url": tok_b64,
                "pair_tag_hex": pair_tag(tok),
                "qr_uri": (
                    f"sidecarchy://pair?v=1&sid={sender['derived_id']}"
                    f"&sfp={sender['spki_sha256_b64url']}&tok={tok_b64}"
                ),
            }
        )

    welcome_payload = b'{"type":"welcome","pv":3,"min":1}'
    hello_payload = (
        f'{{"type":"hello","pixelsWide":2732,"pixelsHigh":2048,"scale":2.0,'
        f'"device":"iPad","id":"{receiver["derived_id"]}","pv":3}}'
    ).encode("utf-8")
    video_telemetry = b'{"cap":1000.5,"snd":1002.25}'
    video_annexb = (
        b"\x00\x00\x00\x01\x67\x42\xc0\x1f"
        b"\x00\x00\x00\x01\x68\xce\x3c\x80"
        b"\x00\x00\x00\x01\x65\x88\x84\x00"
    )
    video_payload = video_telemetry + video_annexb

    doc = {
        "schema": 1,
        "spki_p256_prefix_hex": SPKI_P256_PREFIX.hex(),
        "alpn_streaming": "sidecarchy-od/3",
        "alpn_pairing": "sidecarchy-pair/1",
        "id_domain": ID_DOMAIN.decode("ascii"),
        "pair_tag_domain": PAIR_TAG_DOMAIN.decode("ascii"),
        "identities": {
            "sender": sender,
            "receiver": receiver,
            "rogue": rogue,
        },
        "pairing_tags": pairing_vectors,
        "wire_pv3": {
            "welcome": {
                "payload_utf8": welcome_payload.decode("utf-8"),
                "framed_hex": encode_frame(welcome_payload).hex(),
                "expected_channel": "control",
            },
            "hello": {
                "payload_utf8": hello_payload.decode("utf-8"),
                "framed_hex": encode_frame(hello_payload).hex(),
                "expected_channel": "control",
            },
            "video_keyframe": {
                "telemetry_utf8": video_telemetry.decode("utf-8"),
                "annexb_hex": video_annexb.hex(),
                "payload_hex": video_payload.hex(),
                "framed_hex": encode_frame(video_payload).hex(),
                "expected_channel": "video",
                "expected_nal_types": [7, 8, 5],
            },
            "demux_edge_cases": [
                {
                    "name": "brace_with_nul_is_video",
                    "payload_hex": b'{"x":\x00}'.hex(),
                    "expected_channel": "video",
                },
                {
                    "name": "json_at_32768_is_video",
                    "payload_len": 32768,
                    "first_byte_hex": "7b",
                    "contains_nul": False,
                    "expected_channel": "video",
                },
            ],
        },
    }

    out = Path(__file__).resolve().parent / "phase0-vectors.json"
    out.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8")
    print(f"Wrote {out}")


if __name__ == "__main__":
    main()
