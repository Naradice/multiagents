# config B controls (isolation level 2)

Design: `研究基盤/隔離水準2 config B の設計案.md` (案). **Nothing here is wired into `run.ps1`.** The production
runner is unchanged and no job uses config B. Operational use is described in the next section.

## Test and operational launches (T-120 items 3-5)

| | test | operational |
|---|---|---|
| switch | `-TestOnlyGate` | none |
| gate | `-GatePath <file>` | `C:\ProgramData\multiagents-config-b\gate.json`, fixed in `gate-root.ps1`; `-GatePath` is refused |
| budget | `-BudgetSource stopgap-test -BudgetSeconds <n>`, or `study-manager` with `-StudyManagerUrl` and `-BudgetLedgerDir` | `-BudgetSource study-manager -BudgetId -ExperimentId -DelegationId` only; Study Manager at `http://127.0.0.1:8100` |
| image | `-ImageId`, or `sandbox-base:local` without it | `-ImageId sha256:<64 hex>` required |
| `run.json` | `gate_provenance: test-only` | `gate_provenance: operational` |

An operational launch is refused, with nothing created, unless all of these hold:

- The gate folder and `gate.json` are owned by Administrators or SYSTEM, only those two can write them, and the folder's inheritance is cut. No other account can rename, delete or take over anything on the way, up to `C:\`, and no part of the path is a link. The launcher is not elevated.
- The gate holds the hash of every launch script (`$ConfigBGatedScripts` in `lib.ps1`), and the list is exactly that one.
- Study Manager answers `GET /api/v1/runner/run-budgets/<id>` with that id, that experiment (`node_id`), that delegation, the 10 GB output cap, and a whole number of seconds. The seconds go to the watchdog.
- No container of an earlier config B run exists on this PC, in any state, and docker could tell. This also holds for a test launch, so config B runs go one at a time. See "A container left over from an earlier run" below.
- The budget number was not used before. Study Manager does not record use, so the launcher does: one file per number in `C:\ProgramData\multiagents-config-b\budget-claims`, created just before the container. There is one folder for all Windows accounts on the PC. Any user can create an entry; only administrators can change or delete one. The launcher checks these permissions. A claim is never returned, also when the run fails. If two launches race, the second stops with `budget_not_claimed` (its run folder stays, no container is created).

### Installing the gate (a person, elevated; again after any change to a launch script)

1. As the normal user, in the checkout that will run the jobs (the hashes are of the files as checked out, line endings included):
   `pwsh -NoProfile -File docker\base\config-b\acceptance.tests.ps1 -GatePath C:\tmp\gate.json`
   and run `launch.tests.ps1` with that gate. Both must pass. Note the `gate sha256` line of the first.
2. Do not run `gate-admin.ps1` from the checkout: a normal account can change files there, and the script gets administrator
   rights. Take its expected sha256 from the approved review of the commit, and the block below from the same commit on GitHub,
   not from files on this PC. (The script's line endings are fixed, so its hash is the same everywhere.)
3. Press Win+R, type `pwsh -NoProfile`, and press Ctrl+Shift+Enter (starts it elevated, without your profile). Paste this
   with the two values filled in. It reads the script once, compares the hash, and runs exactly those bytes from memory:

<!-- bootstrap -->
       $b = [IO.File]::ReadAllBytes('<checkout>\docker\base\config-b\gate-admin.ps1')
       $h = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($b))
       if ($h -ine '<installer sha256>') { Write-Host "STOP: $h is not the expected sha256" } else { & ([scriptblock]::Create([Text.Encoding]::UTF8.GetString($b))) -StageBytes $b }
<!-- /bootstrap -->

   Before it writes anything it checks `C:\Program Files\multiagents-gate-admin`: no link on the path, no parent folder that a
   normal account could swap, and, if it exists, a real folder that only administrators can write with nothing in it but an
   equally protected `gate-admin.ps1`. Anything else is refused with nothing changed. It prints `protected copy` and the hash.
