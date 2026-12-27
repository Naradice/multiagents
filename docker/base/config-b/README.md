# config B controls (isolation level 2)

Design: `研究基盤/隔離水準2 config B の設計案.md` (案). **Nothing here is wired into `run.ps1`.** The production
runner is unchanged, no job uses config B, and there is no PR or merge yet.

## Files

| file | what |
|---|---|
| `lib.ps1` | shared helpers: limits, deadline, `docker run` args for config B, host checks (1a, 2a, 3a, 3c, 5a-5c, 8a, 9a, 10a), probe checks (1b-1d, 2b, 2c, 3b, 4a, 5d, 8b, 9b, 10b), state checks (6a, 6c, 7a), process identity, the first-use gate, the 4b TODO stub |
| `watchdog.ps1` | §1: stops the container at `StartedAt + BudgetSeconds + GraceSeconds` (`docker stop -t 3`, `docker rm`); exit 124 on timeout; exit 0 only when the container is confirmed gone or exited |
| `output-watch.ps1` | §2: 2 s poll of the `/out` folder; the size is read before the container state, and once more after it is gone; stops at `-CapBytes`, writes `OUTPUT_LIMIT_EXCEEDED.txt`; exit 3 |
| `probe.sh` | §3.2 in-container denial probe, run through `docker exec -i ... sh -c 'tr -d ''\015'' | sh -s'` |
| `self-check.ps1` | §3.1–3.2: host checks from the container configuration, the probe (with its own exec check, `C`), and the 6a/6c/7a state checks; exit 0 only if every expected check is present and passes |
| `acceptance.tests.ps1` | §3.3 acceptance: 6b, 7b on real containers, self-check on real containers, mutation checks, the gate, and the QA regressions |

## Running the acceptance tests

    pwsh -NoProfile -File docker/base/config-b/acceptance.tests.ps1 [-GatePath <file>]

Needs Docker and `sandbox-base:local`. It creates only `sandbox-cfgb-test-*` containers (and one fixed-name fake
job, `sandbox-cfgb-job-qa8-*`, removed at the end). `-GatePath` is written only when 6b and 7b pass and their
mutants are caught. The gate file location is not decided.

## Controls and the test that catches their removal

- Watchdog stop (§1): case 6b; mutant `6b-control` (stop line replaced) must fail.
- Output stop (§2): case 7b; mutant `7b-control` must fail.
- Host and probe rows: each row has a negative fixture; a wrong value must fail that row.
- Gate (§3.4): refuses without a record; refuses a string `"false"`; refuses a missing script or a malformed hash;
  refuses when `watchdog.ps1`, `output-watch.ps1`, `lib.ps1` or `sandbox-lib.ps1` differs from the recorded hash.

## QA revision of 2026-12-27 (what changed)

1. The gate and the state checks hash `lib.ps1` and `sandbox-lib.ps1` as well (QA1).
2. The gate needs a real boolean `true`, a present file and a 64-hex hash (QA2).
3. 8a: `no-new-privileges` must be exactly `true`, and `CapAdd` must be empty. 8b: `CapBnd` must be 0 (QA3).
4. 7a checks the container name, as 6a does (QA4).
5. Process identity: pid is a positive integer, the process is `pwsh`, and its start time equals the start time recorded at launch (within 1 s). A reused pid fails (QA5).
6. The output watcher measures `/out` before reading the container state, and again after the container is gone (QA6).
7. 4a has no depth limit (QA7).
8. The start-up cleanup removes only `sandbox-cfgb-test-*` containers (QA8).
9. Additional: `docker inspect` failures are `error`, not `missing`, and a watcher does not end on `error`. The state write is retried on file contention. `probe.sh` 10b matches `CREDENTIAL` in any case. The self-check reports a failed `docker exec` as check `C`.
10. Decided: `--read-only` root filesystem, with tmpfs `/tmp` (256 MB) and `/home/agent` (64 MB). Reason: without it, writes outside `/out` are not bounded by the output cap. tmpfs is memory-backed and counts against the 512 MB limit. Also `--init`, as in `docker-compose.yml` (`init: true`), so `docker stop` reaches the workload and 6b stays within 5 s.

## Open (not implemented, by instruction)

- Budget source and manifest field (6c checks only that the given budget is positive and matches the watchdog record).
- Approval-record id and overage approval (the output watcher stops every run over the cap).
- Egress allowlist.
- Snapshot builder and check (4b): `Test-ConfigBSnapshot` is a TODO that throws, so the self-check always fails until it exists.
- The watchers' retry on a docker error is covered by the classifier test (E3) and by code review, not by a live docker-failure test.
- Gate file location (`-GatePath` is a parameter; no default).
- Wiring into a runner: nothing calls `Assert-ConfigBGate` or the self-check yet.
