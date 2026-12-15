#!/usr/bin/env bash
# Run only inside the disposable regression container.
set -euo pipefail
export SSH_CONNECTION='127.0.0.1 50000 127.0.0.1 2222'

# shellcheck source=/dev/null
source /probe/lib/common.sh

SSHD_PID=""
CONFIG=/etc/ssh/sshd_config
DROPIN=/etc/ssh/sshd_config.d/00-regression.conf
LOG=/probe/sshd.log
KEY=/probe/id_ed25519
WRONG_KEY=/probe/wrong_ed25519
PORT=2222

stop_sshd() {
    if [[ -n "$SSHD_PID" ]]; then
        kill "$SSHD_PID" 2>/dev/null || true
        wait "$SSHD_PID" 2>/dev/null || true
        SSHD_PID=""
    fi
}
trap stop_sshd EXIT

start_sshd() {
    : > "$LOG"
    /usr/sbin/sshd -D -e -f "$CONFIG" \
        -o ListenAddress=127.0.0.1 -p "$PORT" -o LogLevel=DEBUG2 \
        > "$LOG" 2>&1 &
    SSHD_PID=$!
    local attempt
    for ((attempt = 0; attempt < 100; attempt++)); do
        if grep -q 'Server listening on 127.0.0.1' "$LOG"; then
            return
        fi
        if ! kill -0 "$SSHD_PID" 2>/dev/null; then
            cat "$LOG"
            return 1
        fi
        sleep 0.05
    done
    echo "FAIL: sshd did not become ready" >&2
    return 1
}

effective_config() {
    /usr/sbin/sshd -T -f "$CONFIG" \
        -o ListenAddress=127.0.0.1 -p "$PORT" -o LogLevel=ERROR \
        -C "user=${1:-root},host=localhost,addr=127.0.0.1" \
        | grep -E '^(usepam|permitrootlogin|pubkeyauthentication|passwordauthentication|kbdinteractiveauthentication|listenaddress|port|authenticationmethods) '
}

assert_effective_config() {
    local config
    config="$(effective_config "${1:-root}")"
    echo "$config"
    grep -qx 'usepam yes' <<< "$config"
    grep -qx 'passwordauthentication no' <<< "$config"
    grep -qx 'kbdinteractiveauthentication no' <<< "$config"
    grep -qx 'pubkeyauthentication yes' <<< "$config"
    # OpenSSH versions can print either equivalent name.
    grep -Eq '^permitrootlogin (prohibit-password|without-password)$' <<< "$config"
}

ssh_client() {
    ssh -F /dev/null -p "$PORT" \
        -o IdentityAgent=none -o IdentitiesOnly=yes \
        -o ControlMaster=no -o ControlPath=none -o ControlPersist=no \
        -o BatchMode=yes \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o GlobalKnownHostsFile=/dev/null -o ConnectTimeout=5 \
        "$@" root@127.0.0.1 \
        'printf "SSH_LOGIN_OK uid="; id -u' \
        > /probe/client.out 2> /probe/client.err
}

login() {
    local label="$1" result=0
    ssh_client -i "$KEY" -o LogLevel=ERROR \
        -o PreferredAuthentications=publickey \
        -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no \
        || result=$?
    echo "$label: client exit=$result (expected 0)"
    cat /probe/client.out /probe/client.err
    if [[ "$result" != 0 ]]; then
        cat "$LOG"
        echo "FAIL: authorized root key did not log in" >&2
        return 1
    fi
    grep -qx 'SSH_LOGIN_OK uid=0' /probe/client.out
}

reject_login() {
    local method="$1" key="$2" result=0
    ssh_client -i "$key" -vv \
        -o PreferredAuthentications="$method" \
        -o PasswordAuthentication=yes -o KbdInteractiveAuthentication=yes \
        || result=$?
    echo "$method negative test: client exit=$result (expected 255)"
    if [[ "$result" != 255 || -s /probe/client.out ]]; then
        cat /probe/client.out /probe/client.err
        echo "FAIL: unexpected negative-test result" >&2
        return 1
    fi
    grep -q 'Permission denied (publickey)' /probe/client.err
    # Check the server's real SSH_MSG_USERAUTH_FAILURE method list.
    # BatchMode avoids prompts; it does not alter the server's method list.
    grep 'debug1: Authentications that can continue:' /probe/client.err \
        > /probe/offered-methods.out
    cat /probe/offered-methods.out
    if grep -Ev $'^debug1: Authentications that can continue: publickey\r?$' \
        /probe/offered-methods.out; then
        echo "FAIL: server offered a method other than publickey" >&2
        return 1
    fi
    if [[ "$method" == publickey ]]; then
        # Prove that the client submitted the unauthorized key.
        grep -q 'debug1: Offering public key:' /probe/client.err
    fi
}

