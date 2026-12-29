#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
umask 077
mkdir -p state
if [[ ! -e .env ]]; then
  if [[ -e state/config || -n $(docker volume ls -q --filter label=com.docker.compose.project=classic-apim) ]]; then
    echo "Restore .env with the existing data before continuing." >&2
    exit 1
  fi
  for name in ORACLE_PASSWORD AM_PASSWORD SHARED_PASSWORD APIM_ADMIN_PASSWORD STORE_PASSWORD; do
    echo "$name=Aa$(openssl rand -hex 12)"
  done > .env
  echo "APIM_ENCRYPTION_KEY=$(openssl rand -hex 32)" >> .env
fi
bash ca/setup.sh
bash oracle/setup.sh
bash configure.sh
docker compose up -d cp cp-events backend
docker compose up -d --no-deps nginx
for i in {1..120}; do
  if python3 -c 'import seed; seed.request("/api/am/devportal/v3/settings")' 2>/dev/null; then
    docker compose up -d tm tm-events gateway gateway-events
    for attempt in {1..90}; do
      if docker compose exec -T gateway-events curl -sS --max-time 3 --cacert /tls/ca.crt https://gateway:8243/ -o /dev/null 2>/dev/null &&
         docker compose exec -T tm-events curl -sS --max-time 3 --cacert /tls/ca.crt https://tm:9443/ -o /dev/null 2>/dev/null; then
        bash test.sh
        exit 0
      fi
      sleep 2
    done
    echo 'Gateway or Traffic Manager did not become ready' >&2
    exit 1
  fi
  sleep 3
done
echo 'Control plane did not become ready. Check docker compose logs cp.' >&2
exit 1
