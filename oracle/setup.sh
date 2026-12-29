#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
if [[ ! -f .env ]]; then echo "Missing .env in $ROOT" >&2; exit 1; fi
set -a
# shellcheck disable=SC1091
. ./.env
set +a
for name in ORACLE_PASSWORD AM_PASSWORD SHARED_PASSWORD; do
  [[ -n "${!name:-}" && "${!name}" =~ ^[A-Za-z0-9]+$ ]] || { echo "$name must be set and alphanumeric" >&2; exit 1; }
done
for file in state/oracle/tls.crt state/oracle/tls.key state/oracle/ca.crt; do
  [[ -s "$file" ]] || { echo "Missing TLS file: $file" >&2; exit 1; }
done
openssl verify -purpose sslserver -verify_hostname oracle -CAfile state/oracle/ca.crt state/oracle/tls.crt >/dev/null
cert_key="$(openssl x509 -in state/oracle/tls.crt -pubkey -noout | openssl pkey -pubin -outform DER | openssl sha256)"
priv_key="$(openssl pkey -in state/oracle/tls.key -pubout -outform DER | openssl sha256)"
[[ "$cert_key" == "$priv_key" ]] || { echo "TLS certificate and private key do not match" >&2; exit 1; }
command -v docker >/dev/null
command -v curl >/dev/null
command -v openssl >/dev/null
command -v keytool >/dev/null

state="$ROOT/state/oracle"
mkdir -p "$state"
jdbc="$ROOT/state/ojdbc.jar"
if [[ ! -s "$jdbc" ]]; then
  curl --fail --location --silent --show-error \
    'https://repo.maven.apache.org/maven2/com/oracle/database/jdbc/ojdbc11/23.7.0.25.01/ojdbc11-23.7.0.25.01.jar' \
    --output "$jdbc.tmp"
  mv "$jdbc.tmp" "$jdbc"
fi
[[ "$(openssl dgst -sha256 "$jdbc" | awk '{print $NF}')" == ec8b7f2020b03b19f572e1bc34f94330610e86d3113ffe1e1f0474b8f5ce88ed ]] || {
  echo "Unexpected ojdbc artifact checksum" >&2
  exit 1
}

docker compose -p classic-apim up -d oracle >/dev/null
for _ in $(seq 1 180); do
  if docker compose -p classic-apim exec -T oracle healthcheck.sh >/dev/null 2>&1; then break; fi
  sleep 2
done
if ! docker compose -p classic-apim exec -T oracle healthcheck.sh >/dev/null 2>&1; then
  echo "Oracle did not become ready; inspect docker compose logs oracle" >&2
  exit 1
fi

