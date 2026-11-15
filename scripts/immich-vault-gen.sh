#!/usr/bin/env bash
#
# immich-vault-gen.sh — print every generatable secret for
# group_vars/immich/vault.yml as ready-to-vault YAML (stdout only; writes
# nothing). Reuses garage-keygen.sh for the two Garage key pairs.
#
# Usage:
#   scripts/immich-vault-gen.sh            # review output
#   scripts/immich-vault-gen.sh | ansible-vault encrypt --output group_vars/immich/vault.yml
#     (stdin has no path, so pass --output; or paste into `ansible-vault create`)
#
# NOT generated: vault_immich_oauth_client_id/_secret — Authentik mints those
# when you create the Immich provider (see the authentik-app skill); fill in
# the two placeholders below afterwards.
set -euo pipefail
here="$(dirname "$0")"

echo "---"
# Postgres password: docs require only A-Za-z0-9 (compose/.env parsing).
echo "vault_immich_db_password: \"$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 32)\""
# restic repo password, shared by both Garage repos. LOSING IT = LOSING ALL
# SNAPSHOTS — keep a copy in your password manager.
echo "vault_immich_restic_password: \"$(openssl rand -base64 32)\""
"$here/garage-keygen.sh" vault_immich_db_backup_s3 | grep -v '^#'
"$here/garage-keygen.sh" vault_immich_data_backup_s3 | grep -v '^#'
echo 'vault_immich_oauth_client_id: "CHANGEME-from-authentik"'
echo 'vault_immich_oauth_client_secret: "CHANGEME-from-authentik"'
