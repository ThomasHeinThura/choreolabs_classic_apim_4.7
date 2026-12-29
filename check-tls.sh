#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
ssl=${OPENSSL:-openssl}
if [[ -z ${OPENSSL:-} && -x /opt/homebrew/opt/openssl@3.5/bin/openssl ]]; then
  ssl=/opt/homebrew/opt/openssl@3.5/bin/openssl
fi
for name in classic.localhost api.classic.localhost; do
  probe() {
    "$ssl" s_client -connect 127.0.0.1:9444 -servername "$name" -verify_hostname "$name" \
      -verify_return_error -CAfile state/nginx/ca.crt -brief "$@" </dev/null 2>&1
  }
  result=$(probe -tls1_3 -groups X25519MLKEM768) || { echo "$result"; exit 1; }
  grep -q TLSv1.3 <<<"$result"
  grep -q X25519MLKEM768 <<<"$result"
  if probe -tls1_3 -groups X25519 >/dev/null || probe -tls1_2 >/dev/null; then
    echo "Unexpected downgrade on $name" >&2; exit 1
  fi
  echo "$name verified TLS 1.3 X25519MLKEM768, rejected X25519 alone and TLS 1.2"
done
# Stop at the TLS handshake. No database credentials are needed for the protocol checks.
docker compose exec -T cp-events cat /tls/ca.crt | docker compose exec -T cp sh -ec '
  ca=$(mktemp)
  trap "rm -f $ca" EXIT
  cat > "$ca"
  probe() {
    openssl s_client -connect oracle:2484 -servername oracle -verify_hostname oracle -verify_return_error -CAfile "$ca" -brief "$1" </dev/null 2>&1
  }
  verified=$(probe -tls1_3)
  echo "$verified" | grep -q "Verification: OK"
  if probe -tls1_2 >/dev/null; then exit 1; fi
  echo "Oracle TCPS verified TLS 1.3 and rejected TLS 1.2"
'