tmp="$(mktemp -d)"
container=""
cleanup() {
  [[ -z "$container" ]] || docker rm -f "$container" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT
container="$(docker create wso2/wso2am:4.7.0)"
docker cp "$container:/home/wso2carbon/wso2am-4.7.0/dbscripts/oracle_23c.sql" "$tmp/shared.sql" >/dev/null
docker cp "$container:/home/wso2carbon/wso2am-4.7.0/dbscripts/apimgt/oracle_23c.sql" "$tmp/am.sql" >/dev/null
docker rm "$container" >/dev/null
container=""
docker cp "$tmp/shared.sql" "$(docker compose -p classic-apim ps -q oracle):/tmp/wso2-shared-oracle-23c.sql" >/dev/null
docker cp "$tmp/am.sql" "$(docker compose -p classic-apim ps -q oracle):/tmp/wso2-am-oracle-23c.sql" >/dev/null

docker compose -p classic-apim exec -T oracle bash -lc 'sqlplus -s / as sysdba' >/dev/null <<SQL
WHENEVER SQLERROR EXIT SQL.SQLCODE
ALTER SESSION SET CONTAINER=FREEPDB1;
DECLARE n NUMBER; BEGIN
  SELECT COUNT(*) INTO n FROM DBA_USERS WHERE USERNAME='AM_DB';
  IF n=0 THEN EXECUTE IMMEDIATE 'CREATE USER AM_DB IDENTIFIED BY "${AM_PASSWORD}" DEFAULT TABLESPACE USERS QUOTA UNLIMITED ON USERS'; END IF;
  SELECT COUNT(*) INTO n FROM DBA_USERS WHERE USERNAME='SHARED_DB';
  IF n=0 THEN EXECUTE IMMEDIATE 'CREATE USER SHARED_DB IDENTIFIED BY "${SHARED_PASSWORD}" DEFAULT TABLESPACE USERS QUOTA UNLIMITED ON USERS'; END IF;
END;
/
GRANT CREATE SESSION, CREATE TABLE, CREATE SEQUENCE, CREATE TRIGGER, CREATE PROCEDURE, CREATE TYPE, CREATE VIEW TO AM_DB;
GRANT CREATE SESSION, CREATE TABLE, CREATE SEQUENCE, CREATE TRIGGER, CREATE PROCEDURE, CREATE TYPE, CREATE VIEW TO SHARED_DB;
EXIT
SQL

schema_state="$(docker compose -p classic-apim exec -T oracle bash -lc 'sqlplus -s / as sysdba' <<'SQL'
WHENEVER SQLERROR EXIT SQL.SQLCODE
SET HEADING OFF FEEDBACK OFF PAGESIZE 0
ALTER SESSION SET CONTAINER=FREEPDB1;
SELECT (SELECT COUNT(*) FROM DBA_TABLES WHERE OWNER='AM_DB' AND TABLE_NAME='IDN_BASE_TABLE') || ':' ||
       (SELECT COUNT(*) FROM DBA_TABLES WHERE OWNER='SHARED_DB' AND TABLE_NAME='REG_CLUSTER_LOCK') FROM DUAL;
EXIT
SQL
)"
if [[ "$schema_state" != *0:0* ]]; then
  if [[ "$schema_state" != *1:1* ]]; then echo "Schema state is partial; refusing to overwrite it" >&2; exit 1; fi
else
  docker compose -p classic-apim exec -T oracle bash -lc 'sqlplus -s /nolog' >/dev/null <<SQL
WHENEVER SQLERROR EXIT SQL.SQLCODE
CONNECT AM_DB/"$AM_PASSWORD"@//localhost:1521/FREEPDB1
@/tmp/wso2-am-oracle-23c.sql
EXIT
SQL
  docker compose -p classic-apim exec -T oracle bash -lc 'sqlplus -s /nolog' >/dev/null <<SQL
WHENEVER SQLERROR EXIT SQL.SQLCODE
CONNECT SHARED_DB/"$SHARED_PASSWORD"@//localhost:1521/FREEPDB1
@/tmp/wso2-shared-oracle-23c.sql
EXIT
SQL
fi

bash oracle/wallet.sh

cat >"$tmp/listener.ora" <<'EOF'
LISTENER =
  (DESCRIPTION_LIST =
    (DESCRIPTION =
      (ADDRESS = (PROTOCOL = IPC)(KEY = EXTPROC_FOR_FREE))
      (ADDRESS = (PROTOCOL = TCPS)(HOST = 0.0.0.0)(PORT = 2484))
    )
  )
SID_LIST_LISTENER =
  (SID_LIST =
    (SID_DESC = (GLOBAL_DBNAME = FREEPDB1)(SID_NAME = FREE))
  )
