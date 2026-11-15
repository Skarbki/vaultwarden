#!/usr/bin/env python3
"""Generic cron wrapper for off-site backups (database + config) that use the shared engine vw_backup.py.
no_agent job: stdout = Telegram message, empty = silent.

  offsite_backup_cron.py <name> run|check
    <name> = vaultwarden | immich | nextcloud   (settings in CONFS below)
  run    run a backup; silent on success, alert on failure
  check  alert when the newest backup of this service in GitHub is older than MAX_AGE_H (or missing)
"""
import datetime as dt
import os
import subprocess
import sys

ENGINE_DIR = "/data/hermes/repos/vaultwarden"          # clone holding vw_backup.py (the shared engine)
MAX_AGE_H = 36
CONFS = {   # name -> (conf file, label for messages)
    "vaultwarden": (ENGINE_DIR + "/vw_backup.conf", "Vaultwardena"),
    "immich": ("/data/hermes/repos/immich/immich_backup.conf", "bazy Immicha"),
    "nextcloud": ("/data/hermes/repos/nextcloud/nextcloud_backup.conf", "bazy Nextclouda"),
}


def run(label):
    r = subprocess.run([sys.executable, "vw_backup.py"], capture_output=True, text=True, timeout=3000)
    if r.returncode != 0 or "BACKUP=OK" not in r.stdout:
        err = (r.stderr.strip() or r.stdout.strip())[-400:]
        print(f"⚠️ Backup {label} NIE powiódł się.\n{err}")


def check(label):
    import vw_backup as v
    try:
        rels = v.list_releases()
    except Exception as e:
        print(f"⚠️ Nie mogę sprawdzić backupów {label} na GitHubie: {e}")
        return
    if not rels:
        print(f"⚠️ W Skarbki/backups nie ma żadnego backupu {label}.")
        return
    newest = max(v.tag_time(r["tag_name"]) for r in rels)
    age_h = (dt.datetime.utcnow() - newest).total_seconds() / 3600
    if age_h > MAX_AGE_H:
        print(f"⚠️ Ostatni backup {label} ma {age_h:.0f} h (limit {MAX_AGE_H} h): {newest:%Y-%m-%d %H:%M} UTC.")


if __name__ == "__main__":
    name = sys.argv[1] if len(sys.argv) > 1 else ""
    mode = sys.argv[2] if len(sys.argv) > 2 else "run"
    if name not in CONFS or mode not in ("run", "check"):
        print("usage: offsite_backup_cron.py vaultwarden|immich|nextcloud run|check")
        sys.exit(2)
    conf, label = CONFS[name]
    os.environ["VW_BACKUP_CONF"] = conf
    sys.path.insert(0, ENGINE_DIR)
    os.chdir(ENGINE_DIR)
    {"run": run, "check": check}[mode](label)
