# vaultwarden

Controlled updates of a self-hosted [Vaultwarden](https://github.com/dani-garcia/vaultwarden) instance running as a Docker Compose project on a QNAP (Container Station). The scripts run **on the QNAP** (BusyBox + bash), started over SSH by an automation host.

## Layout

| File | Purpose |
|---|---|
| `pass_web.conf` | **The only place with environment-specific values** (paths, container/volume/network names, MAC, public URL). Edit here when something changes. |
| `docker-compose.yml` | Service definition. Uses variables from `pass_web.conf`; the image tag is pinned to an exact version (e.g. `1.37.5`). |
| `.env.example` | Template for `pass_web.env` (Vaultwarden settings incl. SMTP). The real file stays on the QNAP, `chmod 600`, never committed. |
| `pass_update.sh` | Update with backup, health check and automatic rollback. |
| `pass_test.sh` | Throw-away test of `pass_update.sh` on a **copy** of production data. Production is only read. |
| `Dockerfile.sqlite-helper` | Tiny image with `sqlite3`, used for consistent online backups (`.backup`). Build: `docker build -f Dockerfile.sqlite-helper -t hermes-sqlite:1 .` |

## Configuration

All defaults live in `pass_web.conf`. Variables already set in the environment win (the test script uses this).

```sh
# manual docker compose run
set -a; . ./pass_web.conf; set +a
docker compose -p "$PW_PROJECT" -f docker-compose.yml config   # check
```

Notes:
- `PW_MAC` must stay constant: the router reserves the IP for it and the reverse proxy points there.
- The volume and network are **external** (they must already exist).
- Secrets are never in this repository. See `.env.example`; `.gitignore` excludes `*.env`, keys and databases.

## Update

```sh
bash pass_update.sh vaultwarden            # update to the newest release
bash pass_update.sh vaultwarden 1.37.5     # update to a specific version
```

Steps: pull the image, pin the version in compose, **one consistent backup** of `/data` (`sqlite3 .backup` + `rsa_key.pem`, attachments, sends), recreate the container, wait for `healthy`, verify version, row counts (users/ciphers/organizations), MAC and the public URL.

Results (last line): `RESULT=OK`, `RESULT=UP_TO_DATE`, `RESULT=ROLLED_BACK`, `RESULT=ABORTED`.

### Rollback
If verification fails, the script restores the previous image (tagged `pass-prev`), the previous compose tag and the database backup, then verifies again. Only one backup is kept; the previous one is deleted after a successful update.

### Versions
Docker Hub has only `X.Y.Z` and `latest` tags (no `1`/`1.37`), so the compose file pins the exact version. Policy used by the automation: new releases inside the same major line are applied automatically; a new major version waits for `X.0.2` or 14 days after `X.0.0`.

## Testing safely

```sh
bash pass_test.sh
```

Creates `pass_web_test` with another MAC and a copied volume, runs update, "already up to date" and a **rollback with deliberately damaged data**, compares row counts with production and cleans up.

## Restore from a backup directory

1. Stop the container: `docker compose -p "$PW_PROJECT" -f docker-compose.yml down`.
2. Put `db.sqlite3`, `rsa_key.pem`, `attachments/`, `sends/` from the backup into the data volume (`$PW_VOLUME`, mounted at `/data`).
3. `up -d` and check `/alive` and `/api/version`.

Off-site encrypted backups are a separate step (see the `backups` repository, planned).