4. In the same window, run the protected copy:

       & 'C:\Program Files\multiagents-gate-admin\gate-admin.ps1' -GateFile C:\tmp\gate.json -Sha256 <gate sha256>

   It prints `gate installed` and the same gate hash. It checks everything first; anything unexpected that already exists is
   refused with nothing changed.

Before the first operational run, a person also has to see the real folder accepted (step 4) and refused after an unsafe change;
no test here runs elevated.

To undo: delete the folder, elevated. Operational launches are then refused. Keep `budget-claims` if Study Manager keeps its budgets.

### The snapshot during a run

From the copy until the check after the run, `snapshot-lock.ps1` holds every file open (reads shared only) and puts deny
entries for Everyone on the snapshot folder and the run folder. Rewriting, deleting, renaming and adding fail. The self-check
(4b) compares the content after the lock is on. `run.json` has `snapshot_files_locked`.

The deny entries are removed only when docker has confirmed that no container of the run is left. Otherwise (any outcome where
that could not be confirmed, or the launcher was stopped) they stay, still refuse all of these, and `run.json` has
`snapshot_deny_kept: true` if it could be written. After the container is really gone, remove them before deleting the run folder:

    icacls <run folder> /remove:d *S-1-1-0
    icacls <run folder>\snapshot /remove:d *S-1-1-0

Limit: the entries protect the content of the run folder, not its place. When the launcher and both watchers have all ended and a
container is still running, the run folder, or a folder above it, can be renamed and another put in its place; the container then
sees the new one. This needs no intent: an ordinary rename or a cleanup is enough. While a watcher runs, the rename fails.
Refusing it always would need deny entries on folders that other runs share.

The owner accepted this failure mode (F2) on 2026-12-29 with a condition: "if a previous config B container remains, the next
launch is refused, and results of runs without ok are not used". So:

- `launch.ps1` refuses, before it claims a budget or creates anything, while any container with the label
  `multiagents.config-b.run` exists, or if that lookup fails or does not answer. It never removes one. (Tests LO1-LO5, OP4.)
- **Use results only when `launch.ps1` exited 0 and `run.json` says `outcome: ok`.** Anything else, a missing `run.json` or
  one without an outcome included, is not a result. The launcher reports this; whoever reads the results has to apply it.

The check is made once, at the start. Two launches started at the same moment can both pass it; start them one after another.

### A container left over from an earlier run

A person does this; no script does. First make sure that no launch is still working: a healthy run also refuses the next one.

1. List them: `docker ps -a --no-trunc --filter label=multiagents.config-b.run --format "{{.ID}} {{.Names}} {{.Status}} {{.Labels}}"`
2. Find the run folder whose `run.json` has the same `run_label`. `container_id` may be empty there if the run broke off early.
   If no `run.json` matches, ask who started it before touching it.
3. Do not use that run's `/out`, whatever it holds. Copy `run.json` and the logs if the cause is to be looked into.
4. Stop and remove that one container by its ID: `docker stop <id>`, then `docker rm <id>`. If docker does not answer, restart
   Docker Desktop first (this stops every container on the PC) and list again.
5. Repeat step 1. It must print nothing.
6. Remove the deny entries (the two `icacls` commands above) and then, if wanted, the run folder.
7. Launch again with a new run folder and a new budget number: a number that was claimed is not returned.

### What this does not protect against

A program running as the same Windows account can edit the launcher, remove the deny entries, or use Docker directly. These controls stop mistakes and mix-ups, not that. (Accepted by the owner, 2026-12-28.)

## Files

