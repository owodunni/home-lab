#!/usr/bin/env bash
#
# kiwi-vault-gen.sh — add every missing Kiwi secret to group_vars/kiwi/vault.yml.
#
# WHAT: decrypts the vault in a pipe (never to disk, never to the screen),
#   finds which vault_kiwi_* vars are missing, generates them, appends them to
#   the existing plaintext and encrypts the result back in place.
# WHY: playbooks/kiwi.yml needs ~20 secrets; hand-pasting them is slow and a
#   missed one only shows up as an undefined-variable error mid-deploy.
# Existing values are NEVER changed or re-generated: re-running is safe and
#   only fills gaps. Creates the vault file if it does not exist.
#
# Usage (from anywhere; uses the repo's ansible.cfg vault password file):
#   scripts/kiwi-vault-gen.sh            # add the missing secrets
#   scripts/kiwi-vault-gen.sh --dry-run  # only list what is missing
#
# Generated: Postgres passwords, API tokens, restic password, Garage key pairs
#   (format of scripts/garage-keygen.sh: GK + 24 hex / 64 hex).
# Asked for (hidden input; Enter skips it; or set KIWI_WG_KEY):
#   vault_kiwi_wireguard_private_key,
#   the [Interface] PrivateKey of a ProtonVPN WireGuard config
#   (account.proton.me -> VPN -> WireGuard). It cannot be generated.
# Not handled: the MVP keys vault_kiwi_inbox_s3_* / vault_kiwi_thumbs_s3_*
#   (they exist already; they go away after the cut-over, docs/kiwi.md).
#
# After it adds Garage keys, run `make app service=kiwi` to import them.
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
cd "$repo"
vault="${KIWI_VAULT_FILE:-group_vars/kiwi/vault.yml}"
dry_run=false
[[ "${1:-}" == "--dry-run" ]] && dry_run=true

# Keep this list in sync with the vault_kiwi_* vars used by roles/kiwi,
# playbooks/kiwi.yml and group_vars/kiwi*/main.yml.
#   kind: password | token | restic | garage (prefix -> _access_key/_secret_key) | ask
specs='
vault_kiwi_postgres_password        password
vault_kiwi_crawler_db_password      password
vault_kiwi_indexer_db_password      password
vault_kiwi_indexer_gpu_db_password  password
vault_kiwi_crawler_token            token
vault_kiwi_web_token                token
vault_kiwi_restic_password          restic
vault_kiwi_crawler_s3               garage
vault_kiwi_indexer_s3               garage
vault_kiwi_gpu_s3                   garage
vault_kiwi_backup_s3                garage
vault_kiwi_wireguard_private_key    ask
'

# Reads the vault plaintext on stdin. Mode "missing": print the names of the
# missing vars. Mode "merge": print the plaintext with the missing vars
# appended. Values come only from generators and $KIWI_WG_KEY.
merge_py='
import os, secrets, base64, subprocess, sys, yaml
mode, specs, garage = sys.argv[1], sys.argv[2], sys.argv[3]
text = sys.stdin.read()
have = set((yaml.safe_load(text) or {}).keys())
gen = {
    "password": lambda: secrets.token_hex(32),
    "token": lambda: secrets.token_hex(32),
    "restic": lambda: base64.b64encode(secrets.token_bytes(32)).decode(),
}
add = []  # (name, value or None)
for line in specs.strip().splitlines():
    name, kind = line.split()
    if kind == "garage":
        names = [name + "_access_key", name + "_secret_key"]
        if all(n in have for n in names):
            continue
        if any(n in have for n in names):
            sys.exit(f"{name}: only one half of the key pair is in the vault; fix it by hand")
        out = subprocess.run([garage, name], check=True, capture_output=True, text=True).stdout
        for l in out.splitlines():
            if l and not l.startswith("#"):
                k, v = l.split(": ", 1)
                add.append((k, v.strip().strip(chr(34))))
    elif name not in have:
        if kind == "ask":
            v = os.environ.get("KIWI_WG_KEY", "")
            add.append((name, v or None))
        else:
            add.append((name, gen[kind]()))
if mode == "missing":
    print("\n".join(n for n, _ in add))
    sys.exit(0)
add = [(n, v) for n, v in add if v is not None]
if not text.strip():
    text = "---\n"
if not text.endswith("\n"):
    text += "\n"
if add:
    text += "\n# --- Added by scripts/kiwi-vault-gen.sh ---\n"
    text += "".join(f"{n}: {yaml.safe_dump(v, default_style=chr(34)).strip()}\n" for n, v in add)
yaml.safe_load(text)  # the result must still parse
sys.stdout.write(text)
'

py() { uv run --quiet python -c "$merge_py" "$@" "$specs" "$repo/scripts/garage-keygen.sh"; }
plaintext() {
  if [[ -f "$vault" ]]; then uv run --quiet ansible-vault view "$vault"; else printf -- '---\n'; fi
}

missing="$(plaintext | py missing)"
if [[ -z "$missing" ]]; then
  echo "All Kiwi secrets are in $vault. Nothing to do."
  exit 0
fi
echo "Missing in $vault:"
sed 's/^/  /' <<<"$missing"
$dry_run && exit 0

# KIWI_WG_KEY may also come from the environment (non-interactive runs).
KIWI_WG_KEY="${KIWI_WG_KEY:-}"
if grep -qx vault_kiwi_wireguard_private_key <<<"$missing"; then
  if [[ -z "$KIWI_WG_KEY" && -t 0 ]]; then
    read -rsp "ProtonVPN WireGuard PrivateKey (Enter to skip): " KIWI_WG_KEY
    echo
  fi
  if [[ -z "$KIWI_WG_KEY" ]]; then
    echo "Skipping vault_kiwi_wireguard_private_key: the crawler deploy fails until you add it (re-run this script)."
    [[ "$missing" == vault_kiwi_wireguard_private_key ]] && exit 0
  fi
fi
export KIWI_WG_KEY

# Encrypt into a temp file next to the vault, then replace it: a failure at any
# step leaves the old vault untouched.
tmp="$(mktemp "$(dirname "$vault")/.vault.XXXXXX")"
trap 'rm -f "$tmp"' EXIT
plaintext | py merge | uv run --quiet ansible-vault encrypt --output "$tmp" >/dev/null
mv "$tmp" "$vault"
trap - EXIT
echo "Updated $vault (encrypted). Values were not printed."
echo "Next: commit it, then make app service=kiwi (imports the new Garage keys)."
