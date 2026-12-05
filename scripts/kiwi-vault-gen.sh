#!/usr/bin/env bash
#
# kiwi-vault-gen.sh — print the generated Kiwi V2 secrets as ready-to-vault
# YAML (stdout only; writes nothing). Reuses garage-keygen.sh for the Garage
# key pairs.
#
# group_vars/kiwi/vault.yml already holds the MVP keys (vault_kiwi_inbox_s3_*,
# vault_kiwi_thumbs_s3_*): ADD these lines to it, do not replace it:
#   scripts/kiwi-vault-gen.sh > /tmp/kiwi-v2.yml   # review
#   uv run ansible-vault edit group_vars/kiwi/vault.yml   # paste, then shred the tmp file
#
# NOT generated (add by hand):
#   vault_kiwi_wireguard_private_key — [Interface] PrivateKey of a ProtonVPN
#     WireGuard config (account.proton.me -> VPN -> WireGuard).
set -euo pipefail
here="$(dirname "$0")"

pw() { openssl rand -hex 32; }

echo "# --- Kiwi V2 (generated $(date -I)) ---"
echo "vault_kiwi_postgres_password: \"$(pw)\""
echo "vault_kiwi_crawler_db_password: \"$(pw)\""
echo "vault_kiwi_indexer_db_password: \"$(pw)\""
echo "vault_kiwi_indexer_gpu_db_password: \"$(pw)\""
echo "vault_kiwi_crawler_token: \"$(pw)\""
echo "vault_kiwi_web_token: \"$(pw)\""
# Losing it makes every Postgres backup snapshot unrecoverable.
echo "vault_kiwi_restic_password: \"$(openssl rand -base64 32)\""
"$here/garage-keygen.sh" vault_kiwi_crawler_s3 | grep -v '^#'
"$here/garage-keygen.sh" vault_kiwi_indexer_s3 | grep -v '^#'
"$here/garage-keygen.sh" vault_kiwi_gpu_s3 | grep -v '^#'
"$here/garage-keygen.sh" vault_kiwi_backup_s3 | grep -v '^#'
echo 'vault_kiwi_wireguard_private_key: "CHANGEME"  # ProtonVPN, by hand'
