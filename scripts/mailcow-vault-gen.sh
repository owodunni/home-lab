#!/usr/bin/env bash
#
# mailcow-vault-gen.sh — print every generatable secret for
# group_vars/mailcow/vault.yml as ready-to-vault YAML (stdout only; writes
# nothing). Reuses garage-keygen.sh for the two Garage key pairs.
# Formats/constraints: docs/mailcow.md "Secrets to generate".
#
# Usage:
#   scripts/mailcow-vault-gen.sh            # review output
#   scripts/mailcow-vault-gen.sh | ansible-vault encrypt --output group_vars/mailcow/vault.yml
#     (stdin has no path, so pass --output; or paste into `ansible-vault create`)
#
# WARNING: --output OVERWRITES an existing vault.yml. If one already exists,
# `ansible-vault view` it first and only fill in what is missing.
#
# vault_mailcow_oidc_client_id/_secret are generated here and then SET (pasted)
# on both the Authentik provider and mailcow's Identity Provider form.
set -euo pipefail
here="$(dirname "$0")"

# alnum N: N random A-Za-z0-9 chars (mailcow.conf/compose ${VAR} safe).
alnum() { openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c "$1"; }

echo "---"
echo "vault_mailcow_dbpass: \"$(alnum 28)\""
echo "vault_mailcow_dbroot: \"$(alnum 28)\""
echo "vault_mailcow_redispass: \"$(alnum 28)\""
# Exactly 16 chars — hard mailcow requirement.
echo "vault_mailcow_sogo_url_encryption_key: \"$(alnum 16)\""
echo "vault_mailcow_api_key: \"$(openssl rand -hex 16)\""
echo "vault_mailcow_oidc_client_id: \"$(openssl rand -hex 20)\""
echo "vault_mailcow_oidc_client_secret: \"$(openssl rand -base64 48 | tr -d '\n')\""
# restic repo password, shared by both Garage repos. LOSING IT = LOSING ALL
# SNAPSHOTS — keep a copy in your password manager.
echo "vault_mailcow_restic_password: \"$(openssl rand -base64 32)\""
"$here/garage-keygen.sh" vault_mailcow_backup_s3 | grep -v '^#'
"$here/garage-keygen.sh" vault_mailcow_volumes_backup_s3 | grep -v '^#'
