#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
mkdir -p state/pki
jar=state/pki/oraclepki.jar
if [[ ! -s $jar ]]; then
  curl -fsSL https://repo.maven.apache.org/maven2/com/oracle/database/security/oraclepki/23.7.0.25.01/oraclepki-23.7.0.25.01.jar -o "$jar.tmp"
  mv "$jar.tmp" "$jar"
fi
echo "4eb561c58f51874899d9d4a650ca6ecc2755da2c58509b56ffa03fa09024d2ff  $jar" | shasum -a 256 -c -
folder=/opt/oracle/oradata/tls-wallet
if docker compose exec -T oracle test -s "$folder/cwallet.sso"; then exit 0; fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/wallet"
export pw="Aa$(openssl rand -hex 14)"
openssl pkcs12 -export -in state/oracle/tls.crt -inkey state/oracle/tls.key -certfile state/oracle/ca.crt \
  -out "$tmp/server.p12" -passout env:pw -name oracle
pki=(java -cp "$jar" oracle.security.pki.textui.OraclePKITextUI wallet)
"${pki[@]}" create -wallet "$tmp/wallet" -pwd "$pw" -auto_login
"${pki[@]}" import_pkcs12 -wallet "$tmp/wallet" -pwd "$pw" -pkcs12file "$tmp/server.p12" -pkcs12pwd "$pw"
"${pki[@]}" display -wallet "$tmp/wallet" -summary | grep -q 'CN=oracle'
docker compose exec -T oracle sh -ec 'umask 077; mkdir -p "$1"; chmod 700 "$1"; cat > "$1/cwallet.tmp"; mv "$1/cwallet.tmp" "$1/cwallet.sso"' sh "$folder" < "$tmp/wallet/cwallet.sso"
