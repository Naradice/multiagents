"""Entrypoint of the collection container (data rules S7 4.2, 3-1). Runs as `python -I`.

1. Checks that /staging (the only writable mount) is empty, and records which other places can be
   written (expected: none but /staging and the in-memory /tmp).
2. Runs the collection script that the launcher exported from the signed main of the research repo
   (/collector/<script>, read-only) with collectlib on the path.
3. Writes SOURCE.md (source, times, URLs read, arguments, script and policy commits, image) and then
   MANIFEST.sha256 / MANIFEST.tsv in the form of ops/preservation/preserve.py, so the host's
   `preserve.py publish` checks them instead of writing its own.
4. Prints one line `COLLECT_SUMMARY {json}` with the cgroup memory peak, for the launcher's record.
On a failure it stops with exit 1 and leaves /staging as it is (never deletes).
"""
from __future__ import annotations

import datetime as dt
import hashlib
import json
import os
import runpy
import signal
import sys
import traceback
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import collectlib  # noqa: E402

STAGING = collectlib.STAGING
COLLECTOR = Path(os.environ.get("COLLECT_COLLECTOR_DIR", "/collector"))
MANIFEST, MANIFEST_TSV, SOURCE = "MANIFEST.sha256", "MANIFEST.tsv", "SOURCE.md"
PROBES = ["/", "/collector", "/opt/collect", "/home", "/etc", "/data", "/out"]


def now() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def memory_peak() -> int | None:
    for p in ("/sys/fs/cgroup/memory.peak", "/sys/fs/cgroup/memory/memory.max_usage_in_bytes"):
        try:
            return int(Path(p).read_text().split()[0])
        except (OSError, ValueError, IndexError):
            continue
    return None


def writable_places() -> dict[str, bool]:
    """Try to create a file in each place; True means the container could write there."""
    out = {}
    for place in PROBES + [str(STAGING), "/tmp"]:
        probe = Path(place) / f".collect-probe-{os.getpid()}"
        try:
            with open(probe, "x"):
                pass
            probe.unlink()
            out[place] = True
        except OSError:
            out[place] = False
    return out


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def list_files(root: Path) -> list[str]:
    # The order preserve.py writes on the Windows host that publishes the version: sorted Paths, which
    # Windows compares part by part, case-insensitively. Data names are lower-case (collectlib), so
    # only SOURCE.md needs this; a plain sort on Linux would put it first and `publish` would stop.
    files = [p.relative_to(root).as_posix() for p in root.rglob("*")
             if p.is_file() and p.relative_to(root).as_posix() not in (MANIFEST, MANIFEST_TSV)]
    return sorted(files, key=lambda rel: [part.lower() for part in rel.split("/")])


def write_new(path: Path, text: str) -> None:
    with open(path, "x", encoding="utf-8", newline="\n") as f:
        f.write(text)


