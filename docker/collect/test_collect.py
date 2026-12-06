"""Offline checks for the collection container's entrypoint and collectlib (no network, no Docker).
    python -I docker/collect/test_collect.py
Run by tests/docker-collect.test.ts when python is installed."""
from __future__ import annotations

import hashlib
import importlib
import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stdout, redirect_stderr
from pathlib import Path

HERE = Path(__file__).resolve().parent


def load(staging: Path, collector: Path, **env):
    os.environ.update({"COLLECT_STAGING": str(staging), "COLLECT_COLLECTOR_DIR": str(collector),
                       "COLLECT_ALLOWED_PREFIXES": "https://example.org/a/ https://example.org/b/",
                       "COLLECT_MAX_BYTES": "1000", "COLLECT_DATASET": "tiny", "COLLECT_VERSION": "v1",
                       "COLLECT_SOURCE": "src1", "COLLECT_ARGS": json.dumps(["--x", "1 2"]), **env})
    sys.path.insert(0, str(HERE))
    import collectlib
    import entrypoint
    importlib.reload(collectlib)
    importlib.reload(entrypoint)
    return collectlib, entrypoint


class CollectTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.staging, self.collector = root / "staging", root / "collector"
        self.staging.mkdir()
        self.collector.mkdir()

    def tearDown(self):
        self.tmp.cleanup()

    def run_main(self, script_text: str, **env):
        (self.collector / "c.py").write_text(script_text, encoding="utf-8")
        lib, ep = load(self.staging, self.collector, COLLECT_SCRIPT="c.py", **env)
        out = io.StringIO()
        with redirect_stdout(out), redirect_stderr(io.StringIO()):
            code = ep.main()
        line = [l for l in out.getvalue().splitlines() if l.startswith("COLLECT_SUMMARY ")][-1]
        return code, json.loads(line[16:])

    def test_urls_outside_the_policy_are_refused(self):
        lib, _ = load(self.staging, self.collector)
        lib._check_url("https://example.org/a/file.csv")
        for bad in ("https://example.org/c/x", "http://example.org/a/x", "https://example.org.evil/a/x"):
            with self.assertRaises(lib.CollectError):
                lib._check_url(bad)

    def test_output_names(self):
        lib, _ = load(self.staging, self.collector)
        self.assertEqual(lib.output("sub/a.csv"), self.staging / "sub" / "a.csv")
        for bad in ("A.csv", "../x", "/abs", "source.md", "manifest.sha256", "a b"):
            with self.assertRaises(lib.CollectError, msg=bad):
                lib.output(bad)

    def test_a_run_writes_source_and_a_manifest_in_preserve_form(self):
        code, summary = self.run_main(
            "import sys, collectlib\n"
            "collectlib.output('b.csv').write_bytes(b'x,y\\n1,2\\n')\n"
            "collectlib.output('a/c.txt').write_bytes(b'c')\n"
            "collectlib.note('args', sys.argv[1:])\n")
        self.assertEqual(code, 0, summary)
        names = sorted(p.relative_to(self.staging).as_posix() for p in self.staging.rglob("*") if p.is_file())
        self.assertEqual(names, ["MANIFEST.sha256", "MANIFEST.tsv", "SOURCE.md", "a/c.txt", "b.csv"])
        text = (self.staging / "MANIFEST.sha256").read_text(encoding="utf-8")
        rels = [l.split("  ", 1)[1] for l in text.splitlines()]
        self.assertEqual(rels, ["a/c.txt", "b.csv", "SOURCE.md"])   # preserve.py's order on Windows
        for line in text.splitlines():
            sha, rel = line.split("  ", 1)
            self.assertEqual(sha, hashlib.sha256((self.staging / rel).read_bytes()).hexdigest())
        self.assertEqual(summary["manifest_sha256"], hashlib.sha256(text.encode()).hexdigest())
        source = (self.staging / "SOURCE.md").read_text(encoding="utf-8")
        self.assertIn("`src1`", source)
        self.assertIn("args: ['--x', '1 2']", source)
        self.assertIn("| b.csv | 8 |", source)
        self.assertIn("memory_peak_bytes", summary)

    def test_failures_stop_and_leave_staging(self):
        code, summary = self.run_main("import collectlib\ncollectlib.output('a.csv').write_text('1')\nraise SystemExit(3)\n")
        self.assertEqual(code, 1)
        self.assertIn("SystemExit", summary["error"])
        self.assertTrue((self.staging / "a.csv").exists())
        self.assertFalse((self.staging / "MANIFEST.sha256").exists())

    def test_nothing_written_and_non_empty_staging_stop(self):
        code, summary = self.run_main("pass\n")
        self.assertEqual(code, 1)
        self.assertIn("no files", summary["error"])
        code, summary = self.run_main("pass\n")   # staging is not empty now? it is: nothing was written
        (self.staging / "old.csv").write_text("x")
        code, summary = self.run_main("pass\n")
        self.assertEqual(code, 1)
        self.assertIn("must be an empty folder", summary["error"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
