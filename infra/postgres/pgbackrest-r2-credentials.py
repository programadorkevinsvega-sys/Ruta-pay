#!/usr/bin/env python3
"""Generate short-lived, prefix-scoped Cloudflare R2 credentials for pgBackRest."""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import sys
import time
from datetime import datetime, timezone
from urllib.parse import urlparse


def fail(message: str) -> "NoReturn":
    print(message, file=sys.stderr)
    raise SystemExit(1)


def b64url(value: bytes) -> str:
    return base64.urlsafe_b64encode(value).decode("ascii").rstrip("=")


def main() -> None:
    if len(sys.argv) != 4:
        fail("invalid credential helper configuration")

    account_id, bucket, prefix = sys.argv[1:]
    endpoint = f"https://{account_id}.r2.cloudflarestorage.com"
    if not all((account_id, bucket, prefix)):
        fail("R2 credential helper configuration is incomplete")
    if not prefix.endswith("/") or prefix.startswith("/"):
        fail("R2 credential prefix must be a relative path ending in '/'")

    try:
        with open("/run/pgbackrest/r2-parent.json", encoding="utf-8") as secret_file:
            secret = json.load(secret_file)
        parent_key_id = secret["parentAccessKeyId"]
        parent_secret = secret["parentSecretAccessKey"]
    except (OSError, json.JSONDecodeError, KeyError, TypeError):
        fail("could not load the R2 parent credential cache")

    issued_at = int(time.time())
    # Covers long backup/restore commands while staying below Cloudflare's
    # seven-day maximum; credentials remain bucket- and prefix-scoped.
    ttl_seconds = 86400
    claims = {
        "bucket": bucket,
        "scope": "object-read-write",
        "paths": {"prefixPaths": [prefix], "objectPaths": []},
        "iss": parent_key_id,
        "sub": account_id,
        "aud": urlparse(endpoint).netloc,
        "iat": issued_at,
        "exp": issued_at + ttl_seconds,
    }
    header = {"alg": "HS256", "typ": "JWT"}
    encoded_header = b64url(json.dumps(header, separators=(",", ":")).encode())
    encoded_claims = b64url(json.dumps(claims, separators=(",", ":")).encode())
    signing_input = f"{encoded_header}.{encoded_claims}"
    signature = hmac.new(
        parent_secret.encode("utf-8"), signing_input.encode("ascii"), hashlib.sha256
    ).digest()
    signed_jwt = f"{signing_input}.{b64url(signature)}"
    session_token = base64.b64encode(f"jwt/{signed_jwt}".encode("ascii")).decode("ascii")
    temporary_secret = hashlib.sha256(signed_jwt.encode("ascii")).hexdigest()
    expires_at = datetime.fromtimestamp(issued_at + ttl_seconds, timezone.utc)
    credential = {
        "Version": 1,
        "AccessKeyId": parent_key_id,
        "SecretAccessKey": temporary_secret,
        "SessionToken": session_token,
        "Expiration": expires_at.isoformat().replace("+00:00", "Z"),
    }
    sys.stdout.write(json.dumps(credential, separators=(",", ":")))


if __name__ == "__main__":
    main()