def source_md(env: dict, started: str, ended: str, files: list[tuple[str, int, str]]) -> str:
    args = json.loads(env.get("COLLECT_ARGS") or "[]")
    lines = [
        f"# SOURCE {env.get('COLLECT_DATASET')}@{env.get('COLLECT_VERSION')}",
        "",
        "| item | value |",
        "|---|---|",
        f"| origin | collected |",
        f"| source (policy name) | `{env.get('COLLECT_SOURCE')}` |",
        f"| source terms (policy) | {env.get('COLLECT_TERMS') or '(not given)'} |",
        f"| license (policy) | {env.get('COLLECT_LICENSE') or '(not given)'} |",
        f"| collection run ID | `{env.get('COLLECT_RUN_ID')}` |",
        f"| started / ended (UTC) | {started} / {ended} |",
        f"| script | `{env.get('COLLECT_SCRIPT')}` at policy commit `{env.get('COLLECT_POLICY_COMMIT')}` |",
        f"| policy | `{env.get('COLLECT_POLICY_FILE')}` on `{env.get('COLLECT_POLICY_BRANCH')}` of `{env.get('COLLECT_POLICY_REPO')}` |",
        f"| arguments | `{json.dumps(args, ensure_ascii=False)}` |",
        f"| image | `{env.get('COLLECT_IMAGE')}` |",
        f"| allowed URL prefixes | {', '.join('`' + p + '`' for p in collectlib.allowed_prefixes())} |",
        f"| byte limit | {collectlib.max_bytes() or '(none)'} |",
        f"| files (excluding SOURCE.md and the manifests) | {len(files)} |",
        f"| bytes | {sum(s for _, s, _ in files)} |",
        "",
        "## URLs read",
        "| URL | status | bytes | sha256 |",
        "|---|---|---|---|",
    ]
    for r in collectlib.requests:
        url = r["url"] + (f" -> {r['redirected_to']}" if r.get("redirected_to") else "")
        lines.append(f"| {url} | {r['status']} | {r['bytes']} | `{r['sha256']}` |")
    if not collectlib.requests:
        lines.append("| (none) | | | |")
    lines += ["", "## Notes from the script"]
    lines += [f"- {k}: {v}" for k, v in collectlib.notes] or ["- (none)"]
    lines += ["", "## Files", "| path | bytes | sha256 |", "|---|---|---|"]
    lines += [f"| {rel} | {size} | `{sha}` |" for rel, size, sha in files]
    return "\n".join(lines) + "\n"


def main() -> int:
    env = dict(os.environ)
    summary: dict = {"ok": False}
    timeout = int(env.get("COLLECT_TIMEOUT_SEC", "1800"))
    def on_alarm(*_):
        raise TimeoutError(f"the collection ran over {timeout} s")

    has_alarm = hasattr(signal, "SIGALRM")   # not on Windows (unit tests run there too)
    if has_alarm:
        signal.signal(signal.SIGALRM, on_alarm)
        signal.alarm(timeout)
    started = now()
    try:
        if not STAGING.is_dir() or any(STAGING.iterdir()):
            raise collectlib.CollectError(f"{STAGING} must be an empty folder")
        summary["writable"] = writable_places()
        script = COLLECTOR / env["COLLECT_SCRIPT"]
        if not script.is_file():
            raise collectlib.CollectError(f"no script {script}")
        sys.argv = [str(script)] + json.loads(env.get("COLLECT_ARGS") or "[]")
        runpy.run_path(str(script), run_name="__main__")
        if has_alarm:
            signal.alarm(0)
        ended = now()
        rels = list_files(STAGING)
        if not rels:
            raise collectlib.CollectError("the script wrote no files")
        if SOURCE in rels:
            raise collectlib.CollectError("the script wrote SOURCE.md itself")
        data = [(r, (STAGING / r).stat().st_size, sha256_file(STAGING / r)) for r in rels]
        write_new(STAGING / SOURCE, source_md(env, started, ended, data))
        entries = [(r, (STAGING / r).stat().st_size, sha256_file(STAGING / r)) for r in list_files(STAGING)]
        text = "".join(f"{sha}  {rel}\n" for rel, _s, sha in entries)
        write_new(STAGING / MANIFEST, text)
        write_new(STAGING / MANIFEST_TSV, "path\tbytes\tsha256\n" + "".join(f"{r}\t{s}\t{h}\n" for r, s, h in entries))
        summary.update(ok=True, files=len(entries), bytes=sum(s for _, s, _ in entries),
                       manifest_sha256=hashlib.sha256(text.encode("utf-8")).hexdigest(),
                       requests=collectlib.requests, notes=collectlib.notes)
        return 0
    except BaseException as exc:  # noqa: BLE001 - every failure is reported in the summary
        summary["error"] = f"{type(exc).__name__}: {exc}"
        traceback.print_exc()
        return 1
    finally:
        summary["started"] = started
        summary["ended"] = now()
        summary["memory_peak_bytes"] = memory_peak()
        print("COLLECT_SUMMARY " + json.dumps(summary, ensure_ascii=False), flush=True)


if __name__ == "__main__":
    sys.exit(main())
