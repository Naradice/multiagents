# config B controls (isolation level 2) — implementation of the parts that do not depend on open decisions

Design: `研究基盤/隔離水準2 config B の設計案.md` (案). **Nothing here is wired into `run.ps1`.** The production
runner is unchanged, no job uses config B, and there is no PR or merge yet.

## Files

| file | what |
|---|---|
| `lib.ps1` | shared helpers: limits, deadline, `docker run` args for config B, host checks (1a, 2a, 3a, 3c, 5a-5c, 8a, 9a, 10a), probe checks (1b-1d, 2b, 2c, 3b, 4a, 5d, 8b, 9b, 10b), state checks (6a, 6c, 7a), the first-use gate, the 4b TODO stub |
| `watchdog.ps1` | §1: stops the container at `StartedAt + BudgetSeconds + GraceSeconds` (`docker stop -t 3`, `docker rm`); exit 124 on timeout |
| `output-watch.ps1` | §2: 2 s poll of the `/out` folder; stops at `-CapBytes`, writes `OUTPUT_LIMIT_EXCEEDED.txt`; exit 3 |
| `probe.sh` | §3.2 in-container denial probe (run through `docker exec -i ... sh -s`) |
| `self-check.ps1` | §3.1–3.2: host checks via `docker inspect`, the probe, and the 6a/6c/7a state checks; exit 0 only if every check passes |
| `acceptance.tests.ps1` | §3.3: 6b, 7b on real containers; the self-check on a real container; mutation checks; gate tests |

## Running the acceptance tests

    pwsh -NoProfile -File docker/base/config-b/acceptance.tests.ps1 [-GatePath <file>]

Needs Docker and `sandbox-base:local`. It creates only `sandbox-cfgb-test-*` containers. `-GatePath` is written only
when 6b and 7b pass and their mutants are caught. The gate file location is not decided.

## Controls and the test that catches their removal

- Watchdog stop (§1): case 6b; mutant `6b-control` (stop line replaced) must fail.
- Output stop (§2): case 7b; mutant `7b-control` must fail.
- Host and probe rows: each row has a negative fixture; a wrong value must fail that row.
- Gate (§3.4): refuses without a record; refuses when a hash differs from the current script.

## Open (not implemented, by instruction)

- Budget source and manifest field (6c checks only that the given budget is positive and matches the watchdog record).
- Approval-record id and overage approval (the output watcher stops every run over the cap).
- Egress allowlist.
- Snapshot builder and check (4b): `Test-ConfigBSnapshot` is a TODO that throws; the self-check therefore always fails until it exists.
- Probe and watcher PIDs are checked for liveness only (PID reuse is not excluded).
- Gate file location (`-GatePath` is a parameter; no default).
- Wiring into a runner: nothing calls `Assert-ConfigBGate` or the self-check yet.
