#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/common.sh"
source "$SCRIPT_DIR/../lib/ssh.sh"

require_root
ssh_check_root_access --pending-hardening

SSHD_CONFIG="/etc/ssh/sshd_config"

info "Hardening SSH configuration..."

FILES=("$SSHD_CONFIG")
BACKUPS=()
for dropin in /etc/ssh/sshd_config.d/*.conf; do
    [[ -f "$dropin" ]] && FILES+=("$dropin")
done

# Refuse include paths that this module cannot safely reconcile.
for file in "${FILES[@]}"; do
    if ! awk -v main="$SSHD_CONFIG" -v file="$file" '
        {
            line = $0
            sub(/#.*/, "", line)
            gsub(/=/, " ", line)
            gsub(/["\047]/, "", line)
            sub(/^[[:space:]]+/, "", line)
            sub(/[[:space:]]+$/, "", line)
            count = split(line, fields, /[[:space:]]+/)
            if (tolower(fields[1]) == "include" &&
                (file != main || count != 2 || fields[2] != "/etc/ssh/sshd_config.d/*.conf")) {
                exit 1
            }
        }
    ' "$file"; then
        error "Unsupported SSH Include in $file; no configuration changed"
        error "Use only Include /etc/ssh/sshd_config.d/*.conf in $SSHD_CONFIG"
        exit 1
    fi
done

WORK_DIR="$(mktemp -d)"
WRITES_STARTED=0
COMMITTED=0
cleanup() {
    local status=$?
    trap - EXIT
    if [[ "$WRITES_STARTED" == 1 && "$COMMITTED" == 0 ]]; then
        for index in "${!FILES[@]}"; do
            if cp "${BACKUPS[$index]}" "${FILES[$index]}"; then
                warn "Restored ${FILES[$index]}"
            else
                error "Restore failed: copy ${BACKUPS[$index]} to ${FILES[$index]}"
                status=1
            fi
        done
    fi
    for index in "${!FILES[@]}"; do
        rm -f "$WORK_DIR/$index"
    done
    rmdir "$WORK_DIR"
    exit "$status"
}
trap cleanup EXIT

# Put global policy before Include and Match. Remove conflicting directives,
# including Match overrides and the legacy keyboard-interactive alias.
for index in "${!FILES[@]}"; do
    file="${FILES[$index]}"
    backup="$(mktemp "${file}.bak.$(date +%Y%m%d-%H%M%S).XXXXXX")"
    cp "$file" "$backup"
    info "Backed up $file -> $backup"
    BACKUPS+=("$backup")
    temporary="$WORK_DIR/$index"
    : > "$temporary"
    if [[ "$file" == "$SSHD_CONFIG" ]]; then
        cat > "$temporary" <<'EOF'
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
UsePAM yes
PermitRootLogin prohibit-password
EOF
    fi
    awk '
        {
            line = $0
            sub(/^[[:space:]]+/, "", line)
            split(line, fields, /[[:space:]=]+/)
            if (tolower(fields[1]) !~ /^(passwordauthentication|kbdinteractiveauthentication|challengeresponseauthentication|pubkeyauthentication|usepam|permitrootlogin)$/) {
                print
            }
        }
    ' "$file" >> "$temporary"
done
WRITES_STARTED=1
for index in "${!FILES[@]}"; do
    cat "$WORK_DIR/$index" > "${FILES[$index]}"
done

# Ensure privilege separation directory exists (required by sshd -t)
mkdir -p /run/sshd

# Validate configuration
info "Validating sshd configuration..."
valid=1
if ! sshd -t 2>&1; then
    valid=0
else
    # Check the root policy for the current SSH connection, if one exists.
    context="user=root,host=localhost,addr=127.0.0.1"
    if [[ -n "${SSH_CONNECTION:-}" ]]; then
        read -r client_addr _ server_addr server_port <<< "$SSH_CONNECTION"
        context="user=root,host=$client_addr,addr=$client_addr,laddr=$server_addr,lport=$server_port"
    fi
    if effective="$(sshd -T -C "$context" 2>&1)"; then
        for option in "passwordauthentication no" "kbdinteractiveauthentication no" \
                      "pubkeyauthentication yes" "usepam yes"; do
            if ! grep -qx "$option" <<< "$effective"; then
                error "Effective root SSH policy does not contain: $option"
                valid=0
            fi
        done
        if ! grep -qxE 'permitrootlogin (prohibit-password|without-password)' <<< "$effective"; then
            error "Effective root SSH policy does not require key-only root login"
            valid=0
        fi
    else
        error "$effective"
        valid=0
    fi
fi
if [[ "$valid" == 1 ]]; then
    if ! ssh_check_root_access; then
        error "Root SSH access preflight failed after hardening"
        exit 1
    fi
    COMMITTED=1
    success "SSH hardening applied (sshd will be restarted later)"
else
    error "sshd configuration validation failed! Restoring backup..."
    exit 1
fi
