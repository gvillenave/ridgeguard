#!/usr/bin/env bash
# Run only in the disposable SSH regression container.
# Remote shell commands must expand variables in the SSH session, not here.
# shellcheck disable=SC2016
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
    ssh -F /dev/null -b "${3:-127.0.0.1}" -p 2222 -i "$key" \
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
env -u SSH_CONNECTION bash /probe/modules/03-ssh-hardening.sh
start_sshd
login "$WORK/ed25519" 0
stop_sshd
echo "PASS: unconditional console policy permits hardening and fresh root login."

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
{
    printf 'command="false" '
    cat "$WORK/ed25519.pub"
} > /root/.ssh/earlier
chmod 600 /root/.ssh/earlier
sed -i 's|^AuthorizedKeysFile .*|AuthorizedKeysFile .ssh/earlier .ssh/authorized_keys|' "$CONFIG"
start_sshd
login "$WORK/ed25519" 1
stop_sshd
reject_hardening 'Earlier AuthorizedKeysFile forces a command for the same key'
sed -i 's|^AuthorizedKeysFile .*|AuthorizedKeysFile .ssh/authorized_keys .ssh/earlier|' "$CONFIG"
bash /probe/modules/03-ssh-hardening.sh
start_sshd
login "$WORK/ed25519" 0
stop_sshd
echo "PASS: the validated first AuthorizedKeysFile retains general access."

reset_case
useradd -m sudo-probe
mkdir -p /home/sudo-probe/.ssh
cp "$WORK/ed25519.pub" /home/sudo-probe/.ssh/authorized_keys
chown -R sudo-probe:sudo-probe /home/sudo-probe/.ssh
chmod 700 /home/sudo-probe/.ssh
chmod 600 /home/sudo-probe/.ssh/authorized_keys
printf 'sudo-probe ALL=(ALL) NOPASSWD: ALL\n' > /etc/sudoers.d/probe
chmod 440 /etc/sudoers.d/probe
printf '\nMatch Address 127.0.0.2 User root\n    AuthorizedKeysFile none\n' >> "$CONFIG"
start_sshd
login "$WORK/ed25519" 255 127.0.0.2
cp "$CONFIG" "$WORK/sudo-main.expected"
cp "$DROPIN" "$WORK/sudo-dropin.expected"
cp "$KEYS" "$WORK/sudo-keys.expected"
cp /etc/shadow "$WORK/sudo-shadow.expected"
sudo_client() {
    ssh -F /dev/null -b 127.0.0.2 -p 2222 -i "$WORK/ed25519" \
        -o BatchMode=yes -o IdentitiesOnly=yes -o IdentityAgent=none \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o LogLevel=ERROR sudo-probe@127.0.0.1 "$@"
}
# Prove that ordinary sudo removes the real session context.
sudo_client 'test -n "$SSH_CONNECTION" && sudo -n sh -c '"'"'test -z "${SSH_CONNECTION:-}"'"'"
for command in \
    'sudo -n bash /probe/setup.sh --from 3 --no-docker --no-dokploy --no-lazydocker' \
    'sudo -n env SSH_CONNECTION="$SSH_CONNECTION" bash /probe/setup.sh --from 3 --no-docker --no-dokploy --no-lazydocker'; do
    result=0
    sudo_client "$command" > "$WORK/sudo-guard.log" 2>&1 || result=$?
    [[ "$result" == 1 ]]
    cmp "$WORK/sudo-main.expected" "$CONFIG"
    cmp "$WORK/sudo-dropin.expected" "$DROPIN"
    cmp "$WORK/sudo-keys.expected" "$KEYS"
    cmp "$WORK/sudo-shadow.expected" /etc/shadow
    if [[ "$command" == *'env SSH_CONNECTION='* ]]; then
        grep -q 'authorized_keys path first' "$WORK/sudo-guard.log"
    else
        grep -q 'Cannot prove SSH policy without client context' "$WORK/sudo-guard.log"
        if grep -q 'Backed up' "$WORK/sudo-guard.log"; then
            echo "FAIL: missing sudo context reached a configuration write" >&2
            exit 1
        fi
    fi
done
sudo_client 'sudo -n env SSH_CONNECTION="$SSH_CONNECTION" bash /probe/setup.sh --from 99 --no-docker --no-dokploy --no-lazydocker'
stop_sshd
echo "PASS: real sudo cannot bypass Match Address; explicit context reaches setup."

