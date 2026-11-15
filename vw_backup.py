#!/usr/bin/env python3
"""Off-site Vaultwarden backup (runs on the automation host).

Flow: ssh QNAP pass_dump.sh -> stream the tar over ssh straight into `age` (no plaintext on this host's disk)
      -> upload .age + .sha256 as assets of a GitHub Release in the private backups repo -> verify -> apply retention
      -> always remove the plaintext export on the QNAP.
Settings live in vw_backup.conf (next to this file). Exit code 0 = OK, 1 = failed (message on stderr, last stdout line BACKUP=...).

  vw_backup.py            run a backup
  vw_backup.py --prune    only apply retention (no new backup)
  vw_backup.py --list     list existing backups
"""
import datetime as dt
import hashlib
import json
import os
import subprocess
import sys
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))


def load_conf(path):
    conf = {}
    for line in open(path):
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            k, v = line.split("=", 1)
            conf[k.strip()] = v.strip()
    return conf


def load_env(path):
    env = {}
    for line in open(path):
        if "=" in line and not line.lstrip().startswith("#"):
            k, v = line.rstrip("\n").split("=", 1)
            env[k] = v.strip().strip('"').strip("'")
    return env


CONF = load_conf(os.environ.get("VW_BACKUP_CONF", os.path.join(HERE, "vw_backup.conf")))
TOKEN = os.environ.get(CONF["GITHUB_TOKEN_VAR"]) or load_env(CONF["ENV_FILE"]).get(CONF["GITHUB_TOKEN_VAR"])
API = "https://api.github.com"
REPO = CONF["GITHUB_REPO"]
PREFIX = CONF["RELEASE_PREFIX"]
EXPORT_FILE = CONF.get("QNAP_EXPORT_FILE", "_vw_export.tar")
UPLOAD_TIMEOUT = int(CONF.get("UPLOAD_TIMEOUT_S", "1800"))
SSH = ["ssh", "-i", CONF["QNAP_SSH_KEY"], "-o", "BatchMode=yes", "-o", "ConnectTimeout=20",
       "-o", f"UserKnownHostsFile={CONF['QNAP_KNOWN_HOSTS']}", CONF["QNAP_SSH_TARGET"]]


def gh(method, url, data=None, headers=None, raw=False, timeout=300):
    h = {"Authorization": f"Bearer {TOKEN}", "Accept": "application/vnd.github+json", "User-Agent": "vw-backup"}
    h.update(headers or {})
    body = data if raw else (json.dumps(data).encode() if data is not None else None)
    req = urllib.request.Request(url, data=body, method=method, headers=h)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            txt = r.read()
            return json.loads(txt) if txt else {}
    except urllib.error.HTTPError as e:
        raise RuntimeError(f"GitHub {method} {url.split('?')[0]} -> {e.code}: {e.read()[:200]!r}")


def remote_dump():
    cmd = f"bash {CONF['QNAP_SCRIPT_DIR']}/{CONF['QNAP_DUMP_SCRIPT']}"
    r = subprocess.run(SSH + [cmd], capture_output=True, text=True, timeout=900)
    out = r.stdout.strip().splitlines()
    manifest = next((l for l in out if l.startswith("MANIFEST:")), "")
    if not out or out[-1] != "DUMP=OK":
        raise RuntimeError(f"dump failed on QNAP: {' | '.join(out[-3:])} {r.stderr.strip()[:200]}")
    return manifest


def remote_clean():
    subprocess.run(SSH + [f"bash {CONF['QNAP_SCRIPT_DIR']}/{CONF['QNAP_DUMP_SCRIPT']} clean"], capture_output=True, timeout=120)


