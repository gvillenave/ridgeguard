#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/common.sh"
source "$SCRIPT_DIR/../lib/ssh.sh"

require_root

AUTH_KEYS="/root/.ssh/authorized_keys"

# Reject symlinks and special files before any repair.
if [[ -L /root || -L /root/.ssh || -L "$AUTH_KEYS" ]] ||
   [[ -e /root/.ssh && ! -d /root/.ssh ]] ||
   [[ -e "$AUTH_KEYS" && ! -f "$AUTH_KEYS" ]]; then
    error "Unsafe root SSH path; no files changed"
    exit 1
fi
if [[ -f "$AUTH_KEYS" && "$(stat -c '%h' "$AUTH_KEYS")" != 1 ]]; then
    error "Root authorized_keys has multiple hard links; no files changed"
    exit 1
fi
ssh_safe_root_path /root
mkdir -p /root/.ssh
chown 0:0 /root/.ssh
chmod 700 /root/.ssh
if [[ -s "$AUTH_KEYS" ]]; then
    ssh_validate_key_file "$AUTH_KEYS"
    chown 0:0 "$AUTH_KEYS"
    chmod 600 "$AUTH_KEYS"
    ssh_validate_root_keys
    success "Existing root public keys are valid"
    exit 0
fi

info "No SSH public key found for root"
echo "Paste public keys. End with an empty line:" >&2
KEY_TEMP="$(mktemp /root/.ssh/.authorized_keys.XXXXXX)"
trap 'rm -f "$KEY_TEMP"' EXIT
chmod 600 "$KEY_TEMP"
while IFS= read -r SSH_KEY < /dev/tty; do
    [[ -n "$SSH_KEY" ]] || break
    printf '%s\n' "$SSH_KEY" >> "$KEY_TEMP"
done
ssh_validate_key_file "$KEY_TEMP"
chown 0:0 "$KEY_TEMP"
mv -f "$KEY_TEMP" "$AUTH_KEYS"
chmod 600 "$AUTH_KEYS"
ssh_validate_root_keys
success "SSH public key installed to $AUTH_KEYS"
