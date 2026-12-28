"""Calls MDE's two allowlisted scripts (beside this file) with fixed typed inputs and writes what they return.

Used by mde-acceptance.ps1, both inside config B and by the reference Python outside it:
    python3 mde-acceptance.py --out <folder>
The scripts import study_runtime.context from the Job Runner; a minimal stand-in replaces it.
The inputs are the calculations of MDE's isolation/README.md table and integration tests.
"""
import importlib.util
import json
import math
import platform
import sys
import types
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.dont_write_bytecode = True

saved = {}
context = types.SimpleNamespace(save_json=lambda name, data: saved.__setitem__(name, data), should_stop=lambda: False)
sys.modules["study_runtime"] = types.SimpleNamespace(context=context)


def load(name):
    spec = importlib.util.spec_from_file_location(name, HERE / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def identity(term, closed_form, **more):
    return {"type": "sum_identity", "term": term, "closed_form": closed_form, "domain": "positive_integers", **more}


def prime(coefficients, **more):
    return {"type": "polynomial_always_prime", "coefficients": coefficients, "domain": "nonnegative_integers", **more}


# k^10 - (k-1)^10, highest degree first: its sum is n^10.
TENTH = [-((-1) ** i) * math.comb(10, i) for i in range(1, 11)]
CASES = {
    "odd_sum_1000": identity([2, -1], [1, 0, 0]),
    "odd_sum_100000": identity([2, -1], [1, 0, 0], check_limit=100000),
    "tenth_degree_sum_100000": identity(TENTH, [1] + [0] * 10, check_limit=100000),
    "euler_prime_refuted_at_40": prime([1, 1, 41], search_limit=1000),
    "prime_100001_tests": prime([2], search_limit=100000),
}

scripts = {name: load(name) for name in ("sum_identity", "polynomial_always_prime")}
results = {}
for case, claim in CASES.items():
    saved.clear()
    returned = scripts[claim["type"]].run_experiment({**claim, "seed": 42})
    assert saved["mde_output"] == returned["output"], case
    results[case] = returned

environment = None
if "--environment" in sys.argv:  # inside the container: MDE's criterion 1 (the reference Python needs only sympy)
    import mpmath, numpy, scipy, scipy.linalg, sympy
    environment = {
        "system": platform.system(), "machine": platform.machine(), "libc": list(platform.libc_ver()),
        "python": platform.python_version(),
        "packages": {m.__name__: m.__version__ for m in (mpmath, numpy, scipy, sympy)},
    }

out = Path(sys.argv[sys.argv.index("--out") + 1])
(out / "results.json").write_text(json.dumps(results, indent=1, sort_keys=True), encoding="utf-8", newline="\n")
if environment:
    (out / "environment.json").write_text(json.dumps(environment, sort_keys=True), encoding="utf-8", newline="\n")
