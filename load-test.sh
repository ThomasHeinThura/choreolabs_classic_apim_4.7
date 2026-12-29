#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
umask 077
go build -o state/bench load-test.go
docker compose ps -q > state/ids
[[ $(wc -l < state/ids) -eq 10 ]] || { echo 'Expected ten running services'; exit 1; }
docker inspect $(cat state/ids) | python3 -c '
import json,sys
containers=json.load(sys.stdin)
assert all(c["State"]["Running"] and not c["State"]["OOMKilled"] for c in containers)
# Docker Compose rounds some decimal quotas to float32.
assert round(sum(c["HostConfig"]["NanoCpus"] for c in containers)/1e9,6)==6
assert sum(c["HostConfig"]["Memory"] for c in containers)==6144*1024**2
print("Verified 6 CPUs and 6 GiB")'
oom_counts() {
  for service in nginx gateway-events gateway tm cp oracle; do
    docker compose exec -T "$service" cat /sys/fs/cgroup/memory.events | awk -v s="$service" '$1=="oom_kill"{print s, $2}'
  done
}
oom_counts > state/before.oom
docker stats --format '{{.Name}} {{.CPUPerc}} {{.MemUsage}}' $(cat state/ids) > state/stats.txt &
monitor=$!
trap 'kill "$monitor" 2>/dev/null || true' EXIT
result=0
state/bench "${1:-1000}" "${2:-60}" | tee state/result.txt || result=$?
kill "$monitor" 2>/dev/null || true
wait "$monitor" || true
trap - EXIT
oom_counts > state/after.oom
diff -u state/before.oom state/after.oom || { echo 'OOM kill during benchmark'; exit 1; }
docker inspect $(cat state/ids) | python3 -c '
import json,sys
assert all(c["State"]["Running"] and not c["State"]["OOMKilled"] and not c["RestartCount"] for c in json.load(sys.stdin)), "Container failed or restarted"'
if (( ${2:-60} >= 10 )); then python3 stats.py; fi
exit "$result"