WALLET_LOCATION = (SOURCE = (METHOD = FILE) (METHOD_DATA = (DIRECTORY = /opt/oracle/oradata/tls-wallet)))
SSL_CLIENT_AUTHENTICATION = FALSE
TLS_VERSION = 1.3
EOF
cat >"$tmp/sqlnet.ora" <<'EOF'
NAMES.DIRECTORY_PATH = (EZCONNECT, TNSNAMES)
WALLET_LOCATION = (SOURCE = (METHOD = FILE) (METHOD_DATA = (DIRECTORY = /opt/oracle/oradata/tls-wallet)))
SSL_CLIENT_AUTHENTICATION = FALSE
SSL_VERSION = 1.3
TLS_VERSION = 1.3
EOF
docker compose -p classic-apim exec -T --user oracle oracle sh -c 'umask 077; cat > /tmp/listener.ora' <"$tmp/listener.ora"
docker compose -p classic-apim exec -T --user oracle oracle sh -c 'umask 077; cat > /tmp/sqlnet.ora' <"$tmp/sqlnet.ora"
docker compose -p classic-apim exec -T oracle bash -lc '
  set -e
  dbconfig=/opt/oracle/oradata/dbconfig/FREE
  cp /tmp/listener.ora "$dbconfig/listener.ora"
  cp /tmp/sqlnet.ora "$dbconfig/sqlnet.ora"
  chown oracle:oinstall "$dbconfig/listener.ora" "$dbconfig/sqlnet.ora"
  rm -f /tmp/listener.ora /tmp/sqlnet.ora
 '
docker compose -p classic-apim exec -T --user oracle oracle bash -lc '
  set -e
  lsnrctl stop >/dev/null 2>&1 || true
  lsnrctl start >/dev/null
  test -L /opt/oracle/product/26ai/dbhomeFree/network/admin/listener.ora
  test "$(readlink -f /opt/oracle/product/26ai/dbhomeFree/network/admin/listener.ora)" = /opt/oracle/oradata/dbconfig/FREE/listener.ora
  status="$(lsnrctl status)"
  grep -Eq "PROTOCOL=tcps" <<<"$status"
  if grep -Eq "PROTOCOL=tcp[)]" <<<"$status"; then exit 1; fi
'

keytool -importcert -noprompt -alias oracle-lab-ca -file "$state/ca.crt" \
  -keystore "$tmp/truststore.p12" -storetype PKCS12 -storepass lab-trust-only >/dev/null 2>&1
cat >"$tmp/TCPSProbe.java" <<'JAVA'
import java.sql.*;
public class TCPSProbe {
  public static void main(String[] a) throws Exception {
    System.setProperty("javax.net.ssl.trustStore", "/probe/truststore.p12");
    System.setProperty("javax.net.ssl.trustStorePassword", "lab-trust-only");
    String url = "jdbc:oracle:thin:@(DESCRIPTION=(ADDRESS=(PROTOCOL=TCPS)(HOST=oracle)(PORT=2484))(CONNECT_DATA=(SERVICE_NAME=FREEPDB1))(SECURITY=(SSL_SERVER_DN_MATCH=yes)(SSL_SERVER_CERT_DN=CN=oracle)))";
    String user = System.getenv("DB_USER");
    String password = System.getenv(user.equals("AM_DB") ? "AM_PASSWORD" : "SHARED_PASSWORD");
    try (Connection c = DriverManager.getConnection(url, user, password); Statement s = c.createStatement(); ResultSet r = s.executeQuery("select user from dual")) {
      if (!r.next() || !user.equals(r.getString(1))) throw new IllegalStateException("unexpected database user");
      System.out.println("TCPS JDBC connected as " + r.getString(1));
    }
  }
}
JAVA
printf 'DB_USER=AM_DB\nAM_PASSWORD=%s\n' "$AM_PASSWORD" >"$tmp/probe-am.env"
printf 'DB_USER=SHARED_DB\nSHARED_PASSWORD=%s\n' "$SHARED_PASSWORD" >"$tmp/probe-shared.env"
docker run --rm --network classic-apim_default \
  --env-file "$tmp/probe-am.env" --entrypoint java \
  -v "$jdbc:/state/ojdbc.jar:ro" -v "$tmp:/probe:ro" \
  wso2/wso2am:4.7.0 -cp /state/ojdbc.jar:/probe \
  /probe/TCPSProbe.java
docker run --rm --network classic-apim_default \
  --env-file "$tmp/probe-shared.env" --entrypoint java \
  -v "$jdbc:/state/ojdbc.jar:ro" -v "$tmp:/probe:ro" \
  wso2/wso2am:4.7.0 -cp /state/ojdbc.jar:/probe \
  /probe/TCPSProbe.java
echo "Oracle schema and TCPS JDBC checks passed."
