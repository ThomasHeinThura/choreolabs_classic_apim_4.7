#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
umask 077
set -a
source .env
set +a
for node in cp tm gateway; do
  tls=state/$node
  repo=state/config/$node/repository
  sec=$repo/resources/security
  mkdir -p "$repo/conf" "$sec"
  openssl pkcs12 -export -in "$tls/tls.crt" -inkey "$tls/tls.key" -name node -certfile "$tls/ca.crt" -out "$tls/node.p12" -passout env:STORE_PASSWORD
  keytool -importkeystore -noprompt -srckeystore "$tls/node.p12" -srcstoretype PKCS12 -srcstorepass:env STORE_PASSWORD -destkeystore "$sec/node.jks" -deststoretype JKS -deststorepass:env STORE_PASSWORD
  if [[ ! -f $sec/signing.jks ]]; then
    keytool -genkeypair -alias node -keyalg RSA -keysize 3072 -validity 365 -dname "CN=$node-signing" -keystore "$sec/signing.jks" -storetype JKS -storepass:env STORE_PASSWORD -keypass:env STORE_PASSWORD
  fi
  keytool -exportcert -rfc -alias node -keystore "$sec/signing.jks" -storepass:env STORE_PASSWORD > "$tls/signing.crt"
  tmp=$(mktemp -d)
  for alias in root cp tm gateway; do
    cert=state/$alias/tls.crt
    if [[ $alias == root ]]; then cert=$tls/ca.crt; fi
    keytool -importcert -noprompt -alias "$alias" -file "$cert" -keystore "$tmp/lab.jks" -storetype JKS -storepass:env STORE_PASSWORD
  done
  keytool -importcert -noprompt -alias gateway_certificate_alias -file state/cp/signing.crt -keystore "$tmp/lab.jks" -storetype JKS -storepass:env STORE_PASSWORD
  mv "$tmp/lab.jks" "$sec/"
  rmdir "$tmp"
  config=$repo/conf/deployment.toml
  sed "s/NODE/$node/" common.toml > "$config"
  if [[ $node == cp ]]; then
    mkdir -p "$repo/components/lib"
    cp state/ojdbc.jar "$repo/components/lib/"
    sed -i.bak 's/hostname = "cp"/hostname = "classic.localhost"/;s/127.0.0.1:15672/127.0.0.1:5672/' "$config"
  fi
  if [[ $node != tm ]]; then cat "$node.toml" >> "$config"; fi
  # Only encrypted stores and templates are readable by the container UID inside this private parent.
  chmod -R a+rX "state/config/$node"
  {
    cat relay.conf
    if [[ $node == cp ]]; then
      echo 'server { listen 9444; proxy_pass 127.0.0.1:9443; }'
    fi
    if [[ $node != gateway ]]; then
      echo 'server { listen 18672 ssl; proxy_pass 127.0.0.1:5672; }'
    fi
    if [[ $node != cp ]]; then
      echo 'server { listen 127.0.0.1:15672; set $peer cp:18672; proxy_ssl on; proxy_ssl_name cp; proxy_pass $peer; }'
    fi
    if [[ $node == tm ]]; then
      echo 'server { listen 19611 ssl; proxy_pass 127.0.0.1:9611; }'
    elif [[ $node == gateway ]]; then
      echo 'server { listen 127.0.0.1:25672; set $peer tm:18672; proxy_ssl on; proxy_ssl_name tm; proxy_pass $peer; }'
      echo 'server { listen 127.0.0.1:19611; set $peer tm:19611; proxy_ssl on; proxy_ssl_name tm; proxy_pass $peer; }'
    fi
    # Hybrid TLS between containers. The last hop to each JVM stays on loopback.
    if [[ $node != tm ]]; then
      port=8243
      if [[ $node == cp ]]; then port=9443; fi
      echo "server { listen 18444 ssl; ssl_verify_client off; proxy_ssl on; proxy_ssl_name $node; proxy_ssl_conf_command Groups X25519; proxy_pass 127.0.0.1:$port; }"
    fi
    if [[ $node == gateway ]]; then
      echo 'server { listen 127.0.0.1:18443 ssl; ssl_verify_client off; ssl_ecdh_curve X25519; set $peer backend:8443; proxy_ssl on; proxy_ssl_name backend; proxy_pass $peer; }'
    fi
    echo '}'
  } > "$tls/stream.conf"
done
