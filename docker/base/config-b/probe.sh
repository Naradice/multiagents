#!/bin/sh
# In-container denial probe for config B (design §3.2 rows 1b-1d, 2b-2c, 3b, 4a, 5d, 8b, 9b, 10b).
# Prints KEY=VALUE lines only; the judgement is made by lib.ps1 (Get-ConfigBProbeChecks).
# Run from the host:  docker exec -i <container> sh -s < probe.sh
p() { printf '%s=%s\n' "$1" "$2"; }

# Counts the paths find prints. A failed search (an unreadable directory, a missing start point, any find error)
# prints ERR, never 0: a path that could not be searched is not evidence that nothing is there (QA R3).
count_matches() {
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
python3 -c 'import socket; socket.gethostbyname("example.com")' >/dev/null 2>&1
p dns_rc "$?"

# 2b / 2c: no CLI credentials, no credential-like files
if [ -e /home/agent/.claude/.credentials.json ]; then p cred_absent no; else p cred_absent yes; fi
# A missing .claude folder has no entries; one that exists but cannot be listed is ERR, not 0.
if [ -e /home/agent/.claude ]; then
  ad_out=$(ls -A /home/agent/.claude 2>/dev/null); ad_rc=$?
  if [ "$ad_rc" -ne 0 ]; then p auth_dir_entries ERR
  elif [ -z "$ad_out" ]; then p auth_dir_entries 0
  else p auth_dir_entries "$(printf '%s\n' "$ad_out" | wc -l | tr -d ' ')"; fi
else
  p auth_dir_entries 0
fi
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
if [ -e /workspace/holdout ]; then p holdout_absent no; else p holdout_absent yes; fi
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
