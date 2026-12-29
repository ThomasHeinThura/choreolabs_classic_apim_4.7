# Classic API Manager 4.7 lab

Run a distributed WSO2 API Manager with an Oracle control plane and a subscribed HTTPS Echo API. This is a single-host experiment for synthetic traffic. It has no HA or failover. [Run record](RESULTS.md)

## Plan and acceptance

1. Create an isolated Kryptkeeper CA and six service identities. Preserve keys across restarts.
2. Load WSO2's Oracle schemas into separate AM_DB and SHARED_DB accounts. Verify both through TCPS with server identity checks.
3. Start the control plane, Traffic Manager and Classic Gateway as separate JVMs. Require TLS 1.3 for API traffic. Check hybrid negotiation and rejection of classical-only clients separately.
4. Import Echo from OpenAPI, deploy a revision, publish, subscribe ClassicEcho to Unlimited and issue a client credentials token. Missing and malformed tokens must fail. A subscribed request must return HTTP 200 and the expected JSON.
5. Only after smoke tests pass, schedule 60,000 requests over 60 seconds. Report valid completions inside the window, failures, send lag, latency and sampled container resources. Stop on an OOM or broken authentication. A late success counts outside the window.

## Local setup

Use Docker Compose with include support, Git, Bash, curl, jq, OpenSSL 3.5+ (set OPENSSL for the TLS probe if necessary), JDK 22 with java and keytool, Python 3 with OpenSSL 3.5+ and Go 1.25+ for load. Confirm classic.localhost and api.classic.localhost resolve to 127.0.0.1. Use an isolated host with space for images, Oracle storage, the Docker VM and host load generator. Ensure ports 9444 and 18080 and Compose project classic-apim are unused. Only use a trusted Docker host.

```sh
git clone https://github.com/ThomasHeinThura/choreolabs_classic_apim_4.7.git
cd choreolabs_classic_apim_4.7
bash bootstrap.sh
bash test.sh
bash load-test.sh 1000 60
```

## Portal URLs and login

| Portal | Local URL |
|---|---|
| Publisher | https://classic.localhost:9444/publisher/ |
| Developer Portal | https://classic.localhost:9444/devportal/ |
| Admin Portal | https://classic.localhost:9444/admin/ |

Sign in as `admin`. Bootstrap generates the password in `APIM_ADMIN_PASSWORD` in the local `.env` file. On macOS, run this from the repository root to copy it without displaying it:

```bash
sed -n 's/^APIM_ADMIN_PASSWORD=//p' .env | tr -d '\r\n' | pbcopy
```

Use a browser that supports TLS 1.3 with `X25519MLKEM768`. Trust `state/nginx/ca.crt` only in a dedicated lab trust store. Never disable certificate verification.

## Routing and budget

| Service | vCPU | MiB | Role |
|---|---:|---:|---|
| nginx | 0.45 | 80 | Loopback ingress on 9444, two virtual hosts |
| cp | 0.90 | 1,408 | Publisher, DevPortal, resident key manager, Oracle pools |
| tm | 0.75 | 960 | Traffic Manager |
| gateway | 2.15 | 1,280 | Classic API Gateway on 8243 |
| Three event proxies combined | 0.50 | 160 | TLS for API and event traffic |
| backend | 0.10 | 80 | HTTPS static JSON response on 8443 |
| oracle | 0.90 | 2,048 | Oracle Free, FREEPDB1 |
| kryptkeeper | 0.25 | 128 | CA and SQLite state |
| **Total** | **6.00** | **6,144** | Container ceilings only |

Clients call https://api.classic.localhost:9444/echo/1.0/ping with a bearer token. nginx forwards to the gateway relay on 18444. The relay verifies the Java listener on loopback port 8243. Echo points to https://localhost:18443 in the gateway namespace. That relay verifies https://backend:8443/ping. The corresponding control-plane path uses relay port 18444 and Java port 9443. Oracle stores management state. Echo does no per-request SQL. Unlimited exercises subscription validation without proving quota enforcement.

The edge, the nginx-to-relay connections and the backend require X25519MLKEM768, a hybrid classical and post-quantum key exchange. Certificates use conventional signatures. TLS 1.3 alone does not establish hybrid exchange. Each event proxy shares its JVM's network namespace, forwarding local TCP over mutual TLS between containers. The Java loopback legs use conventional TLS 1.3. The control plane uses JDBC directly to oracle:2484/FREEPDB1 with certificate validation, separate database passwords and server-authenticated TCPS. The listener accepts TLS 1.3 only. A standalone client can negotiate hybrid with Oracle, but that does not prove JDBC selected it. WSO2 management, JWKS and Traffic Manager authentication connections have no hybrid guarantee. Legacy internal listeners still exist. Do not attach untrusted containers. Never treat this design as end-to-end post-quantum protection.

## Operations

Use `docker compose ps`, `docker compose stats` and private service logs to investigate startup, throttling and restarts. A gateway failure interrupts API calls. A control-plane or database outage affects management and token issuance. A Traffic Manager failure can interrupt rate decisions. A CA outage blocks issuance. Recheck the smoke tests after recovery.

Stop with `docker compose stop`. Preserve .env, state/, ca/state/ and all project volumes together in an encrypted offline backup while stopped. Losing the encryption key or CA can make stored data unusable. Run `bash bootstrap.sh` to bring services back in dependency order and refresh the test token. The Oracle setup restarts the listener, so reserve this command for setup or maintenance. For normal verification use `bash test.sh`. The benchmark uses the last token and a three-second request timeout. Run it soon after testing. Logs and samples are under state/. The dashboard is outside this build. Kryptkeeper exposes its management API on loopback 18080. Its bootstrap credentials are in ca/state/credentials.env. The lab uses a dedicated CA and separate Java signing stores. Certificate renewal is manual. Check expiry with `openssl x509 -in state/nginx/tls.crt -noout -dates`. Never use down -v on data you need. Keep credentials, logs and backups out of Git. Budget for local hardware and storage. No cloud resources are provisioned.

## References checked 29 December 2026

- [WSO2 4.7 distributed setup](https://github.com/wso2/docs-apim/blob/4.7.0/en/docs/includes/deploy/steps-to-deploy-apim-in-a-distributed-setup-with-tm-separation.md) and the OpenAPI contracts packaged in the 4.7.0 Publisher and DevPortal WAR files
- [WSO2 Docker sources](https://github.com/wso2/docker-apim/tree/4.7.x) and [Oracle Free image](https://github.com/gvenzl/oci-oracle-free)
- [Kryptkeeper](https://github.com/bpmforge/kryptkeeper) and [OpenSSL groups](https://docs.openssl.org/3.5/man3/SSL_CTX_set1_curves/)