for suffix in '#saved' ' #suffix' '=saved' '=' "'"; do
    reset_case
    included="/etc/ssh/sshd_config.d/conditional.conf$suffix"
    printf 'Match Address 127.0.0.2\n    ForceCommand /bin/false\n    PasswordAuthentication yes\n    PermitRootLogin yes\n' > "$included"
    if [[ "$suffix" == ' '* || "$suffix" == "'" ]]; then
        printf '\nInclude "/etc/ssh/sshd_config.d/*.conf%s"\n' "$suffix" >> "$CONFIG"
    else
        printf '\nInclude /etc/ssh/sshd_config.d/*.conf%s\n' "$suffix" >> "$CONFIG"
    fi
    include_policy="$(/usr/sbin/sshd -T -C 'user=root,host=127.0.0.2,addr=127.0.0.2,laddr=127.0.0.1,lport=2222')"
    grep -qx 'forcecommand /bin/false' <<< "$include_policy"
    grep -qx 'passwordauthentication yes' <<< "$include_policy"
    grep -qx 'permitrootlogin yes' <<< "$include_policy"
    start_sshd
    login "$WORK/ed25519" 0
    login "$WORK/ed25519" 1 127.0.0.2
    stop_sshd
    cp "$included" "$WORK/included.expected"
    reject_hardening "Uncertain Include suffix $suffix with valid context"
    grep -q 'Unsupported SSH Include' "$WORK/guard.log"
    if grep -q 'Backed up' "$WORK/guard.log"; then
        echo "FAIL: uncertain Include reached a configuration write" >&2
        exit 1
    fi
    cmp "$WORK/included.expected" "$included"
    # sshd must still load the hidden Match after refusal.
    include_policy="$(/usr/sbin/sshd -T -C 'user=root,host=127.0.0.2,addr=127.0.0.2,laddr=127.0.0.1,lport=2222')"
    grep -qx 'passwordauthentication yes' <<< "$include_policy"
    grep -qx 'permitrootlogin yes' <<< "$include_policy"
    source /probe/lib/common.sh
    source /probe/lib/ssh.sh
    source /probe/lib/ssh-activation.sh
    (unset SSH_CONNECTION; reject_hardening "Uncertain Include suffix $suffix without context")
    grep -q 'Cannot prove SSH policy without client context' "$WORK/guard.log"
    result=0
    env -u SSH_CONNECTION bash /probe/setup.sh --from 3 \
        --no-docker --no-dokploy --no-lazydocker > "$WORK/guard.log" 2>&1 || result=$?
    [[ "$result" == 1 ]]
    grep -q 'Cannot prove SSH policy without client context' "$WORK/guard.log"
    cmp "$WORK/config.expected" "$CONFIG"
    cmp "$WORK/dropin.expected" "$DROPIN"
    cmp "$WORK/keys.expected" "$KEYS"
    cmp "$WORK/shadow.expected" /etc/shadow
    # Recovery must not drop a restriction that affects only another client.
    printf 'Match Address 127.0.0.2\n    DenyUsers root\n' > "$included"
    include_policy="$(/usr/sbin/sshd -T -C 'user=root,host=127.0.0.2,addr=127.0.0.2,laddr=127.0.0.1,lport=2222')"
    grep -qx 'denyusers root' <<< "$include_policy"
    start_sshd
    login "$WORK/ed25519" 0
    login "$WORK/ed25519" 255 127.0.0.2
    stop_sshd
    cp "$included" "$WORK/included.expected"
    if ssh_activation_copy_config "$CONFIG" > "$WORK/recovery-candidate"; then
        echo "FAIL: uncertain Include entered the recovery configuration" >&2
        exit 1
    fi
    systemctl() { touch "$WORK/unexpected-unit-action"; return 1; }
    if ssh_activation_prepare > "$WORK/recovery.log" 2>&1; then
        echo "FAIL: uncertain Include permitted activation" >&2
        exit 1
    fi
    grep -q 'SSH was not stopped' "$WORK/recovery.log"
    [[ ! -e "$WORK/unexpected-unit-action" ]]
    [[ ! -e /etc/ssh/ridgeguard-activation-recovery ]]
    cmp "$WORK/included.expected" "$included"
    cmp "$WORK/config.expected" "$CONFIG"
    rm "$included"
done
echo "PASS: sshd loads altered Include paths; hardening and recovery refuse them with valid context."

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
