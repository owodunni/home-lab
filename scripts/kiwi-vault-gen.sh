#!/usr/bin/env bash
#
# kiwi-vault-gen.sh — print every secret for group_vars/kiwi/vault.yml as
# ready-to-vault YAML (stdout only; writes nothing). Reuses garage-keygen.sh
# for the two Garage key pairs (kiwi-inbox, kiwi-thumbs).
#
# Usage:
#   scripts/kiwi-vault-gen.sh            # review output
#   scripts/kiwi-vault-gen.sh | uv run ansible-vault encrypt --output group_vars/kiwi/vault.yml
#     (stdin has no path, so pass --output)
set -euo pipefail
here="$(dirname "$0")"

echo "---"
"$here/garage-keygen.sh" vault_kiwi_inbox_s3 | grep -v '^#'
"$here/garage-keygen.sh" vault_kiwi_thumbs_s3 | grep -v '^#'
