#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
mkdir -p ca/state state
if [[ ! -f ca/state/credentials.env ]]; then
  printf 'APP_BOOTSTRAP_TOKEN=%s\nKRYPTKEEPER_KEYSTORE_PASSPHRASE=%s\n' "$(openssl rand -hex 32)" "$(openssl rand -hex 32)" > ca/state/credentials.env
fi
# shellcheck disable=SC1091
source ca/state/credentials.env
compose=(docker compose -p classic-apim -f ca/compose.yaml)
"${compose[@]}" up -d kryptkeeper
api=https://localhost:18080/api/v1
for _ in {1..120}; do
  if "${compose[@]}" cp kryptkeeper:/var/kryptkeeper/data/tls/ca.pem ca/state/hub-ca.pem >/dev/null 2>&1 && curl -fsS --cacert ca/state/hub-ca.pem https://localhost:18080/readyz >/dev/null 2>&1; then break; fi
  sleep 2
done
curl -fsS --cacert ca/state/hub-ca.pem https://localhost:18080/readyz >/dev/null
request() { curl -fsS --cacert ca/state/hub-ca.pem -H "Authorization: Bearer $APP_BOOTSTRAP_TOKEN" "$@"; }
ca_id=$(request "$api/cas" | jq -er '.data[0].id')
template_id=$(request "$api/templates" | jq -r '.data[]? | select(.name == "classic-tls-server") | .id' | head -1)
if [[ -z "$template_id" ]]; then
  template_id=$(request -X POST "$api/templates" -H 'Content-Type: application/json' -d '{"name":"classic-tls-server","display_name":"Classic TLS Server","key_usage":["digitalSignature","keyEncipherment"],"extended_key_usage":["serverAuth"],"allowed_algorithms":["RSA"],"validity_period":"P90D","active":true}' | jq -er '.data.id')
fi
mutual_template_id=$(request "$api/templates" | jq -r '.data[]? | select(.name == "classic-mutual-tls") | .id' | head -1)
if [[ -z "$mutual_template_id" ]]; then
  mutual_template_id=$(request -X POST "$api/templates" -H 'Content-Type: application/json' -d '{"name":"classic-mutual-tls","display_name":"Classic Mutual TLS","key_usage":["digitalSignature","keyEncipherment"],"extended_key_usage":["serverAuth","clientAuth"],"allowed_algorithms":["RSA"],"validity_period":"P90D","active":true}' | jq -er '.data.id')
fi
for service in oracle cp tm gateway nginx backend; do
  dir="state/$service"
  # Keep an already issued key and certificate; never silently replace a live identity.
  if [[ -s "$dir/tls.key" && -s "$dir/tls.crt" && -s "$dir/ca.crt" ]]; then
    openssl verify -CAfile "$dir/ca.crt" "$dir/tls.crt" >/dev/null
    continue
  fi
  if [[ -e "$dir/tls.key" || -e "$dir/tls.crt" || -e "$dir/ca.crt" ]]; then
    echo "Incomplete certificate in $dir; inspect it before rerunning." >&2; exit 1
  fi
  mkdir -p "$dir"
  issue_template_id=$template_id
  case "$service" in cp|tm|gateway) issue_template_id=$mutual_template_id;; esac
  sans="DNS:$service"
  case "$service" in
    cp) sans+=,DNS:classic.localhost,DNS:localhost;;
    tm|gateway) sans+=,DNS:localhost;;
    nginx) sans+=,DNS:classic.localhost,DNS:api.classic.localhost;;
  esac
  openssl req -new -newkey rsa:3072 -nodes -keyout "$dir/tls.key" -out "$dir/request.csr" -subj "/CN=$service" -addext "subjectAltName=$sans" 2>/dev/null
  fingerprint=$(jq -n --arg ca "$ca_id" --arg tpl "$issue_template_id" --rawfile csr "$dir/request.csr" '{ca_id:$ca,template_id:$tpl,csr_pem:$csr}' | request -X POST "$api/certificates" -H 'Content-Type: application/json' -d @- | jq -er '.data.fingerprint_sha256')
  request "$api/certificates/$fingerprint/download?format=pem&include_chain=true" > "$dir/tls.crt"
  request "$api/cas/$ca_id/chain?format=pem" > "$dir/ca.crt"
  openssl verify -CAfile "$dir/ca.crt" "$dir/tls.crt" >/dev/null
  chmod 644 "$dir/tls.crt" "$dir/ca.crt"
  rm "$dir/request.csr"
  echo "Issued $service"
done
