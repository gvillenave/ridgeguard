#!/usr/bin/env bash
# Run only in the disposable SSH regression container.
set -euo pipefail
export TZ=UTC
export SSH_CONNECTION='127.0.0.1 50000 127.0.0.1 2222'

WORK=/probe/policy
CONFIG=/etc/ssh/sshd_config
DROPIN=/etc/ssh/sshd_config.d/00-regression.conf
KEYS=/root/.ssh/authorized_keys
SSHD_PID=""
mkdir -p "$WORK" /run/sshd /root/.ssh /etc/ssh/sshd_config.d
chmod 700 /root/.ssh
ssh-keygen -q -t ed25519 -N '' -f "$WORK/ed25519"
ssh-keygen -q -t rsa -b 2048 -N '' -f "$WORK/rsa2048"
ssh-keygen -q -t rsa -b 3072 -N '' -f "$WORK/rsa3072"
usermod -p '!' root
chage -d "$(date -u +%F)" -E -1 -M 99999 root

stop_sshd() {
    if [[ -n "$SSHD_PID" ]]; then
        kill "$SSHD_PID" 2>/dev/null || true
        wait "$SSHD_PID" 2>/dev/null || true
        SSHD_PID=""
    fi
}
trap stop_sshd EXIT

reset_case() {
    stop_sshd
    : > "$DROPIN"
    cp "$WORK/ed25519.pub" "$KEYS"
    chmod 600 "$KEYS"
    cat > "$CONFIG" <<'EOF'
Port 2222
ListenAddress 127.0.0.1
Include /etc/ssh/sshd_config.d/*.conf
UsePAM yes
UseDNS no
PubkeyAuthentication yes
PermitRootLogin yes
PasswordAuthentication yes
KbdInteractiveAuthentication no
AuthorizedKeysFile .ssh/authorized_keys
PerSourcePenalties no
EOF
}

start_sshd() {
    /usr/sbin/sshd -t
    : > "$WORK/server.log"
    /usr/sbin/sshd -D -e -f "$CONFIG" -o LogLevel=DEBUG1 \
        > "$WORK/server.log" 2>&1 &
    SSHD_PID=$!
    local attempt
    for ((attempt = 0; attempt < 100; attempt++)); do
        if grep -q 'Server listening on 127.0.0.1 port 2222' "$WORK/server.log"; then
            return 0
        fi
        if ! kill -0 "$SSHD_PID" 2>/dev/null; then
            cat "$WORK/server.log"
            return 1
        fi
        sleep 0.05
    done
    echo "FAIL: policy test daemon did not become ready" >&2
    return 1
}

login() {
    local key="$1" expected="$2" result=0
    ssh -F /dev/null -p 2222 -i "$key" \
        -o BatchMode=yes -o IdentitiesOnly=yes -o IdentityAgent=none \
        -o ControlMaster=no -o ControlPath=none \
        -o PreferredAuthentications=publickey \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o LogLevel=ERROR -o ConnectTimeout=5 root@127.0.0.1 id -u \
        > "$WORK/client.out" 2> "$WORK/client.err" || result=$?
    if [[ "$result" != "$expected" ]]; then
        cat "$WORK/client.out" "$WORK/client.err" "$WORK/server.log"
        echo "FAIL: policy test SSH exit=$result; expected $expected" >&2
        return 1
    fi
    if [[ "$expected" == 0 ]]; then
        grep -qx 0 "$WORK/client.out"
    elif [[ "$expected" == 255 ]]; then
        # Negative fixtures retain password access before hardening. Require
        # authentication rejection, not a network or daemon failure.
        grep -q 'Permission denied' "$WORK/client.err"
    fi
}

reject_hardening() {
    local label="$1" timezone="${2:-UTC}"
    # Each negative case starts from valid configuration and known account
    # dates. An unrelated syntax or account error must not satisfy this test.
    /usr/sbin/sshd -t
    cp "$CONFIG" "$WORK/config.expected"
    cp "$DROPIN" "$WORK/dropin.expected"
    cp "$KEYS" "$WORK/keys.expected"
    cp /etc/shadow "$WORK/shadow.expected"
    if TZ="$timezone" bash /probe/modules/03-ssh-hardening.sh \
        > "$WORK/guard.log" 2>&1; then
        echo "FAIL: $label passed hardening" >&2
        exit 1
    fi
    cmp "$WORK/config.expected" "$CONFIG"
    cmp "$WORK/dropin.expected" "$DROPIN"
    cmp "$WORK/keys.expected" "$KEYS"
    cmp "$WORK/shadow.expected" /etc/shadow
    echo "PASS: $label blocks hardening without policy or credential changes."
}

accept_rsa_alternative() {
    local label="$1"
    cat "$WORK/rsa3072.pub" >> "$KEYS"
    bash /probe/modules/03-ssh-hardening.sh
    start_sshd
    login "$WORK/rsa3072" 0
    stop_sshd
    echo "PASS: $label accepts a compatible alternative key."
}

reset_case
bash /probe/modules/03-ssh-hardening.sh
start_sshd
login "$WORK/ed25519" 0
stop_sshd
echo "PASS: valid policy control permits fresh root login."

reset_case
printf '\nPubkeyAcceptedAlgorithms rsa-sha2-512,rsa-sha2-256\n' >> "$CONFIG"
start_sshd
login "$WORK/ed25519" 255
stop_sshd
reject_hardening 'Excluded key algorithm'
accept_rsa_alternative 'Algorithm policy'

reset_case
cp "$WORK/rsa2048.pub" "$KEYS"
printf '\nMatch User root\n    RequiredRSASize 3072\n' >> "$CONFIG"
start_sshd
login "$WORK/rsa2048" 255
stop_sshd
reject_hardening 'Undersized RSA key'
accept_rsa_alternative 'RSA size policy'

for format in plain krl; do
    reset_case
    revoked="$WORK/revoked-$format"
    if [[ "$format" == plain ]]; then
        cp "$WORK/ed25519.pub" "$revoked"
    else
        ssh-keygen -q -k -f "$revoked" "$WORK/ed25519.pub"
    fi
    printf '\nRevokedKeys %s\n' "$revoked" >> "$CONFIG"
    start_sshd
    login "$WORK/ed25519" 255
    stop_sshd
    reject_hardening "Revoked key ($format)"
    accept_rsa_alternative "Revocation policy ($format)"
done

reset_case
{
    printf 'expiry-time="20990101Z" '
    cat "$WORK/rsa3072.pub"
} > "$KEYS"
printf '\nRevokedKeys %s\n' "$WORK/revoked-krl" >> "$CONFIG"
bash /probe/modules/03-ssh-hardening.sh
start_sshd
login "$WORK/rsa3072" 0
stop_sshd
echo "PASS: KRL validation preserves valid key authorization options."

reset_case
{
    printf 'command="false" '
    cat "$WORK/ed25519.pub"
    cat "$WORK/ed25519.pub"
} > "$KEYS"
start_sshd
login "$WORK/ed25519" 1
stop_sshd
reject_hardening 'Duplicate key with an earlier forced command'

reset_case
sed -i 's/^UseDNS no$/UseDNS yes/' "$CONFIG"
printf '\nMatch Host localhost\n    AuthorizedKeysFile none\n' >> "$CONFIG"
start_sshd
login "$WORK/ed25519" 255
stop_sshd
reject_hardening 'Resolved client hostname restriction'

reset_case
read -r key_type key_blob key_comment < "$WORK/ed25519.pub"
printf '%s \000%s %s\n' "$key_type" "$key_blob" "$key_comment" > "$KEYS"
if ssh-keygen -l -f "$KEYS" >/dev/null 2>&1; then
    echo "FAIL: binary key fixture unexpectedly validates" >&2
    exit 1
fi
start_sshd
login "$WORK/ed25519" 255
stop_sshd
reject_hardening 'Embedded NUL in the original key file'

reset_case
{
    printf 'expiry-time="%s" ' "$(date -u -d '6 hours ago' +%Y%m%d%H%M%S)"
    cat "$WORK/ed25519.pub"
} > "$KEYS"
start_sshd
login "$WORK/ed25519" 255
stop_sshd
reject_hardening 'Unsuffixed expiry with a different caller timezone' Etc/GMT+12

reset_case
printf '\nForceCommand /bin/false\n' >> "$CONFIG"
start_sshd
login "$WORK/ed25519" 1
stop_sshd
reject_hardening 'Server-side forced command'

reset_case
{
    printf 'expiry-time="%s" ' "$(date -u -d tomorrow +%Y%m%d%H%M%SZ)"
    cat "$WORK/ed25519.pub"
} > "$KEYS"
bash /probe/modules/03-ssh-hardening.sh
start_sshd
login "$WORK/ed25519" 0
stop_sshd
echo "PASS: explicit UTC expiry permits fresh root login."