| file | what |
|---|---|
| `lib.ps1` | shared helpers: limits, deadline, `docker run` args for config B, host checks (1a, 2a, 3a, 3c, 5a-5c, 8a, 9a, 10a), probe checks (1b-1d, 2b, 2c, 3b, 4a, 5d, 8b, 9b, 10b), state checks (6a, 6c, 7a), process identity, the first-use gate |
| `snapshot.ps1` | §3.2 4b: derives the approved list from the approved commit's git tree (allowed folder only, raw-byte sha256 via `git cat-file`), reads the snapshot folder, and fails closed on any extra, missing or changed file or folder, any reparse point, any non-regular tree entry (symlink, submodule), or an excluded name (`holdout`, `credential`). Writes nothing |
| `snapshot-check.ps1` | the separate, read-only checker process for 4b (exit 0 = PASS, 1 = FAIL). `self-check.ps1` runs it as a child process |
| `snapshot-copy.ps1` | the builder step for 4b: validates the approved tree, writes the raw blob bytes of the allowed folder into a NEW snapshot folder, runs the full check, and removes the folder if anything fails. Refuses an existing folder |
| `launch.ps1` | the config B launcher (the only entry point; `run.ps1` is unchanged). Order: refuse (no folder created) unless the gate is open (and, without `-TestOnlyGate`, in the approved folder), no container of an earlier run exists, the budget is readable and unused, the inputs are valid, and the gate path has no reparse point in its chain and is not inside the run folder → create the run folder exclusively → snapshot copy → snapshot lock → budget claim → held container, created with a per-run label that is written to `run.json` first; every later call uses the container ID, accepted only if its label and name match → watchdog (deadline from the container's own start time, design §1.2; waits for its first state) → output watcher (waits) → self-check (any failure: the workload does not run) → workload in its own process, stdout and stderr redirected into `/out/workload.log` (never into the host or `run.json`); both watchers must stay alive while it runs (a death stops the container), and the launcher has its own deadline (the watchdog's plus 60 s) for a watcher that is alive but stuck → teardown by ID with bounded retries, confirmed by a state query showing missing → snapshot re-check after the run → `run.json`. Success needs: teardown confirmed, both watchers exited with code 0 in status `exited`, snapshot unchanged, workload exit 0. |
| `gate-root.ps1` | the approved gate folder and the check of its place, owner and permissions. Read only |
| `gate-admin.ps1` | for a person, elevated: creates the gate folder and installs a gate record |
| `budget.ps1` | reads one run budget from Study Manager (GET only) and claims its number |
| `snapshot-lock.ps1` | locks the snapshot for the length of a run |
| `operational.tests.ps1`, `fake-sm.ps1` | tests of the four files above and of `launch.ps1`'s refusals, no Docker; the fake Study Manager they use |
| `process.ps1` | launcher helpers: Windows argument quoting for `Start-Process`, and child processes and docker calls with a time limit (a timeout is unknown, never "stopped"). Hashed by the gate; the watchers do not use it |
| `workload-exec.ps1` | runs the workload's `docker exec` in its own process, so the launcher can bound and kill it |
| `image/`, `build-image.ps1` | the config B image for MDE's verification code: `python:3.13-slim-trixie` pinned by digest, MDE's four packages installed with `--require-hashes` into the system site-packages, `curl` for the probe, user `agent`, no coding-agent CLI. `build-image.ps1` prints the image ID; `launch.ps1 -ImageId <id>` runs it. An operational launch requires it. In a test without it the image is `sandbox-base:local`. `run.json` records `image_ref`; with `-ImageId` also `image_id` and `python_version` (asked inside the container before the workload), and a run without them does not start the workload. Without `-ImageId` both are `null` and no extra docker call is made |
| `mde-acceptance.ps1`, `mde-acceptance.py` | MDE's acceptance on one image ID (below) |
| `launch.tests.ps1` | the launcher tests (Docker needed), one check per hole and review item. Fault injection uses a `docker` shim on PATH for the launcher only, changing one thing and only for the workload's own exec: `rm-fail` (teardown), `run-fail` (partial create), `exec-tamper`, `exec-unlock-add` (host-side snapshot changes), `exec-readonly` (run record cannot be written), `hang-*` (docker calls that never answer), `old-*` (the check for containers of earlier runs). The shim also hides other groups' containers from that check, so groups can run together; `launch.ps1` has no switch for it. Skipped checks are counted separately from passed ones. `-Group` runs one independent part; groups can run at the same time. Also: a watcher killed during the workload, a foreign container with the same name, a junction gate path, a junction snapshot path |
| `snapshot.tests.ps1` | 4b tests, no Docker: accepts the exact snapshot, rejects each kind of bad snapshot and bad approved tree, checks the checker's exit codes and that it writes nothing |
| `watchdog.ps1` | §1: stops the container at `StartedAt + BudgetSeconds + GraceSeconds` (`docker stop -t 3`, `docker rm`); keeps stopping until the container is confirmed missing (a failed stop or rm is retried, status `stop_unconfirmed`); exit 124 only when confirmed gone; exit 0 when the container exited on its own. A failed state write after the start is logged and does not end the watch; the first state write must succeed before the watch starts |
| `output-watch.ps1` | §2: 2 s poll of the `/out` folder; the size is read before the container state, and once more after it is gone; over `-CapBytes` it stops the container and retries until it is confirmed missing; then writes `OUTPUT_LIMIT_EXCEEDED.txt` and exits 3 |
| `probe.sh` | §3.2 in-container denial probe, run through `docker exec -i ... /bin/sh -c 'script=$(/bin/cat \| /bin/tr -d "\015"); exec /bin/sh -c "$script" </dev/null'`; fixed PATH of root-owned folders only, cwd `/`, every `python3` call `-I`. A search or listing that fails prints `ERR`, never `0` (rows 2b, 2c, 4a then fail) |
| `self-check.ps1` | §3.1–3.2: host checks from the container configuration, the probe (with its own exec check, `C`), and the 6a/6c/7a state checks; exit 0 only if every expected check is present and passes |
| `acceptance.tests.ps1` | §3.3 acceptance: 6b, 7b on real containers, self-check on real containers, mutation checks, the gate, and the QA regressions |