echo "REGRESSION: locked roots retain key-only access after module 03."
echo "A daemon restart models config activation; this is NOT a real reboot."
grep '^PRETTY_NAME=' /etc/os-release
dpkg-query -W -f='${Package} ${Version}\n' openssh-server

mkdir -p /run/sshd /root/.ssh /etc/ssh/sshd_config.d
chmod 700 /root/.ssh
ssh-keygen -q -t ed25519 -N '' -f "$KEY"
ssh-keygen -q -t ed25519 -N '' -f "$WRONG_KEY"
cp "$KEY.pub" /root/.ssh/authorized_keys
chmod 600 /root/.ssh/authorized_keys
cp "$CONFIG" /probe/sshd_config.pristine

echo "=== validate existing root keys before SSH changes ==="
cp /root/.ssh/authorized_keys /probe/authorized_keys.expected
chmod 666 /root/.ssh/authorized_keys
bash /probe/modules/02-ssh-key-setup.sh
[[ "$(stat -c %a /root/.ssh/authorized_keys)" == 600 ]]
cmp /probe/authorized_keys.expected /root/.ssh/authorized_keys
printf 'ssh-ed25519 this-is-not-base64\n' > /root/.ssh/authorized_keys
if bash /probe/modules/02-ssh-key-setup.sh; then
    echo "FAIL: invalid existing key passed module 02" >&2
    exit 1
fi
cp /probe/authorized_keys.expected /root/.ssh/authorized_keys
long_host="$(printf '%01025d' 0)"
for option in unknown-option 'expiry-time="20000101Z"' 'command="false"' \
    "permitopen=\"$long_host:22\""; do
    {
        printf '%s ' "$option"
        cat /probe/authorized_keys.expected
    } > /root/.ssh/authorized_keys
    cp /root/.ssh/authorized_keys /probe/authorized_keys.blocked
    if bash /probe/modules/02-ssh-key-setup.sh; then
        echo "FAIL: unusable authorization options passed module 02" >&2
        exit 1
    fi
    cmp /probe/authorized_keys.blocked /root/.ssh/authorized_keys
done
{
    printf 'expiry-time="20000101Z" '
    cat "$WRONG_KEY.pub"
    cat /probe/authorized_keys.expected
} > /root/.ssh/authorized_keys
cp /root/.ssh/authorized_keys /probe/authorized_keys.mixed
bash /probe/modules/02-ssh-key-setup.sh
cmp /probe/authorized_keys.mixed /root/.ssh/authorized_keys
cp /probe/authorized_keys.expected /root/.ssh/authorized_keys
echo "PASS: module 02 repairs permissions and rejects malformed keys."

for marker in '!' '!!' '*'; do
    echo "=== root shadow marker '$marker' ==="
    usermod -p "$marker" root
    cp /etc/shadow /probe/shadow.expected
    : > "$DROPIN"
    cp /probe/sshd_config.pristine "$CONFIG"
    set_sshd_option PasswordAuthentication no "$CONFIG"
    set_sshd_option KbdInteractiveAuthentication no "$CONFIG"
    set_sshd_option PubkeyAuthentication yes "$CONFIG"
    set_sshd_option PermitRootLogin yes "$CONFIG"
    set_sshd_option UsePAM yes "$CONFIG"
    /usr/sbin/sshd -t -f "$CONFIG"
    echo "Control effective config:"
    effective_config
    start_sshd
    login "UsePAM=yes control, fresh key-only login"

    # The daemon keeps the control configuration until its explicit restart.
    # Include has first-value precedence; Match can override global options.
    cat > "$DROPIN" <<'EOF'
passwordauthentication yes
kbdinteractiveauthentication yes
ChallengeResponseAuthentication yes
pubkeyauthentication no
usepam no
permitrootlogin no
X11Forwarding no
EOF
    cat > "$CONFIG" <<'EOF'
