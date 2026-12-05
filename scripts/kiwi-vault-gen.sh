#!/usr/bin/env bash
#
# kiwi-vault-gen.sh — add every missing Kiwi secret to the vaults.
#
# WHAT: decrypts each vault into memory (never to disk, never to the screen),
#   finds which secrets are missing, generates them, appends them to the
#   existing plaintext and encrypts the result back in place.
# WHY: playbooks/kiwi.yml needs ~20 secrets, plus the Tempo secrets its traces
#   depend on (docs/kiwi.md, Tracing); hand-pasting them is slow and a missed
#   one only shows up as an undefined-variable error mid-deploy.
# Existing values are NEVER changed or re-generated: re-running is safe and
#   only fills gaps. Creates a vault file if it does not exist.
#
# Vaults it writes:
#   group_vars/kiwi/vault.yml        vault_kiwi_*
#   group_vars/all/vault.yml         vault_tempo_push_password
#   group_vars/monitoring/vault.yml  vault_tempo_push_htpasswd, vault_tempo_s3_*
#
# Usage (from anywhere; uses the repo's ansible.cfg vault password file):
#   scripts/kiwi-vault-gen.sh            # add the missing secrets
#   scripts/kiwi-vault-gen.sh --dry-run  # only list what is missing
#
# Generated: Postgres passwords, API tokens, restic password, Garage key pairs
#   (format of scripts/garage-keygen.sh: GK + 24 hex / 64 hex), the Tempo push
#   password and its Traefik htpasswd hash (openssl passwd -apr1, bare hash
#   with no "user:" prefix, as playbooks/tempo.yml expects).
# Asked for (hidden input; Enter skips it; or set KIWI_WG_KEY):
#   vault_kiwi_wireguard_private_key,
#   the [Interface] PrivateKey of a ProtonVPN WireGuard config
#   (account.proton.me -> VPN -> WireGuard). It cannot be generated.
#
# Then: make monitoring (Tempo bucket key + push auth), make app service=kiwi
#   (imports the Kiwi Garage keys, sends the push password).
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
cd "$repo"
dry_run=false
[[ "${1:-}" == "--dry-run" ]] && dry_run=true

# Keep this list in sync with the vault vars used by roles/kiwi,
# playbooks/kiwi.yml, group_vars/kiwi*/main.yml and playbooks/tempo.yml.
#   vault: kiwi | all | monitoring (the group_vars/<vault>/vault.yml file)
#   kind:  password | token | restic | garage (prefix -> _access_key/_secret_key)
#          | ask | htpasswd:<var> (apr1 hash of <var>, listed above it)
specs='
kiwi        vault_kiwi_postgres_password        password
kiwi        vault_kiwi_crawler_db_password      password
kiwi        vault_kiwi_indexer_db_password      password
kiwi        vault_kiwi_indexer_gpu_db_password  password
kiwi        vault_kiwi_crawler_token            token
kiwi        vault_kiwi_web_token                token
kiwi        vault_kiwi_restic_password          restic
kiwi        vault_kiwi_crawler_s3               garage
kiwi        vault_kiwi_indexer_s3               garage
kiwi        vault_kiwi_gpu_s3                   garage
kiwi        vault_kiwi_backup_s3                garage
kiwi        vault_kiwi_wireguard_private_key    ask
all         vault_tempo_push_password           password
monitoring  vault_tempo_push_htpasswd           htpasswd:vault_tempo_push_password
monitoring  vault_tempo_s3                      garage
'

# Python does the work: decrypt, find the gaps, generate, encrypt. Plaintext
# only lives in its memory and in pipes to ansible-vault. Values come only
# from generators, $KIWI_WG_KEY or the hidden prompt.
gen_py='
import base64, getpass, os, secrets, subprocess, sys, tempfile, yaml

dry_run, specs, garage = sys.argv[1] == "true", sys.argv[2], sys.argv[3]
files = {
    "kiwi": os.environ.get("KIWI_VAULT_FILE", "group_vars/kiwi/vault.yml"),
    "all": "group_vars/all/vault.yml",
    "monitoring": "group_vars/monitoring/vault.yml",
}

def view(path):
    if not os.path.exists(path):
        return "---\n"
    return subprocess.run(["ansible-vault", "view", path], check=True,
                          stdout=subprocess.PIPE, text=True).stdout