## Running the acceptance tests

    pwsh -NoProfile -File docker/base/config-b/acceptance.tests.ps1 [-GatePath <file>]

Needs Docker and `sandbox-base:local`. It creates only `sandbox-cfgb-test-*` containers (and one fixed-name fake
job, `sandbox-cfgb-job-qa8-*`, removed at the end). `-GatePath` is written only when 6b and 7b pass and their
mutants are caught.

## MDE image: platform and acceptance

Platform required by MDE: **Linux x86_64, glibc 2.28 or later, CPython 3.13** (MathematicalDiscoveryEngine
`isolation/README.md`). The pinned base is Debian trixie on amd64 (glibc 2.41). The acceptance script checks all three
inside the run.

    $id = pwsh -NoProfile -File docker/base/config-b/build-image.ps1
    pwsh -NoProfile -File docker/base/config-b/mde-acceptance.ps1 -ImageId $id -GatePath <gate.json> `
      -MdeRepo <MDE checkout> -ReferencePython <python with sympy 1.14.0> -WorkDir <new folder>

It takes only the reviewed MDE commit and script hashes pinned in `mde-acceptance.ps1`, and refuses anything else before
running any of it. It runs MDE's two allowlisted scripts through `launch.ps1`, so under the config B limits, then compares
their full output with the same calls made by the reference Python outside the container (these reviewed scripts only:
this is not a way to run generated code on the host). `mde-acceptance.tests.ps1 -MdeRepo <checkout> -WorkDir <new folder>`
tests the refusals (no Docker). Its runs go through `launch.ps1` without a shim, so do not run it beside other config B runs or
the launch tests. `mde-acceptance.py` is only the caller: it stands in for `study_runtime` and
holds the typed inputs. No other code is run.

## Controls and the test that catches their removal

- Watchdog stop (§1): case 6b; mutant `6b-control` (stop line replaced) must fail.
- Output stop (§2): case 7b; mutant `7b-control` must fail.
- Stop and rm failures (QA R1): `R1-real` (watchdog) and `R1-output-real` run the real control under a docker shim that fails stop/rm for a while. The watch must keep going, and end only once the container is confirmed missing.
- State write errors (QA R2): `R2-real` and `R2-deadline` make the state path unwritable after the start. The watch must still stop the container and exit 124.
- Search failures (QA R3): `R3-real` makes folders unreadable inside a real container. Rows 2b and 2c must fail, not pass on a count of 0.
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

## Second QA revision (2026-12-27, required items 1–3 and suggestions)

1. Output marker (R1a/R1b/R1c): `output-watch.ps1` saves the state before it writes the marker, so a failed marker write
   never leaves the state unwritten. `Write-ConfigBMarker` never throws. If anything (a read-only file, a directory, or a
   symlink) sits at `OUTPUT_LIMIT_EXCEEDED.txt`, it is renamed aside to `OUTPUT_LIMIT_EXCEEDED.txt.blocked-<8 hex>` and the
   marker is created with `CreateNew`. Links are never followed, so the victim file is untouched. Over-cap always exits 3.
2. Host checks (R2-real, 3d, 8a): `ReadonlyRootfs` must be `true`. `Tmpfs` must have exactly `/tmp` (`size=256m`) and
   `/home/agent` (`size=64m`), each with `rw`. `Privileged` must not be set (8a). Negative fixtures cover each of these.
3. Atomic state (R3, R3b): `Write-ConfigBState` writes `<path>.tmp`, then `File.Move(tmp, path, overwrite)` with retry.
   `Read-ConfigBState` waits while the target is absent but `.tmp` exists, so it does not return `$null` during replacement.
4. Suggestions: 6a/7a require `^[0-9a-f]{64}$` hashes; a non-integer `grace_sec`, `budget_sec` or `cap_bytes` fails the
   check without throwing (S2). 10b anchors the name with `^[^=]*`, so a benign value that mentions a token word passes (S3).
5. Note: the real-container runs (R1, R2-real, E5, E7, S3, self-check) need a local Docker. Gate record: `-GatePath`.

## Third QA revision (2026-12-27, head 78d443c)

1. 3d tmpfs (required 1): each mount's options are split on `,` and checked against an allowlist (`Test-ConfigBTmpfsOption`).
   Allowed: `rw` (required), one `size=` equal to the expected value (`256m` for `/tmp`, `64m` for `/home/agent`),
   optional `mode=1777`, and optional `nosuid`/`nodev`/`noexec`. A repeated key, an empty token, or any other option
   (`nr_blocks`, `nr_inodes`, `exec`, `suid`, `dev`, `ro`, ...) fails. Tests T1 (unit), T2-real (`size=256m,size=2g` in a real container).
2. Missing fields (required 2): `Tmpfs`, `Privileged`, `ReadonlyRootfs`, `CapAdd`, `CapDrop` and `SecurityOpt` are read with `Get-Prop`.
   A container without `--tmpfs` gives a FAIL row for 3d and no exception (T3-real). `Privileged` fails closed unless it is a real `false`.
3. Relative paths (required 3): state, gate and marker paths resolve from PowerShell's location (`Get-ConfigBFullPath`),
   not .NET's process directory. Test T4 runs with the two locations different.
4. Low items: `ReadonlyRootfs` must be a real boolean `true` (a string `"true"` fails); 8a's evidence names `Privileged`;
   6a/7a compare hashes with `-ceq` (an upper-case hash fails) (T5).

## Fourth QA round (head 5e8fdcf) and the sweep

1. Paths (required 1): `Get-ConfigBFullPath` uses `IsPathFullyQualified`. Drive-relative `C:name` resolves from drive C's
   PowerShell location, root-relative `\name` from the current drive's root, and an empty path is refused. `Write-ConfigBState`
   refuses a directory before writing anything. `Assert-ConfigBGate` makes every path absolute once. Tests T6, T7, T8.
2. Case (required 2): container-side names are compared exactly. `Get-Prop` reads exact names only (`-ceq`), `Destination`,
   `NetworkMode`, `User` use `-ceq`, tmpfs names and `CapDrop` use `-ccontains`, `SecurityOpt` uses `-cmatch`. Probe values use `-ceq`
   and probe keys are ordinal. Tests T11, T12-real. Two comparisons stay case-insensitive on purpose: host paths (Windows) and the
   `*_auth` volume name and the 10a secret names (any case is refused).
3. Anchors (required 3): every regex uses `\z` (not `$`), and probe digit checks accept ASCII digits only (`[0-9]{1,9}`). Test T10.
4. Low: 6a's evidence uses `-ceq` for `lib_ok`. Missing fields are read with `Get-Prop` in the host checks.
5. Sweep (same three classes, plus fail-open): `RW` must be a real boolean (a missing RW was passing 3a); 2a and 10a fail when
   `Mounts` or `Env` is absent; `uid` and exit codes compare as integers (`00` is root); probe 2c uses `-iname` and no depth limit;
   watchers normalize their paths and compare state strings with `-ceq`; the self-check compares ids with `-cnotcontains`.
6. Test change: the replacement in R3 runs as a thread job, not a new pwsh process (the new process could start after the reader's 2.5 s wait).

## Fifth QA round (container logs)

1. Decision: `--log-driver none` (the run arguments in `New-ConfigBRunArgs`). Reason: Docker's default `json-file` log has no
   size limit and lives on the host disk outside `/out`, so stdout, stderr and writes to `/proc/1/fd/1` were unbounded and
   unwatched. Measured on the daemon: with `none`, 30 MB to stdout and 30 MB through `/proc/1/fd/1` complete in about 4 s,
   the container keeps running and no log file is created. A size-capped `json-file` was rejected: it still writes to the
   host, just bounded.
2. The run's own output must go under `/out` (counted by the cap). The workload redirects it there, as `run.ps1` does; a
   workload whose output goes only to the container log will lose it. The runner must follow this.
3. Host check `3e`: `HostConfig.LogConfig.Type` must be exactly `none`. Anything else, a missing field included, fails
   (including a size-limited json-file). `self-check.ps1` expects `3e`.
4. Tests: `L0` (the run arguments set `--log-driver none`), unit mutants for `3e` (json-file, size-limited json-file,
   `NONE`, missing), and `L1-real` (30 MB to stdout and to `/proc/1/fd/1` in a real container: `docker logs` returns under 1 MB, and the
   host check passes).

## Open (not implemented, by instruction)

- Image: the gate does not record an image ID, so 6b/7b are proven on `sandbox-base:local` only, whichever image a run uses. The launcher does not check that `-ImageId` is an approved image (that belongs to the runner or the approval record). A rebuild gives a new ID; apt packages in `image/Dockerfile` are not pinned.
- 6c checks only that the budget is positive and matches the watchdog record; where it comes from is checked by `launch.ps1`.
- The launcher does not check that the delegation is still in force; the runner's gate does that just before.
- Approval-record id and overage approval (the output watcher stops every run over the cap).
- Egress allowlist.
- Snapshot builder (not written; the check does not need it). The check (4b) is implemented, but the self-check fails 4b unless the approved commit, repo and folder are passed in. Fetching them from the approval record is part of the wiring (design §6.3, open). Symlink-in-snapshot rejection is tested only via a junction here (this host cannot create file symlinks without admin rights).
- The watchers' retry on a docker error is covered by the classifier test (E3) and by code review, not by a live docker-failure test.
- Wiring into a runner: `launch.ps1` calls the gate and the self-check. The production `run.ps1` is still not wired.
- Docker calls of the launcher are bounded: 30 s each, `docker run` 120 s, one teardown 120 s in total (each call gets only what is left), and the snapshot and self-check steps 1800 s each. The launcher's own deadline also limits the watcher start and the self-check, and is checked before the workload starts and when it ends (`launcher_deadline`). If the daemon does not answer, the outcome is `teardown_unconfirmed` and the container may still be running: find it with `container_id` or `run_label` in `run.json`. The launcher does not try to recover the daemon.
- The watchers' own docker calls (`lib.ps1`, hashed by the gate) are not bounded. A watcher stuck in one cannot act; the launcher's own deadline covers that while the launcher runs.
- Deadline start: the watchdog's deadline counts from the container's own start time (`docker inspect` StartedAt, passed as `-StartedAt`), which is the design §1.2 origin. An earlier version counted from the watchdog's start, which is later and therefore looser; that is removed.