Include /etc/ssh/sshd_config.d/*.conf
passwordauthentication yes
kbdinteractiveauthentication yes
challengeresponseauthentication yes
pubkeyauthentication no
usepam no
permitrootlogin yes
Match User root
    passwordauthentication yes
    KbdInteractiveAuthentication yes
    ChallengeResponseAuthentication yes
    pubkeyauthentication no
    permitrootlogin yes
    AllowTcpForwarding no
Match User regression
    passwordauthentication=yes
    kbdinteractiveauthentication=yes
    ChallengeResponseAuthentication=yes
    pubkeyauthentication=no
EOF
    /usr/sbin/sshd -t -f "$CONFIG"
    bash /probe/modules/03-ssh-hardening.sh
    cmp /probe/shadow.expected /etc/shadow
    echo "Module 03 effective config (not yet active in daemon):"
    assert_effective_config
    echo "Nonroot effective policy after key=value Match override removal:"
    assert_effective_config regression
    if grep -Ei '^[[:space:]]*challengeresponseauthentication[[:space:]=]' \
        "$CONFIG" "$DROPIN"; then
        echo "FAIL: legacy keyboard-interactive directive remains" >&2
        exit 1
    fi
    grep -qx 'X11Forwarding no' "$DROPIN"
    grep -qx 'Match User root' "$CONFIG"
    grep -qx '    AllowTcpForwarding no' "$CONFIG"
    cp "$CONFIG" /probe/sshd_config.expected
    cp "$DROPIN" /probe/dropin.expected
    bash /probe/modules/03-ssh-hardening.sh
    cmp /probe/sshd_config.expected "$CONFIG"
    cmp /probe/dropin.expected "$DROPIN"
    cmp /probe/shadow.expected /etc/shadow
    echo "PASS: rerun preserves configuration bytes and shadow contents."

    stop_sshd
    start_sshd
    echo "Module 03 effective config after daemon restart:"
    assert_effective_config
    assert_effective_config regression
    login "After module 03 and daemon restart, fresh key-only login"
    reject_login publickey "$WRONG_KEY"
    reject_login password "$KEY"
    reject_login keyboard-interactive "$KEY"
    stop_sshd
done

echo "=== unsupported custom Include rejects without any edits ==="
printf 'PasswordAuthentication yes\n' > /probe/custom-sshd.conf
printf '\nInclude /probe/custom-sshd.conf\n' >> "$CONFIG"
cp "$CONFIG" /probe/include-main.expected
cp "$DROPIN" /probe/include-dropin.expected
cp /probe/custom-sshd.conf /probe/include-custom.expected
result=0
bash /probe/modules/03-ssh-hardening.sh > /probe/include.out 2>&1 || result=$?
cat /probe/include.out
[[ "$result" == 1 ]]
grep -q 'Unsupported SSH Include' /probe/include.out
cmp /probe/include-main.expected "$CONFIG"
cmp /probe/include-dropin.expected "$DROPIN"
cmp /probe/include-custom.expected /probe/custom-sshd.conf
cmp /probe/shadow.expected /etc/shadow
echo "PASS: custom Include rejection preserves all files and shadow."

echo "=== second-file write failure restores all files ==="
# Use distinct, insecure originals so rollback must undo the first write too.
cat > "$CONFIG" <<'EOF'
Include /etc/ssh/sshd_config.d/*.conf
UsePAM no
PasswordAuthentication yes
EOF
cat > "$DROPIN" <<'EOF'
PubkeyAuthentication no
KbdInteractiveAuthentication yes
EOF
cp "$CONFIG" /probe/failure-main.expected
cp "$DROPIN" /probe/failure-dropin.expected
mkdir -p /probe/write-failure-bin
cat > /probe/write-failure-bin/cat <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$#" == 1 && "$1" == */1 ]]; then
    # Prove that the first file changed before the second write fails.
    grep -qx 'UsePAM yes' /etc/ssh/sshd_config
    if cmp -s /probe/failure-main.expected /etc/ssh/sshd_config; then
        exit 98
    fi
    printf 'second staged write failed\n' > /probe/write-failure.reached
    exit 73
fi
exec /usr/bin/cat "$@"
EOF
chmod +x /probe/write-failure-bin/cat
result=0
PATH="/probe/write-failure-bin:$PATH" bash /probe/modules/03-ssh-hardening.sh \
    > /probe/write-failure.out 2>&1 || result=$?
cat /probe/write-failure.out
[[ "$result" == 73 ]]
grep -qx 'second staged write failed' /probe/write-failure.reached
cmp /probe/failure-main.expected "$CONFIG"
cmp /probe/failure-dropin.expected "$DROPIN"
cmp /probe/shadow.expected /etc/shadow
echo "PASS: failed second write restores the changed main and truncated dropin."

echo "=== effective-config command failure restores all files ==="
mkdir -p /probe/effective-failure-bin
cat > /probe/effective-failure-bin/sshd <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == -T ]]; then
    printf 'effective config failure reached\n' > /probe/effective-failure.reached
    exit 74
