## Retest with the standalone API Platform stopped

29 December 2026, same host, Classic stack only among the two demos. TLS and subscription checks passed. At 1,000 scheduled requests/s for 60 seconds, the 64-in-flight client skipped 10,870 arrivals. All 49,130 sent requests returned valid responses, four after cutoff. The benchmark failed: 49,126 in-window completions (818.77 TPS). No HTTP errors, monitored OOM kills or container restarts. Across 118 samples CPU averaged 1.119 cores and peaked at 1.872; memory averaged 5,201.5 MiB and peaked at 5,227.9 MiB. The gateway relay reached its 96 MiB limit. This run does not establish the cause of the stalls or sustainable capacity.

# Local verification, 29 December 2026

Mac ARM64, OrbStack, Docker Compose 5.5.0, Java 25.0.2 in WSO2, Go 1.27.5 on the host. Other containers including the standalone demo shared the host. The load generator is outside the container budget.

## Security and lifecycle checks

- Kryptkeeper issued six RSA-3072 service certificates. Verified the chain, DNS names and key matches. A repeat CA setup preserved the identities. Three WSO2 nodes use separate TLS and signing stores.
- The initial RSA-2048 request failed the CA policy. The Oracle slim image lacked the Java tooling for wallet import. The setup now runs the pinned Oracle PKI library on the host and streams the auto-login wallet to the private database volume.
- Oracle AI Database 26ai Free 23.26.4.0.0 has 246 AM_DB and 51 SHARED_DB tables after initial import. The database listener uses local IPC and TCPS 2484 with no host ports. Verified both JDBC accounts, hostname checks and rejection of TLS 1.2 after listener hardening. The database and wallet survived container recreation.
- A TLS-terminating JDBC relay failed with ORA-17002. Direct TCPS restored connectivity. An independent OpenSSL client negotiated X25519MLKEM768 with Oracle. JDBC key exchange remains unverified.
- Both public virtual hosts accepted TLS 1.3 X25519MLKEM768 and rejected TLS 1.2 and X25519 alone. Separate probes negotiated the hybrid group at the control-plane relay, gateway relay and backend. The gateway JVM and local backend relay accepted ordinary X25519 on loopback. This is hybrid transport on selected hops with conventional certificate signatures.
- Imported Echo 1.0 from OpenAPI, deployed revision 1 to Default, published and subscribed ClassicEcho to Unlimited. The first valid JWT failed because the gateway could not resolve the issuer. Added a private control-plane DNS alias and verified the JWKS route. Repeated setup uses the saved API ID.

## Load test

The client schedules 1,000 HTTPS requests per second over 60 seconds, checks HTTP 200 and the JSON message, and counts completions before the cutoff separately. Timeout is three seconds. Each run uses one existing subscription and a reusable HTTP client. Docker stats reports CPU as percentages of one core. Aggregate peaks are sampled totals. The per-container memory limits include JVM and native overhead.

The first run with the original 6 CPU and 6 GiB split returned 4,691 valid responses, 15,738 HTTP 500, 39,436 HTTP 502 and 135 client failures. The relay logged exhaustion of 256 worker connections. WSO2 suspended the endpoint. The revised split in the README increases the gateway relay from 0.05 to 0.40 CPU and from 32 to 96 MiB. The connection limit is 4,096. Total allocation is unchanged.
