"""Helpers a collection script imports inside the collection container (data rules S7 4.2, 3-1).

A collection script fetches with `fetch()` and writes with `output()`; nothing else is needed:

    import collectlib
    data = collectlib.fetch("https://example.org/file.csv")
    collectlib.output("file.csv").write_bytes(data)
    collectlib.note("rows", 123)

- `fetch` only reads URLs under the prefixes the signed policy lists for the source
  (COLLECT_ALLOWED_PREFIXES), stops above the policy's byte limit (COLLECT_MAX_BYTES), and logs
  every request (URL, status, bytes, sha256) for SOURCE.md. It sends no credentials.
- `output` returns a path inside /staging (the only writable mount). Names are lower-case
  letters, digits, '.', '-', '_' so the manifest's order is the same on Linux and Windows.
- `note` adds a line to SOURCE.md (counts, date ranges, ...).
This is a record and a guard against mistakes, not a network boundary (the destination is not
enforced by a proxy: plan §4.2, item B).
"""
from __future__ import annotations

import hashlib
import os
import re
import urllib.error
import urllib.request
from pathlib import Path, PurePosixPath

STAGING = Path(os.environ.get("COLLECT_STAGING", "/staging"))
CHUNK = 1 << 16
NAME_RE = re.compile(r"^[a-z0-9][a-z0-9._-]{0,127}$")
OWN_FILES = {"MANIFEST.sha256", "MANIFEST.tsv", "SOURCE.md"}
USER_AGENT = "research-data-collector/1 (scripted, one request per file)"

requests: list[dict] = []
notes: list[tuple[str, str]] = []
_fetched_bytes = 0


class CollectError(Exception):
    """The collection must stop (the staging folder is left for a person to look at)."""


def allowed_prefixes() -> list[str]:
    return [p for p in os.environ.get("COLLECT_ALLOWED_PREFIXES", "").split() if p]


def max_bytes() -> int:
    return int(os.environ.get("COLLECT_MAX_BYTES", "0") or 0)


def _check_url(url: str) -> None:
    if not url.startswith("https://"):
        raise CollectError(f"only https URLs are fetched: {url}")
    prefixes = allowed_prefixes()
    if not any(url.startswith(p) for p in prefixes):
        raise CollectError(f"{url} is not under the source's prefixes in the policy: {prefixes}")


def fetch(url: str, timeout: float = 60.0) -> bytes:
    """GET one URL under the policy's prefixes; returns the body. Redirects outside them stop."""
    global _fetched_bytes
    _check_url(url)
    limit = max_bytes()
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    entry = {"url": url, "status": None, "bytes": 0, "sha256": None}
    requests.append(entry)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            final = resp.geturl()
            if final != url:
                entry["redirected_to"] = final
                _check_url(final)
            entry["status"] = resp.status
            h = hashlib.sha256()
            parts = []
            while True:
                chunk = resp.read(CHUNK)
                if not chunk:
                    break
                _fetched_bytes += len(chunk)
                entry["bytes"] += len(chunk)
                if limit and _fetched_bytes > limit:
                    raise CollectError(f"over the policy's limit of {limit} bytes; stopped")
                h.update(chunk)
                parts.append(chunk)
    except urllib.error.HTTPError as exc:
        entry["status"] = exc.code
        raise CollectError(f"{url}: HTTP {exc.code}") from None
    entry["sha256"] = h.hexdigest()
    return b"".join(parts)


def output(rel: str) -> Path:
    """A path in /staging for one output file (sub-folders allowed)."""
    parts = PurePosixPath(rel).parts
    if not parts or any(not NAME_RE.match(p) for p in parts) or rel.startswith("/"):
        raise CollectError(f"output name {rel!r}: lower-case letters, digits, '.', '-', '_' only")
    if len(parts) == 1 and parts[0] in {n.lower() for n in OWN_FILES}:
        raise CollectError(f"{rel} is written by the container itself")
    path = STAGING.joinpath(*parts)
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.exists():
        raise CollectError(f"{rel} exists already; nothing is overwritten")
    return path


def note(key: str, value) -> None:
    notes.append((str(key), str(value)))
