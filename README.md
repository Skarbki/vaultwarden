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

Off-site encrypted backups: see **[`Skarbki/backups`](https://github.com/Skarbki/backups)** (shared engine in `engine/`, Vaultwarden settings in `services/vaultwarden/`, Releases = the backups). Run from the automation host, never from the QNAP: the QNAP holds no encryption key and no GitHub token.

`pass_dump.sh` (runs on the QNAP) is kept here too because the restore-test scripts use it; the canonical copy for the backup job is `backups/services/vaultwarden/pass_dump.sh`. It makes a consistent export: SQLite `.backup` of a read-only mounted volume, `rsa_key.pem`, attachments, sends, compose, conf, `pass_web.env`, integrity check, manifest. It leaves `_vw_export.tar` (mode 600) for the engine to pull.

Encryption: [age](https://github.com/FiloSottile/age); recipients are a file with one public key per line (adding one affects NEW backups only).

### Restore (needs the age private key)
```sh
gh release download <tag> -R Skarbki/backups          # or download in the browser
age -d -i key.txt vaultwarden-<tag>.tar.age > vw.tar
mkdir vw && tar -C vw -xf vw.tar                      # data/, config/, MANIFEST.txt
```
Then follow "Restore from a backup directory" above (`data/` -> data volume, `config/` -> compose dir).

### Trying a restore without touching production
- `pass_restore_demo.sh start|stop` - fresh export -> new volume -> throw-away container (own MAC, self-signed HTTPS, no SMTP). Prints the URL.
- `pass_restore_from_dir.sh start <dir>|stop` - same, but from a `data/` directory you supply (e.g. a decrypted off-site backup). `stop` also deletes `<dir>`.
Both leave production (`pass_web`, volume `pass_web2`) untouched. Verified end to end on 2026-11-15 (backup downloaded from GitHub, decrypted on a Mac, restored, login OK).