def stream_encrypt(dest):
    """ssh cat tar | age -R recipients > dest ; returns (sha256, size). Plaintext only exists in the pipe."""
    ssh = subprocess.Popen(SSH + [f"cat {CONF['QNAP_SCRIPT_DIR']}/{EXPORT_FILE}"], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    age = subprocess.Popen([CONF["AGE_BIN"], "-R", CONF["AGE_RECIPIENTS"]], stdin=ssh.stdout, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    ssh.stdout.close()
    h = hashlib.sha256()
    size = 0
    with open(dest, "wb") as f:
        os.chmod(dest, 0o600)
        while True:
            chunk = age.stdout.read(1 << 16)
            if not chunk:
                break
            f.write(chunk)
            h.update(chunk)
            size += len(chunk)
    age_err = age.stderr.read().decode()
    ssh_err = ssh.stderr.read().decode()
    if age.wait() != 0 or ssh.wait() != 0 or size < 1000:
        raise RuntimeError(f"stream/encrypt failed (age rc={age.returncode}, ssh rc={ssh.returncode}, {size} B): {age_err[:150]} {ssh_err[:150]}")
    with open(dest, "rb") as f:
        if f.read(22) != b"age-encryption.org/v1\n":
            raise RuntimeError("output is not an age file")
    return h.hexdigest(), size


def list_releases():
    out, page = [], 1
    while True:
        part = gh("GET", f"{API}/repos/{REPO}/releases?per_page=100&page={page}")
        out += part
        if len(part) < 100:
            return [r for r in out if r["tag_name"].startswith(PREFIX + "-")]
        page += 1


def tag_time(tag):
    return dt.datetime.strptime(tag[len(PREFIX) + 1:], "%Y%m%d-%H%M")


def retention(tags):
    """GFS: keep newest backup per day (KEEP_DAILY days), per ISO week (KEEP_WEEKLY), per month (KEEP_MONTHLY)."""
    items = sorted(((tag_time(t), t) for t in tags), reverse=True)
    keep = set()
    for key, n in ((lambda d: d.date(), int(CONF["KEEP_DAILY"])),
                   (lambda d: d.isocalendar()[:2], int(CONF["KEEP_WEEKLY"])),
                   (lambda d: (d.year, d.month), int(CONF["KEEP_MONTHLY"]))):
        seen = []
        for d, t in items:
            k = key(d)
            if k not in seen:
                seen.append(k)
                if len(seen) <= n:
                    keep.add(t)
    return keep, [t for _, t in items if t not in keep]


def prune(releases):
    by_tag = {r["tag_name"]: r for r in releases}
    keep, drop = retention(by_tag)
    for t in drop:
        gh("DELETE", f"{API}/repos/{REPO}/releases/{by_tag[t]['id']}")
        try:
            gh("DELETE", f"{API}/repos/{REPO}/git/refs/tags/{t}")
        except RuntimeError:
            pass
    return sorted(keep), drop


def main():
    if not TOKEN:
        print("BACKUP=FAILED no GitHub token", file=sys.stderr)
        return 1
    if "--list" in sys.argv:
        for r in sorted(list_releases(), key=lambda r: r["tag_name"]):
            print(r["tag_name"], [(a["name"], a["size"]) for a in r["assets"]])
        return 0
    if "--prune" in sys.argv:
        kept, dropped = prune(list_releases())
        print(f"kept={len(kept)} deleted={dropped}\nBACKUP=PRUNED")
        return 0
    os.makedirs(CONF["WORK_DIR"], mode=0o700, exist_ok=True)
    tag = f"{PREFIX}-{dt.datetime.utcnow().strftime('%Y%m%d-%H%M')}"
    enc = os.path.join(CONF["WORK_DIR"], f"{tag}.tar.age")
    try:
        manifest = remote_dump()
        sha, size = stream_encrypt(enc)
    except Exception as e:
        print(f"BACKUP=FAILED {e}", file=sys.stderr)
        return 1
    finally:
        remote_clean()
    try:
        rel = gh("POST", f"{API}/repos/{REPO}/releases", {"tag_name": tag, "name": tag, "body": f"{manifest}\nsha256={sha}\nencrypted=age", "prerelease": False})
        name = os.path.basename(enc)
        up = rel["upload_url"].split("{")[0]
        with open(enc, "rb") as f:
            a = gh("POST", f"{up}?name={name}", f, {"Content-Type": "application/octet-stream", "Content-Length": str(size)},
                   raw=True, timeout=UPLOAD_TIMEOUT)
        gh("POST", f"{up}?name={name}.sha256", f"{sha}  {name}\n".encode(), {"Content-Type": "text/plain"}, raw=True)
        if a.get("size") != size or a.get("state") != "uploaded":
            raise RuntimeError(f"upload verification failed: {a.get('size')} != {size}, state={a.get('state')}")
    except Exception as e:
        print(f"BACKUP=FAILED upload: {e}", file=sys.stderr)
        return 1
    finally:
        try:
            os.remove(enc)
        except OSError:
            pass
    kept, dropped = prune(list_releases())
    print(f"{manifest}\nrelease={tag} size={size} sha256={sha}\nkept={len(kept)} deleted={dropped}\nBACKUP=OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