def apr1(password):
    return subprocess.run(["openssl", "passwd", "-apr1", "-stdin"], check=True,
                          input=password + "\n", stdout=subprocess.PIPE,
                          text=True).stdout.strip()

gen = {
    "password": lambda: secrets.token_hex(32),
    "token": lambda: secrets.token_hex(32),
    "restic": lambda: base64.b64encode(secrets.token_bytes(32)).decode(),
}

text = {f: view(p) for f, p in files.items()}
have = {f: (yaml.safe_load(t) or {}) for f, t in text.items()}
known = {n: v for h in have.values() for n, v in h.items()}  # all vaults
added = set()
add = {f: [] for f in files}  # vault -> [(name, value or None)]

def put(f, name, value):
    add[f].append((name, value))
    known[name] = value
    added.add(name)

for line in specs.strip().splitlines():
    f, name, kind = line.split()
    h = have[f]
    if kind == "garage":
        names = [name + "_access_key", name + "_secret_key"]
        if all(n in h for n in names):
            continue
        if any(n in h for n in names):
            sys.exit(f"{name}: only one half of the key pair is in {files[f]}; fix it by hand")
        out = subprocess.run([garage, name], check=True, stdout=subprocess.PIPE, text=True).stdout
        for l in out.splitlines():
            if l and not l.startswith("#"):
                k, v = l.split(": ", 1)
                put(f, k, v.strip().strip(chr(34)))
    elif kind.startswith("htpasswd:"):
        src = kind.split(":", 1)[1]
        if name in h:
            # A new password would not match the existing hash.
            if src in added:
                sys.exit(f"{name} is in {files[f]} but {src} is not: add the "
                         f"password by hand, or delete the hash to generate both")
            continue
        put(f, name, apr1(known[src]))
    elif name in h:
        continue
    elif kind == "ask":
        put(f, name, os.environ.get("KIWI_WG_KEY") or None)
    else:
        put(f, name, gen[kind]())

if not any(add.values()):
    print("All Kiwi secrets are in the vaults. Nothing to do.")
    sys.exit(0)
for f, items in add.items():
    if items:
        print(f"Missing in {files[f]}:")
        print("".join(f"  {n}\n" for n, _ in items), end="")
if dry_run:
    sys.exit(0)

# The WireGuard key: from $KIWI_WG_KEY, else a hidden prompt, else skipped.
for f, items in add.items():
    for i, (n, v) in enumerate(items):
        if v is None:
            if sys.stdin.isatty():
                v = getpass.getpass("ProtonVPN WireGuard PrivateKey (Enter to skip): ")
            if not v:
                print(f"Skipping {n}: the crawler deploy fails until you add it (re-run this script).")
            items[i] = (n, v or None)
    add[f] = [(n, v) for n, v in items if v is not None]

# Encrypt every changed vault into a temp file next to it, then replace them
# all: a failure at any step leaves every old vault untouched.
tmps = []
try:
    for f, items in add.items():
        if not items:
            continue
        t = text[f]
        if not t.strip():
            t = "---\n"
        if not t.endswith("\n"):
            t += "\n"
        t += "\n# --- Added by scripts/kiwi-vault-gen.sh ---\n"
        t += "".join(f"{n}: {yaml.safe_dump(v, default_style=chr(34)).strip()}\n" for n, v in items)
        yaml.safe_load(t)  # the result must still parse
        fd, tmp = tempfile.mkstemp(dir=os.path.dirname(files[f]) or ".", prefix=".vault.")
        os.close(fd)
        tmps.append((tmp, files[f]))
        subprocess.run(["ansible-vault", "encrypt", "--output", tmp], check=True,
                       input=t, text=True, stdout=subprocess.DEVNULL)
    for tmp, path in tmps:
        os.replace(tmp, path)
except BaseException:
    for tmp, _ in tmps:
        if os.path.exists(tmp):
            os.remove(tmp)
    raise

changed = [files[f] for f, items in add.items() if items]
if not changed:
    sys.exit(0)
print("Updated (encrypted): " + ", ".join(changed) + ". Values were not printed.")
nxt = []
if add["monitoring"]:
    nxt.append("make monitoring (Tempo bucket key + push auth)")
if add["kiwi"] or add["all"]:
    nxt.append("make app service=kiwi (Garage keys, push password)")
print("Next: commit them, then " + ", then ".join(nxt) + ".")
'

uv run --quiet python -c "$gen_py" "$dry_run" "$specs" "$repo/scripts/garage-keygen.sh"