fi
exec /usr/sbin/sshd "$@"
EOF
chmod +x /probe/effective-failure-bin/sshd
result=0
PATH="/probe/effective-failure-bin:$PATH" bash /probe/modules/03-ssh-hardening.sh \
    > /probe/effective-failure.out 2>&1 || result=$?
cat /probe/effective-failure.out
[[ "$result" == 1 ]]
grep -qx 'effective config failure reached' /probe/effective-failure.reached
cmp /probe/failure-main.expected "$CONFIG"
cmp /probe/failure-dropin.expected "$DROPIN"
cmp /probe/shadow.expected /etc/shadow
echo "PASS: effective-config failure restores both files and preserves shadow."

echo "=== invalid configuration restores main and dropin files ==="
printf '\nInvalidRegressionMain yes\n' >> "$CONFIG"
printf '\nInvalidRegressionDropin yes\n' >> "$DROPIN"
cp "$CONFIG" /probe/sshd_config.invalid
cp "$DROPIN" /probe/dropin.invalid
result=0
bash /probe/modules/03-ssh-hardening.sh || result=$?
if [[ "$result" != 1 ]]; then
    echo "FAIL: invalid configuration did not reject module 03" >&2
    exit 1
fi
cmp /probe/sshd_config.invalid "$CONFIG"
cmp /probe/dropin.invalid "$DROPIN"
cmp /probe/shadow.expected /etc/shadow
echo "PASS: failed validation restores both files and leaves shadow unchanged."

echo "=== account restrictions block hardening without configuration changes ==="
# Remove invalid directives from the preceding rollback case. A syntax error
# must not make these account checks pass.
cp /probe/failure-main.expected "$CONFIG"
cp /probe/failure-dropin.expected "$DROPIN"
/usr/sbin/sshd -t
bash /probe/modules/03-ssh-hardening.sh
start_sshd
login "Unexpired account control before expiry tests"
stop_sshd
cp /etc/shadow /probe/shadow.unexpired
cp "$CONFIG" /probe/sshd_config.expiry
cp "$DROPIN" /probe/dropin.expiry
for restriction in account password; do
    cp /probe/shadow.unexpired /etc/shadow
    if [[ "$restriction" == account ]]; then
        chage -E 1 root
    else
        chage -d 0 root
    fi
    cp /etc/shadow /probe/shadow.restricted
    /usr/sbin/sshd -t
    if bash /probe/modules/03-ssh-hardening.sh > /probe/account-restriction.out 2>&1; then
        echo "FAIL: $restriction expiry passed root access preflight" >&2
        exit 1
    fi
    cat /probe/account-restriction.out
    grep -q 'Root account expiry or password-change policy blocks SSH access' /probe/account-restriction.out
    if grep -q 'Backed up' /probe/account-restriction.out; then
        echo "FAIL: account restriction check ran after configuration writes" >&2
        exit 1
    fi
    cmp /probe/sshd_config.expiry "$CONFIG"
    cmp /probe/dropin.expiry "$DROPIN"
    cmp /probe/shadow.restricted /etc/shadow
done
cp /probe/shadow.unexpired /etc/shadow
echo "PASS: expiry blockers stop hardening without changes."

echo "=== replacement listener restrictions block restart before unit changes ==="
: > "$DROPIN"
cat > "$CONFIG" <<'EOF'
Port 2222
UsePAM yes
PubkeyAuthentication yes
PermitRootLogin prohibit-password
PasswordAuthentication no
KbdInteractiveAuthentication no
AuthorizedKeysFile .ssh/authorized_keys
Match LocalPort 2222
    AllowUsers deploy
EOF
# Invoked by the child module through the exported function.
# shellcheck disable=SC2329
systemctl() {
    printf '%s\n' "$*" >> /probe/systemctl.called
    return 1
}
export -f systemctl
if SSH_CONNECTION='192.0.2.10 50000 192.0.2.20 22' \
    bash /probe/modules/10-ssh-restart.sh > /probe/replacement-policy.out 2>&1; then
    echo "FAIL: restart ignored replacement listener restrictions" >&2
    exit 1
fi
cat /probe/replacement-policy.out
grep -q 'SSH user/group restrictions need review' /probe/replacement-policy.out
[[ ! -e /probe/systemctl.called ]]
unset -f systemctl
echo "PASS: target listener policy blocks activation before any unit change."
echo "PASS: all locked roots accept authorized keys and reject other authentication."
