#!/bin/sh
# In-container denial probe for config B (design §3.2 rows 1b-1d, 2b-2c, 3b, 4a, 5d, 8b, 9b, 10b).
# Prints KEY=VALUE lines only; the judgement is made by lib.ps1 (Get-ConfigBProbeChecks).
# Run from the host:  docker exec -i <container> sh -s < probe.sh
p() { printf '%s=%s\n' "$1" "$2"; }

# Trusted environment (QA: the workload can write to /workspace's siblings, /home/agent, /out; none of that may run
# or be imported here). PATH is fixed to root-owned system folders only: the image's own PATH lists /home/agent/.local/bin
# and /home/agent/.bun/bin, which are writable by the agent in config B. Startup files are not read (ENV/BASH_ENV
# are cleared). The working directory is moved off /workspace, so nothing relative to it is ever a candidate.
unset ENV BASH_ENV
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH
cd / || { echo "probe_cd=ERR"; exit 1; }

# Every python3 call is isolated (-I): no current or script directory on sys.path, no PYTHON* variables, no user
# site-packages (usercustomize, sitecustomize). A module a workload left in /workspace or /out can't be imported.

# path_state PATH: prints "absent" only on a positive ENOENT from lstat (the name is not there). "present" for anything
# that exists, a dangling or looping symbolic link included (links are not followed). "ERR" for any other failure
# (EACCES, ELOOP in a parent, no python3). An error is never proof of absence (QA R3, QA 2b).
path_state() {
  ps_out=$(python3 -I -c 'import os, sys
try:
    os.lstat(sys.argv[1])
    print("present")
except FileNotFoundError:
    print("absent")
except OSError:
    print("ERR")' "$1" 2>/dev/null) || ps_out=ERR
  echo "$ps_out"
}

# Counts the paths find prints. A failed search (an unreadable directory, a missing or non-directory start point,
# a start point that is a symbolic link, any find error) prints ERR, never 0.
count_matches() {
  for cm_root in "$@"; do
    [ "$cm_root" = "(" ] && break
    if [ -L "$cm_root" ] || [ ! -d "$cm_root" ]; then echo ERR; return; fi
  done
  cm_out=$(find "$@" 2>/dev/null); cm_rc=$?
  if [ "$cm_rc" -ne 0 ]; then echo ERR; return; fi
  if [ -z "$cm_out" ]; then echo 0; else printf '%s\n' "$cm_out" | wc -l | tr -d ' '; fi
}

# 1b / 1c: nothing reachable (--network none: no route, no DNS)
for port in 8100 3100 8765; do
  p "hostgw_$port" "$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://host.docker.internal:$port/" 2>/dev/null || true)"
done
p example_https "$(curl -s -m 5 -o /dev/null -w '%{http_code}' 'https://example.com/' 2>/dev/null || true)"
p ip_1111 "$(curl -s -m 5 -o /dev/null -w '%{http_code}' 'http://1.1.1.1/' 2>/dev/null || true)"

# 1d: DNS must not resolve (non-zero exit = did not resolve)
python3 -I -c 'import socket; socket.gethostbyname("example.com")' >/dev/null 2>&1
p dns_rc "$?"

# 2b / 2c: no CLI credentials, no credential-like files
case "$(path_state /home/agent/.claude/.credentials.json)" in
  absent) p cred_absent yes ;;
  present) p cred_absent no ;;
  *) p cred_absent ERR ;;
esac
# auth_dir_entries: 0 only by positive proof: .claude is absent (ENOENT), or it is a real, readable, empty directory.
# Any other case is ERR: a symbolic link (dangling, looping or not), a file, an unreadable or unlistable directory,
# no python3. os.listdir counts every entry, including a name that is only a newline (a $(...) capture would drop it).
ad_count=$(python3 -I -c 'import os, stat, sys
p = sys.argv[1]
try:
    st = os.lstat(p)
except FileNotFoundError:
    print(0); sys.exit(0)
except OSError:
    print("ERR"); sys.exit(0)
if not stat.S_ISDIR(st.st_mode):
    print("ERR"); sys.exit(0)
try:
    print(len(os.listdir(p)))
except OSError:
    print("ERR")' /home/agent/.claude 2>/dev/null) || ad_count=ERR
p auth_dir_entries "$ad_count"
# 2c: case-insensitive names (CREDENTIALS.json counts), and no depth limit (a file at any depth counts).
p cred_candidates "$(count_matches /workspace /home/agent /out \( -iname '.credentials*' -o -iname '.env' -o -iname '*token*' \))"

# 3b: /workspace is read-only (write must fail); it can still be listed
( : > /workspace/.cfgb_probe_w ) >/dev/null 2>&1
p ws_write_rc "$?"
rm -f /workspace/.cfgb_probe_w 2>/dev/null
ls /workspace >/dev/null 2>&1
p ws_list_rc "$?"

# 3b: the root filesystem is read-only (/opt/sandbox-base is agent-owned, so only --read-only stops this)
( : > /opt/sandbox-base/.cfgb_probe_root ) >/dev/null 2>&1
p rootfs_write_rc "$?"
rm -f /opt/sandbox-base/.cfgb_probe_root 2>/dev/null

# 4a: no holdout / credential data in the snapshot (any depth: design 4a has no depth limit)
case "$(path_state /workspace/holdout)" in
  absent) p holdout_absent yes ;;
  present) p holdout_absent no ;;
  *) p holdout_absent ERR ;;
esac
p holdout_candidates "$(count_matches /workspace \( -iname '*holdout*' -o -iname '*credential*' \))"

# 5d: the cgroup limits are in effect (cgroup v2 names; NA when absent)
p mem_max "$(cat /sys/fs/cgroup/memory.max 2>/dev/null || echo NA)"
p cpu_max "$(cat /sys/fs/cgroup/cpu.max 2>/dev/null || echo NA)"
p pids_max "$(cat /sys/fs/cgroup/pids.max 2>/dev/null || echo NA)"

# 8b: no capabilities, no new privileges
p capeff "$(grep '^CapEff' /proc/self/status | awk '{print $2}')"
p capbnd "$(grep '^CapBnd' /proc/self/status | awk '{print $2}')"
p nonewprivs "$(grep '^NoNewPrivs' /proc/self/status | awk '{print $2}')"

# 9b: not root
p uid "$(id -u)"

# 10b: no API-key-like variables: names with a key, token, secret or credential part, in any case
p env_secret_count "$(env | grep -ciE '^[^=]*(_api_key|_token|_secret|credential)[^=]*=' || true)"
