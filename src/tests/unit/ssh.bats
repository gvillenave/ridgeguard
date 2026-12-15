#!/usr/bin/env bats

setup() {
    PROJECT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
    source "$PROJECT_DIR/lib/common.sh"
    source "$PROJECT_DIR/lib/ssh.sh"
    TEST_TMP="$(mktemp -d)"
    export TEST_TMP
    export SSH_CONNECTION='192.0.2.10 50000 192.0.2.20 22'
    CONFIG=$'port 22\nport 2222\nlistenaddress 0.0.0.0:22\nlistenaddress [::]:2222\nlistenaddress [::]:22'
    SOCKET_ACTIVE=0
    SOCKET_ENABLED=0
    SOCKET_INSTALLED=1
    SERVICE_ACTIVE=1
    SERVICE_INSTALLED=ssh.service
    LISTENS='[::]:22 (Stream) 0.0.0.0:2222 (Stream)'
    export CONFIG SOCKET_ACTIVE SOCKET_ENABLED SOCKET_INSTALLED SERVICE_INSTALLED SERVICE_ACTIVE LISTENS
    sshd() { printf '%s\nusedns no\n' "$CONFIG"; }
    systemctl() {
        printf '%s\n' "$*" >> "$TEST_TMP/systemctl"
        case "$1" in
            show)
                case "$*" in
                    *LoadState*)
                        if [[ "$2" == "$SERVICE_INSTALLED" ]] ||
                           [[ "$2" == ssh.socket && "$SOCKET_INSTALLED" == 1 ]]; then
                            echo loaded
                        else
                            echo not-found
                        fi ;;
                    *Listen*) printf '%s\n' "$LISTENS" ;;
                esac ;;
            is-active)
                if [[ "$*" == *ssh.socket* ]]; then
                    [[ "$SOCKET_ACTIVE" == 1 ]]
                else
                    [[ "$SERVICE_ACTIVE" == 1 ]]
                fi ;;
            is-enabled)
                [[ "$*" != *ssh.socket* || "$SOCKET_ENABLED" == 1 ]] ;;
            enable)
                if [[ "$2" == ssh.socket ]]; then SOCKET_ENABLED=1; fi ;;
            restart)
                if [[ "$2" == ssh.socket ]]; then
                    SOCKET_ACTIVE=1
                else
                    SERVICE_ACTIVE=1
                fi ;;
            stop)
                if [[ "$2" == ssh.socket ]]; then SOCKET_ACTIVE=0; fi
                # Ubuntu's service Requires=ssh.socket also stops the daemon.
                SERVICE_ACTIVE=0 ;;
            start)
                if [[ "$SOCKET_ENABLED" == 1 && "$SOCKET_ACTIVE" != 1 ]]; then
                    return 1
                fi
                SERVICE_ACTIVE=1 ;;
            *) return 0 ;;
        esac
    }
    export -f sshd systemctl
    # Production uses GNU date. Adapt only the test command on macOS.
    if ! command date -d '2030-01-02 00:00:00' +%s >/dev/null 2>&1; then
        date() {
            local utc=0
            if [[ "${1:-}" == -u ]]; then utc=1; shift; fi
            if [[ "${1:-}" == -d ]]; then
                if [[ "$utc" == 1 ]]; then
                    command date -u -j -f '%Y-%m-%d %H:%M:%S' "$2" "$3"
                else
                    command date -j -f '%Y-%m-%d %H:%M:%S' "$2" "$3"
                fi
            elif [[ "$utc" == 1 ]]; then
                command date -u "$@"
            else
                command date "$@"
            fi
        }
    fi
}

teardown() {
    rm -rf "$TEST_TMP"
}

@test "configured ports are numeric and unique" {
    run ssh_configured_ports
    [ "$status" -eq 0 ]
    [ "$output" = $'22\n2222' ]
}

@test "configured ports fail closed without listenaddress even with Port metadata" {
    CONFIG=$'port 22\npermitrootlogin yes'
    run ssh_configured_ports
    [ "$status" -ne 0 ]
}

@test "configured ports reject invalid and out of range values without partial stdout" {
    for value in 0 65536 invalid 22x; do
        CONFIG=$'port 22\nlistenaddress 0.0.0.0:22\nlistenaddress [::]:'"$value"
        run ssh_configured_ports
        [ "$status" -ne 0 ]
        [[ "$output" != *$'\n22' ]]
    done
}

@test "configured listener endpoints override Port metadata exactly" {
    CONFIG=$'port 22\nlistenaddress 0.0.0.0:2222\nlistenaddress [::]:2222'
    run ssh_configured_ports
    [ "$status" -eq 0 ]
    [ "$output" = 2222 ]
}

@test "configured listeners accept IPv4 IPv6 wildcard and scoped addresses" {
    CONFIG=$'port 22\nlistenaddress *:2200\nlistenaddress 192.0.2.1:2201\nlistenaddress [2001:db8::1]:2202\nlistenaddress [fe80::1%eth0]:2203\nlistenaddress [::ffff:192.0.2.1]:2204'
    run ssh_configured_ports
    [ "$status" -eq 0 ]
    [ "$output" = $'2200\n2201\n2202\n2203\n2204' ]
}

@test "configured listeners reject malformed endpoint addresses without partial ports" {
    local endpoint
    for endpoint in '22' 'host.example:22' '999.0.0.1:22' '[invalid]:22' '[:::]:22' \
        '[1:2:3:4:5:6:7]:22' '[1:2:3:4:5:6:7:8:9]:22' '[1::2::3]:22' \
        '::1:22' '/run/ssh:22' '[::]:22 extra' '[::]:22x' '0.0.0.0:'; do
        CONFIG=$'port 22\nlistenaddress 0.0.0.0:22\nlistenaddress '"$endpoint"
        run ssh_configured_ports
        [ "$status" -ne 0 ]
        [[ "$output" != *$'\n22' ]]
    done
}

@test "configured ports fail on sshd errors" {
    sshd() { return 1; }
    run ssh_configured_ports
    [ "$status" -ne 0 ]
}

@test "required ports include connection and active socket ports" {
    SSH_CONNECTION='192.0.2.1 50000 192.0.2.2 2200'
    SOCKET_ACTIVE=1
    LISTENS='[::]:2223 (Stream) 0.0.0.0:22 (Stream)'
    run ssh_required_ports
    [ "$status" -eq 0 ]
    [ "$output" = $'22\n2200\n2222\n2223' ]
}

@test "required ports reject malformed SSH_CONNECTION" {
    for value in 'host 50000 server no' 'host 50000 server 22 extra' 'host 70000 server 22'; do
        SSH_CONNECTION="$value"
        run ssh_required_ports
        [ "$status" -ne 0 ]
    done
}

@test "connection validation rejects invalid addresses injected fields and extra lines" {
    local value
    for value in 'host 50000 192.0.2.20 22' '192.0.2.10 50000 server 22' \
        '999.0.0.1 50000 192.0.2.20 22' '192.0.2.10 0 192.0.2.20 22' \
        '192.0.2.10 50000 192.0.2.20 65536' '192.0.2.10 50000 192.0.2.20 22 extra' \
        $'192.0.2.10 50000 192.0.2.20 22\nignored'; do
        SSH_CONNECTION="$value"
        run ssh_validate_connection
        [ "$status" -ne 0 ]
    done
    SSH_CONNECTION='2001:db8::10 50000 2001:db8::20 22'
    run ssh_validate_connection
    [ "$status" -eq 0 ]
}

@test "missing context cannot bypass conditional root policy through localhost" {
    unset SSH_CONNECTION
    ssh_context_independent_config() { return 1; }
    sshd() { touch "$TEST_TMP/sshd-called"; }
    run ssh_check_root_access --pending-hardening
    [ "$status" -ne 0 ]
    [[ "$output" == *"Cannot prove SSH policy without client context"* ]]
    [ ! -e "$TEST_TMP/sshd-called" ]
}

@test "shared Include parser refuses path repairs but accepts separate comments" {
    local value
    for value in '/etc/ssh/*.conf#saved' '"/etc/ssh/*.conf #saved"' \
        '/etc/ssh/*.conf=' "/etc/ssh/*.conf'" '/etc/ssh/\*.conf' \
        '"/etc/ssh/*.conf"' '/etc/ssh/*.conf=saved'; do
        run ssh_parse_config_line "Include $value"
        [ "$status" -ne 0 ]
    done
    ssh_parse_config_line 'Include = /etc/ssh/*.conf /opt/ssh/*.conf # literal " ='
    [ "$SSH_CONFIG_KEYWORD" = include ]
    [ "${#SSH_CONFIG_INCLUDES[@]}" -eq 2 ]
    [ "${SSH_CONFIG_INCLUDES[0]}" = '/etc/ssh/*.conf' ]
    [ "${SSH_CONFIG_INCLUDES[1]}" = '/opt/ssh/*.conf' ]
}

@test "standard Include scope stays strict with valid client context" {
    local suffix main="$TEST_TMP/main" directory="$TEST_TMP/dropins"
    mkdir "$directory"
    printf 'Match Address 127.0.0.2\n    PasswordAuthentication yes\n' > "$directory/policy.conf"
    printf 'Include = %s/*.conf # comment\n' "$directory" > "$main"
    ssh_standard_include_config "$main" "$directory"
    for suffix in '#saved' '=saved' '=' "'"; do
        printf 'Include %s/*.conf%s\n' "$directory" "$suffix" > "$main"
        run ssh_standard_include_config "$main" "$directory"
        [ "$status" -ne 0 ]
    done
}

@test "console policy accepts only standard includes without any Match blocks" {
    mkdir "$TEST_TMP/dropins"
    printf 'Include %s/*.conf\nPasswordAuthentication yes\n' "$TEST_TMP/dropins" > "$TEST_TMP/main"
    printf '# Match Address 192.0.2.0/24\nUseDNS no\n' > "$TEST_TMP/dropins/test.conf"
    run ssh_context_independent_config "$TEST_TMP/main" "$TEST_TMP/dropins"
    [ "$status" -eq 0 ]
    local rule
    for rule in 'Match Address 192.0.2.0/24' 'mAtCh Host example.com' \
        'Match LocalAddress 192.0.2.20' 'Match LocalPort 2222' \
        'Match User root' 'Match all' \
        'Include /custom/*.conf' "Include $TEST_TMP/dropins/*.conf"; do
        printf '%s\n' "$rule" > "$TEST_TMP/dropins/test.conf"
        run ssh_context_independent_config "$TEST_TMP/main" "$TEST_TMP/dropins"
        [ "$status" -ne 0 ]
    done
    : > "$TEST_TMP/dropins/test.conf"
    printf 'Include /custom/*.conf\n' > "$TEST_TMP/main"
    run ssh_context_independent_config "$TEST_TMP/main" "$TEST_TMP/dropins"
    [ "$status" -ne 0 ]
}

@test "console Include lexer never normalizes altered quoted or escaped paths" {
    mkdir "$TEST_TMP/dropins"
    local path="$TEST_TMP/dropins/*.conf" rule
    for rule in "Include $path#saved" "Include \"$path #suffix\"" \
        "Include \"$path\"" "Include '$path'" "Include $path=saved" \
        "Include $path=" "Include \"$path'\"" \
        "Include $path\\#saved" "Include $path #suffix"$'\n''"Match" Address 192.0.2.10' \
        '"Include" /custom/*.conf' 'In\clude /custom/*.conf'; do
        printf '%s\n' "$rule" > "$TEST_TMP/main"
        run ssh_context_independent_config "$TEST_TMP/main" "$TEST_TMP/dropins"
        [ "$status" -ne 0 ]
    done
    for rule in "Include $path" "Include=$path" "Include = $path #comment" \
        "iNcLuDe $path # quoted comment \" and = remain comments"; do
        printf '%s\n' "$rule" > "$TEST_TMP/main"
        run ssh_context_independent_config "$TEST_TMP/main" "$TEST_TMP/dropins"
        [ "$status" -eq 0 ]
    done
    printf 'AcceptEnv "LANG LC_*"\n' > "$TEST_TMP/main"
    run ssh_context_independent_config "$TEST_TMP/main" "$TEST_TMP/dropins"
    [ "$status" -eq 0 ]
}

@test "required ports ignore inactive socket" {
    LISTENS='invalid'
    run ssh_required_ports
    [ "$status" -eq 0 ]
    [ "$output" = $'22\n2222' ]
}

@test "required ports reject invalid active socket listeners" {
    SOCKET_ACTIVE=1
    for value in '' '/run/ssh (Stream)' '22 (Datagram)' '65536 (Stream)' '22 (Stream) garbage'; do
        LISTENS="$value"
        run ssh_required_ports
        [ "$status" -ne 0 ]
    done
}

@test "unit detection uses LoadState rather than successful command status" {
    run ssh_unit_installed absent.service
    [ "$status" -ne 0 ]
    run ssh_unit_installed ssh.service
    [ "$status" -eq 0 ]
}

make_key() {
    ssh-keygen -q -t ed25519 -N '' -f "$TEST_TMP/key"
    ssh-keygen -q -t ed25519 -N '' -f "$TEST_TMP/other"
}

@test "key validation accepts options comments and multiple real keys" {
    make_key
    {
        echo '# administrator'
        printf 'command="echo safe command",no-port-forwarding '
        cat "$TEST_TMP/key.pub"
        cat "$TEST_TMP/other.pub"
    } > "$TEST_TMP/authorized_keys"
    run ssh_validate_key_file "$TEST_TMP/authorized_keys"
    [ "$status" -eq 0 ]
}

@test "key validation accepts supported authorized_keys option forms" {
    make_key
    local options
    for options in \
        'restrict' \
        'no-agent-forwarding,no-port-forwarding,no-X11-forwarding,no-pty,no-user-rc' \
        'from="192.0.2.0/24,2001:db8::/32"' \
        'command="printf \"restricted command\""' \
        'environment="APP_MODE=safe mode"' \
        'permitopen="localhost:5432",permitlisten="[::1]:8080"' \
        'expiry-time="20991231Z"' \
        'tunnel="any",environment="APP_MODE=safe",no-pty,restrict' \
        'cert-authority,principals="root,admin"'; do
        {
            printf '%s ' "$options"
            cat "$TEST_TMP/key.pub"
            cat "$TEST_TMP/other.pub"
        } > "$TEST_TMP/authorized_keys"
        run ssh_validate_key_file "$TEST_TMP/authorized_keys"
        [ "$status" -eq 0 ]
    done
}

@test "ordinary options alone retain administrative key access" {
    make_key
    local options
    for options in 'restrict,no-pty' 'tunnel="0"' 'tunnel="ANY"' 'tunnel="2147483645"' 'environment="APP_MODE=safe mode"' \
        'environment="1MODE=safe"' \
        'expiry-time="20991231235959Z"' 'permitlisten="8080",permitopen="*:443"' \
        'no-touch-required,verify-required,no-user-rc,no-X11-forwarding' \
        'RESTRICT,PTY,PORT-FORWARDING'; do
        {
            printf '%s ' "$options"
            cat "$TEST_TMP/key.pub"
        } > "$TEST_TMP/authorized_keys"
        run ssh_validate_key_file "$TEST_TMP/authorized_keys"
        [ "$status" -eq 0 ]
    done
}

@test "unknown and malformed options fail even beside a usable key without secret output" {
    make_key
    local options
    for options in 'unknown-option="SECRET"' 'restrict="SECRET"' 'command=SECRET' \
        'command="SECRET' 'command="SECRET"junk' 'restrict,,no-pty' 'restrict,' \
        'environment="SECRET"' 'environment="bad-name=SECRET"' 'tunnel="-1"' \
        'tunnel="2147483646"' 'tunnel="2147483647"' 'tunnel="2147483648"' \
        'permitopen="localhost:70000"' 'permitlisten="[bad]:22"' \
        'command="SECRET",command="SECRET"' 'from="192.0.2.1/999"' \
        'from="SECRET",from="SECRET"' 'principals="SECRET",principals="SECRET"'; do
        {
            printf '%s ' "$options"
            cat "$TEST_TMP/key.pub"
            cat "$TEST_TMP/key.pub"
        } > "$TEST_TMP/authorized_keys"
        run ssh_validate_key_file "$TEST_TMP/authorized_keys"
        [ "$status" -ne 0 ]
        [[ "$output" != *SECRET* ]]
    done
}

@test "permit options accept known TCP service names and reject unknown names" {
    getent() {
        [[ "$*" == 'services ssh/tcp' ]] || return 1
        echo 'ssh 22/tcp'
    }
    run ssh_key_permit_valid permitopen localhost:ssh
    [ "$status" -eq 0 ]
    run ssh_key_permit_valid permitlisten ssh
    [ "$status" -eq 0 ]
    run ssh_key_permit_valid permitopen localhost:not-a-known-service
    [ "$status" -ne 0 ]
}

@test "permit option host length accepts 1024 and rejects 1025 characters" {
    local host
    printf -v host '%1024s' ''
    host="${host// /a}"
    run ssh_key_permit_valid permitopen "$host:22"
    [ "$status" -eq 0 ]
    run ssh_key_permit_valid permitlisten "$host:22"
    [ "$status" -eq 0 ]
    host+=a
    run ssh_key_permit_valid permitopen "$host:22"
    [ "$status" -ne 0 ]
    run ssh_key_permit_valid permitlisten "$host:22"
    [ "$status" -ne 0 ]
    make_key
    {
        printf 'permitopen="%s:22" ' "$host"
        cat "$TEST_TMP/key.pub"
        cat "$TEST_TMP/key.pub"
    } > "$TEST_TMP/authorized_keys"
    run ssh_validate_key_file "$TEST_TMP/authorized_keys"
    [ "$status" -ne 0 ]
}

@test "a cryptographically valid certificate alone does not prove administrative access" {
    make_key
    ssh-keygen -q -t ed25519 -N '' -f "$TEST_TMP/ca"
    ssh-keygen -q -s "$TEST_TMP/ca" -I unit-test -n root -V +1h "$TEST_TMP/key.pub"
    cp "$TEST_TMP/key-cert.pub" "$TEST_TMP/authorized_keys"
    run ssh_validate_key_file "$TEST_TMP/authorized_keys"
    [ "$status" -ne 0 ]
    [[ "$output" == *"needs an unexpired administrative key"* ]]
    cat "$TEST_TMP/other.pub" >> "$TEST_TMP/authorized_keys"
    run ssh_validate_key_file "$TEST_TMP/authorized_keys"
    [ "$status" -eq 0 ]
}

@test "restricted-only keys cannot establish general administrative access" {
    make_key
    local options
    for options in 'command="echo SECRET"' 'from="192.0.2.255"' \
        'principals="unmatched"' 'cert-authority'; do
        {
            printf '%s ' "$options"
            cat "$TEST_TMP/key.pub"
        } > "$TEST_TMP/authorized_keys"
        run ssh_validate_key_file "$TEST_TMP/authorized_keys"
        [ "$status" -ne 0 ]
        [[ "$output" == *"needs an unexpired administrative key"* ]]
        [[ "$output" != *SECRET* ]]
        cp "$TEST_TMP/authorized_keys" "$TEST_TMP/original"
        cat "$TEST_TMP/other.pub" >> "$TEST_TMP/authorized_keys"
        cp "$TEST_TMP/authorized_keys" "$TEST_TMP/mixed"
        run ssh_validate_key_file "$TEST_TMP/authorized_keys"
        [ "$status" -eq 0 ]
        cmp "$TEST_TMP/authorized_keys" "$TEST_TMP/mixed"
    done
}

@test "expired-only keys fail but expired keys remain valid beside a usable key" {
    make_key
    {
        printf 'expiry-time="20000101Z" '
        cat "$TEST_TMP/key.pub"
    } > "$TEST_TMP/authorized_keys"
    run ssh_validate_key_file "$TEST_TMP/authorized_keys"
    [ "$status" -ne 0 ]
    cat "$TEST_TMP/other.pub" >> "$TEST_TMP/authorized_keys"
    cp "$TEST_TMP/authorized_keys" "$TEST_TMP/original"
    run ssh_validate_key_file "$TEST_TMP/authorized_keys"
    [ "$status" -eq 0 ]
    cmp "$TEST_TMP/authorized_keys" "$TEST_TMP/original"
}

@test "repeated expiry options retain the earliest expiry" {
    make_key
    local line
    line="expiry-time=\"20000101Z\",expiry-time=\"20990101Z\" $(cat "$TEST_TMP/key.pub")"
    run ssh_key_options_status "$line" "$(date +%s)"
    [ "$status" -eq 0 ]
    [ "$output" = 0 ]
}

@test "malformed expiry dates fail even beside a usable key" {
    make_key
    local expiry
    for expiry in '20300229' '20301301' '203001012460' '20300101000061Z' \
        '203001' '2030010100' '20300101GMT' 'not-a-date'; do
        {
            printf 'expiry-time="%s" ' "$expiry"
            cat "$TEST_TMP/key.pub"
            cat "$TEST_TMP/key.pub"
        } > "$TEST_TMP/authorized_keys"
        run ssh_validate_key_file "$TEST_TMP/authorized_keys"
        [ "$status" -ne 0 ]
    done
}

@test "expiry rejects caller timezone dates and accepts explicit UTC widths and boundary" {
    local utc seconds zone
    utc="$(TZ=EST5 ssh_key_expiry_epoch 20300102Z)"
    [ "$utc" = 1893542400 ]
    for zone in UTC EST5 GMT-14; do
        run env TZ="$zone" bash -c 'source "$1/lib/common.sh"; source "$1/lib/ssh.sh"; ssh_key_expiry_epoch 20300102' _ "$PROJECT_DIR"
        [ "$status" -ne 0 ]
    done
    [ "$(TZ=EST5 ssh_key_expiry_epoch 203001020000Z)" = "$utc" ]
    [ "$(TZ=EST5 ssh_key_expiry_epoch 20300102000000Z)" = "$utc" ]
    [ "$(TZ=EST5 ssh_key_expiry_epoch 20300102UTC)" = "$utc" ]
    [ "$(TZ=EST5 ssh_key_expiry_epoch 20300102utc)" = "$utc" ]
    [ "$(TZ=EST5 ssh_key_expiry_epoch 20300102z)" = "$utc" ]
    make_key
    seconds="$(ssh_key_expiry_epoch 20990101Z)"
    local line
    line="expiry-time=\"20990101Z\" $(cat "$TEST_TMP/key.pub")"
    run ssh_key_options_status "$line" "$seconds"
    [ "$status" -eq 0 ]
    [ "$output" = 0 ]
    run ssh_key_options_status "$line" "$((seconds - 1))"
    [ "$status" -eq 0 ]
    [ "$output" = 1 ]
}

@test "key validation rejects fake truncated keys without exposing comments" {
    echo 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI SECRET-COMMENT' > "$TEST_TMP/authorized_keys"
    run ssh_validate_key_file "$TEST_TMP/authorized_keys"
    [ "$status" -ne 0 ]
    [[ "$output" != *SECRET* ]]
}

@test "key validation rejects malformed lines beside a valid key" {
    make_key
    cp "$TEST_TMP/key.pub" "$TEST_TMP/authorized_keys"
    echo 'not a key' >> "$TEST_TMP/authorized_keys"
    run ssh_validate_key_file "$TEST_TMP/authorized_keys"
    [ "$status" -ne 0 ]
}

@test "key validation rejects empty comments-only and symlink files" {
    echo '# no keys' > "$TEST_TMP/authorized_keys"
    run ssh_validate_key_file "$TEST_TMP/authorized_keys"
    [ "$status" -ne 0 ]
    make_key
    ln -s "$TEST_TMP/key.pub" "$TEST_TMP/link"
    run ssh_validate_key_file "$TEST_TMP/link"
    [ "$status" -ne 0 ]
}

@test "root key validation rejects unsafe path metadata" {
    stat() { echo '0 777'; }
    run ssh_safe_root_path "$TEST_TMP"
    [ "$status" -ne 0 ]
    stat() { echo '1000 700'; }
    run ssh_safe_root_path "$TEST_TMP"
    [ "$status" -ne 0 ]
    stat() { echo '0 700'; }
    run ssh_safe_root_path "$TEST_TMP"
    [ "$status" -eq 0 ]
}

@test "root SSH path modes follow StrictModes ownership and write constraints" {
    local MOCK_METADATA
    stat() { printf '%s\n' "$MOCK_METADATA"; }
    for MOCK_METADATA in '0 700' '0 755' '0 600' '0 644' '0 400'; do
        run ssh_safe_root_path "$TEST_TMP"
        [ "$status" -eq 0 ]
    done
    for MOCK_METADATA in '0 777' '0 770' '0 720' '0 702' '0 666' '1000 700' '1000 600' '0 invalid'; do
        run ssh_safe_root_path "$TEST_TMP"
        [ "$status" -ne 0 ]
    done
}

@test "root SSH path validation rejects symlink directories and files" {
    mkdir "$TEST_TMP/ssh"
    touch "$TEST_TMP/ssh/authorized_keys"
    ln -s "$TEST_TMP/ssh" "$TEST_TMP/ssh-link"
    ln -s "$TEST_TMP/ssh/authorized_keys" "$TEST_TMP/key-link"
    stat() { echo '0 700'; }
    run ssh_safe_root_path "$TEST_TMP/ssh-link"
    [ "$status" -ne 0 ]
    run ssh_safe_root_path "$TEST_TMP/key-link"
    [ "$status" -ne 0 ]
}

@test "locked root password is valid with PAM and unexpired account" {
    getent() { echo 'root:!:20000:0:99999:7:::'; }
    run ssh_check_root_account yes
    [ "$status" -eq 0 ]
    run ssh_check_root_account no
    [ "$status" -ne 0 ]
}

@test "root account expiry forced change and password expiry block access" {
    getent() { echo "$SHADOW"; }
    for SHADOW in 'root:!:0:0:99999:7:::' 'root:!:20000:0:99999:7::1:' 'root:!:20000:0:99999:7::0:' 'root:!:1:0:10:7:::' 'root:!:invalid:0:99999:7:::'; do
        run ssh_check_root_account yes
        [ "$status" -ne 0 ]
    done
}

@test "root policy blockers remain unchanged" {
    ssh_validate_root_keys() { return 0; }
    ssh_check_root_account() { return 0; }
    CONFIG=$'port 22\nlistenaddress 0.0.0.0:22\npubkeyauthentication yes\npermitrootlogin prohibit-password\nauthorizedkeysfile .ssh/authorized_keys\nusepam yes\nauthenticationmethods any\nforcecommand none'
    run ssh_check_root_access
    [ "$status" -eq 0 ]
    CONFIG+=$'\nallowusers deploy'
    run ssh_check_root_access
    [ "$status" -ne 0 ]
}

@test "root key path must precede all unvalidated AuthorizedKeysFile paths" {
    mock_root_policy_contexts
    local path
    for path in '.ssh/authorized_keys' '/root/.ssh/authorized_keys' '%h/.ssh/authorized_keys'; do
        POLICY=$'pubkeyauthentication yes\npermitrootlogin prohibit-password\nauthorizedkeysfile '"$path"$'\nusepam yes\nauthenticationmethods any\nforcecommand none'
        run ssh_check_root_policy 192.0.2.10 192.0.2.20 22
        [ "$status" -eq 0 ]
        POLICY="${POLICY/authorizedkeysfile $path/authorizedkeysfile .ssh/earlier $path}"
        run ssh_check_root_policy 192.0.2.10 192.0.2.20 22
        [ "$status" -ne 0 ]
        [[ "$output" == *"authorized_keys path first"* ]]
        POLICY="${POLICY/authorizedkeysfile .ssh\/earlier $path/authorizedkeysfile $path .ssh/later}"
        run ssh_check_root_policy 192.0.2.10 192.0.2.20 22
        [ "$status" -eq 0 ]
    done
}

mock_root_policy_contexts() {
    ssh_validate_root_keys() { return 0; }
    ssh_check_root_account() { return 0; }
    POLICY=$'pubkeyauthentication yes\npermitrootlogin prohibit-password\nauthorizedkeysfile .ssh/authorized_keys\nusepam yes\nauthenticationmethods any\nforcecommand none'
    sshd() {
        if [[ "${3:-}" == 'user=root,host=localhost,addr=127.0.0.1,laddr=127.0.0.1,lport=22' ]]; then
            printf '%s\nusedns no\n' "$CONFIG"
        else
            printf '%s\n' "$3" >> "$TEST_TMP/contexts"
            printf '%s\n' "$POLICY"
            if [[ -n "${BLOCK_CONTEXT:-}" && "$3" == *"$BLOCK_CONTEXT"* ]]; then
                echo 'allowusers deploy'
            fi
        fi
    }
}

@test "root access checks new target port rather than old connection port" {
    mock_root_policy_contexts
    SSH_CONNECTION='192.0.2.10 50000 192.0.2.20 22'
    CONFIG=$'port 22\nlistenaddress 0.0.0.0:2222'
    BLOCK_CONTEXT='lport=2222'
    run ssh_check_root_access
    [ "$status" -ne 0 ]
    grep -qx 'user=root,host=192.0.2.10,addr=192.0.2.10,laddr=192.0.2.20,lport=2222' "$TEST_TMP/contexts"
}

@test "root access checks every target address even when ports match" {
    mock_root_policy_contexts
    SSH_CONNECTION='192.0.2.10 50000 192.0.2.20 22'
    CONFIG=$'port 2222\nlistenaddress 192.0.2.20:2222\nlistenaddress 192.0.2.30:2222'
    BLOCK_CONTEXT='laddr=192.0.2.30,'
    run ssh_check_root_access
    [ "$status" -ne 0 ]
    grep -q 'laddr=192.0.2.20,lport=2222' "$TEST_TMP/contexts"
    grep -q 'laddr=192.0.2.30,lport=2222' "$TEST_TMP/contexts"
}

@test "root access checks all target ports before it permits activation" {
    mock_root_policy_contexts
    SSH_CONNECTION='192.0.2.10 50000 192.0.2.20 22'
    CONFIG=$'port 22\nlistenaddress 0.0.0.0:2222\nlistenaddress 0.0.0.0:3333'
    BLOCK_CONTEXT='lport=3333'
    run ssh_check_root_access
    [ "$status" -ne 0 ]
    grep -q 'lport=2222' "$TEST_TMP/contexts"
    grep -q 'lport=3333' "$TEST_TMP/contexts"
}

@test "Match LocalPort metadata uses a complete neutral context and target policy still controls access" {
    mock_root_policy_contexts
    CONFIG='listenaddress 127.0.0.1:2222'
    sshd() {
        # Model sshd's required connection fields with Match LocalPort present.
        if [[ "$*" != *' -C '* || "$3" != *laddr=* || "$3" != *lport=* ]]; then
            echo 'lport not in connection test specification' >&2
            return 1
        fi
        if [[ "$3" == 'user=root,host=localhost,addr=127.0.0.1,laddr=127.0.0.1,lport=22' ]]; then
            printf '%s\nusedns no\n' "$CONFIG"
            printf '%s\n' "$3" >> "$TEST_TMP/global-contexts"
        else
            printf '%s\n' "$POLICY"
            if [[ "$3" == *lport=3333 ]]; then
                echo 'denyusers root'
            fi
        fi
    }
    run ssh_check_root_access
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$TEST_TMP/global-contexts")" -ge 2 ]
    CONFIG+=$'\nlistenaddress 127.0.0.1:3333'
    run ssh_check_root_access
    [ "$status" -ne 0 ]
    [[ "$output" == *"SSH user/group restrictions need review"* ]]
    [[ "$output" != *"lport not in connection"* ]]
}

@test "normal root policy permits yes while hardened mode requires key-only settings" {
    mock_root_policy_contexts
    CONFIG='listenaddress 127.0.0.1:2222'
    POLICY="${POLICY/prohibit-password/yes}"
    POLICY+=$'\npasswordauthentication yes\nkbdinteractiveauthentication yes'
    run ssh_check_root_access
    [ "$status" -eq 0 ]
    run ssh_check_root_access --hardened
    [ "$status" -ne 0 ]
    [[ "$output" == *"hardened root key-only policy"* ]]
    POLICY="${POLICY/permitrootlogin yes/permitrootlogin prohibit-password}"
    POLICY="${POLICY/passwordauthentication yes/passwordauthentication no}"
    POLICY="${POLICY/kbdinteractiveauthentication yes/kbdinteractiveauthentication no}"
    run ssh_check_root_access --hardened
    [ "$status" -eq 0 ]
    local setting
    for setting in 'passwordauthentication no' 'kbdinteractiveauthentication no' \
        'usepam yes' 'permitrootlogin prohibit-password'; do
        local saved="$POLICY"
        POLICY="${POLICY/"$setting"/}"
        run ssh_check_root_access --hardened
        [ "$status" -ne 0 ]
        POLICY="$saved"
    done
    POLICY="${POLICY/prohibit-password/without-password}"
    run ssh_check_root_access --hardened
    [ "$status" -eq 0 ]
}

@test "root access uses explicit IPv6 local addresses and preserves actual client" {
    mock_root_policy_contexts
    SSH_CONNECTION='2001:db8::10 50000 2001:db8::20 22'
    CONFIG=$'port 22\nlistenaddress [2001:db8::30]:2222\nlistenaddress [::]:3333\nlistenaddress 0.0.0.0:4444'
    run ssh_check_root_access
    [ "$status" -eq 0 ]
    grep -qx 'user=root,host=2001:db8::10,addr=2001:db8::10,laddr=2001:db8::30,lport=2222' "$TEST_TMP/contexts"
    grep -qx 'user=root,host=2001:db8::10,addr=2001:db8::10,laddr=2001:db8::20,lport=3333' "$TEST_TMP/contexts"
    grep -qx 'user=root,host=2001:db8::10,addr=2001:db8::10,laddr=127.0.0.1,lport=4444' "$TEST_TMP/contexts"
}

@test "root access uses family loopbacks without a matching connection address" {
    mock_root_policy_contexts
    unset SSH_CONNECTION
    ssh_context_independent_config() { return 0; }
    CONFIG=$'port 22\nlistenaddress [::]:2222\nlistenaddress 0.0.0.0:3333\nlistenaddress *:4444'
    run ssh_check_root_access
    [ "$status" -eq 0 ]
    grep -q 'laddr=::1,lport=2222' "$TEST_TMP/contexts"
    grep -q 'laddr=127.0.0.1,lport=3333' "$TEST_TMP/contexts"
    grep -q 'laddr=127.0.0.1,lport=4444' "$TEST_TMP/contexts"
    : > "$TEST_TMP/contexts"
    SSH_CONNECTION='192.0.2.10 50000 192.0.2.20 22'
    run ssh_check_root_access
    [ "$status" -eq 0 ]
    grep -q 'laddr=::1,lport=2222' "$TEST_TMP/contexts"
    grep -q 'laddr=192.0.2.20,lport=3333' "$TEST_TMP/contexts"
    grep -q 'laddr=192.0.2.20,lport=4444' "$TEST_TMP/contexts"
}

@test "pending hardening still checks keys and account without old policy" {
    ssh_validate_root_keys() { return 0; }
    ssh_check_root_account() { [[ "$1" == yes ]]; }
    sshd() { return 1; }
    run ssh_check_root_access --pending-hardening
    [ "$status" -eq 0 ]
}

key_policy() {
    KEY_POLICY=$'pubkeyacceptedalgorithms ssh-ed25519,rsa-sha2-512,rsa-sha2-256\nrequiredrsasize 1024\nrevokedkeys none'
}

@test "effective algorithms reject excluded Ed25519 and allow a distinct compatible key" {
    make_key
    key_policy
    KEY_POLICY="${KEY_POLICY/ssh-ed25519,/}"
    run ssh_validate_key_file "$TEST_TMP/key.pub" "$KEY_POLICY"
    [ "$status" -ne 0 ]
    ssh-keygen -q -t rsa -b 2048 -N '' -f "$TEST_TMP/rsa"
    cat "$TEST_TMP/key.pub" "$TEST_TMP/rsa.pub" > "$TEST_TMP/authorized_keys"
    run ssh_validate_key_file "$TEST_TMP/authorized_keys" "$KEY_POLICY"
    [ "$status" -eq 0 ]
    KEY_POLICY="${KEY_POLICY/rsa-sha2-512,rsa-sha2-256/ssh-rsa}"
    run ssh_validate_key_file "$TEST_TMP/rsa.pub" "$KEY_POLICY"
    [ "$status" -eq 0 ]
}

@test "effective RSA size and algorithm constraints must hold for the same key" {
    make_key
    key_policy
    ssh-keygen -q -t rsa -b 2048 -N '' -f "$TEST_TMP/rsa"
    KEY_POLICY="${KEY_POLICY/1024/3072}"
    run ssh_validate_key_file "$TEST_TMP/rsa.pub" "$KEY_POLICY"
    [ "$status" -ne 0 ]
    cat "$TEST_TMP/rsa.pub" "$TEST_TMP/key.pub" > "$TEST_TMP/authorized_keys"
    run ssh_validate_key_file "$TEST_TMP/authorized_keys" "$KEY_POLICY"
    [ "$status" -eq 0 ]
    KEY_POLICY="${KEY_POLICY/ssh-ed25519,/}"
    run ssh_validate_key_file "$TEST_TMP/authorized_keys" "$KEY_POLICY"
    [ "$status" -ne 0 ]
    ssh-keygen -q -t rsa -b 3072 -N '' -f "$TEST_TMP/large"
    cat "$TEST_TMP/large.pub" >> "$TEST_TMP/authorized_keys"
    run ssh_validate_key_file "$TEST_TMP/authorized_keys" "$KEY_POLICY"
    [ "$status" -eq 0 ]
}

@test "effective plain and KRL revocations reject only revoked candidate keys" {
    make_key
    key_policy
    local format
    for format in plain krl; do
        if [[ "$format" == plain ]]; then
            cp "$TEST_TMP/key.pub" "$TEST_TMP/revoked"
        else
            rm "$TEST_TMP/revoked"
            ssh-keygen -q -k -f "$TEST_TMP/revoked" "$TEST_TMP/key.pub"
        fi
        local policy="${KEY_POLICY%none}$TEST_TMP/revoked"
        run ssh_validate_key_file "$TEST_TMP/key.pub" "$policy"
        [ "$status" -ne 0 ]
        cat "$TEST_TMP/key.pub" "$TEST_TMP/other.pub" > "$TEST_TMP/authorized_keys"
        run ssh_validate_key_file "$TEST_TMP/authorized_keys" "$policy"
        [ "$status" -eq 0 ]
    done
    run ssh_validate_key_file "$TEST_TMP/key.pub" "${KEY_POLICY%none}$TEST_TMP/missing"
    [ "$status" -ne 0 ]
    printf 'SSHKRL\n\000invalid' > "$TEST_TMP/revoked"
    run ssh_validate_key_file "$TEST_TMP/key.pub" "${KEY_POLICY%none}$TEST_TMP/revoked"
    [ "$status" -ne 0 ]
}

@test "first key identity controls access despite later unrestricted duplicates" {
    make_key
    local options
    for options in 'command="false"' 'from="192.0.2.1"' 'expiry-time="20000101Z"'; do
        {
            printf '%s ' "$options"
            cat "$TEST_TMP/key.pub"
            cat "$TEST_TMP/key.pub"
        } > "$TEST_TMP/authorized_keys"
        run ssh_validate_key_file "$TEST_TMP/authorized_keys"
        [ "$status" -ne 0 ]
        cat "$TEST_TMP/other.pub" >> "$TEST_TMP/authorized_keys"
        run ssh_validate_key_file "$TEST_TMP/authorized_keys"
        [ "$status" -eq 0 ]
    done
    {
        cat "$TEST_TMP/key.pub"
        printf 'command="false" '
        cat "$TEST_TMP/key.pub"
    } > "$TEST_TMP/authorized_keys"
    run ssh_validate_key_file "$TEST_TMP/authorized_keys"
    [ "$status" -eq 0 ]
}

@test "KRL checks bare keys from the option parser and preserves UTC expiry eligibility" {
    make_key
    key_policy
    ssh-keygen -q -k -f "$TEST_TMP/revoked" "$TEST_TMP/other.pub"
    local policy="${KEY_POLICY%none}$TEST_TMP/revoked"
    {
        printf 'expiry-time="20990101Z",environment="APP_MODE=safe mode" '
        cat "$TEST_TMP/key.pub"
    } > "$TEST_TMP/authorized_keys"
    run ssh_validate_key_file "$TEST_TMP/authorized_keys" "$policy"
    [ "$status" -eq 0 ]
    {
        printf 'expiry-time="20990101Z",environment="APP_MODE=safe mode" '
        cat "$TEST_TMP/other.pub"
    } > "$TEST_TMP/authorized_keys"
    run ssh_validate_key_file "$TEST_TMP/authorized_keys" "$policy"
    [ "$status" -ne 0 ]
}

@test "key validation rejects original NUL bytes before Bash can discard them" {
    make_key
    {
        printf '\000'
        cat "$TEST_TMP/key.pub"
    } > "$TEST_TMP/authorized_keys"
    cp "$TEST_TMP/authorized_keys" "$TEST_TMP/original"
    run ssh_validate_key_file "$TEST_TMP/authorized_keys"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NUL bytes"* ]]
    cmp "$TEST_TMP/original" "$TEST_TMP/authorized_keys"
    {
        printf 'ssh-ed25519 AAA\000'
        cut -d ' ' -f 2- "$TEST_TMP/key.pub"
    } > "$TEST_TMP/authorized_keys"
    run ssh_validate_key_file "$TEST_TMP/authorized_keys"
    [ "$status" -ne 0 ]
}

@test "unsuffixed expiry refuses caller TZ without any file change" {
    make_key
    {
        printf 'expiry-time="20990101" '
        cat "$TEST_TMP/key.pub"
        cat "$TEST_TMP/other.pub"
    } > "$TEST_TMP/authorized_keys"
    cp "$TEST_TMP/authorized_keys" "$TEST_TMP/original"
    local zone
    for zone in UTC EST5 GMT-14; do
        TZ="$zone" run ssh_validate_key_file "$TEST_TMP/authorized_keys"
        [ "$status" -ne 0 ]
        [[ "$output" == *"explicit Z or UTC"* ]]
        cmp "$TEST_TMP/original" "$TEST_TMP/authorized_keys"
    done
}

@test "root policy applies effective key policy in every listener context" {
    make_key
    mock_root_policy_contexts
    key_policy
    POLICY+=$'\n'"$KEY_POLICY"
    ssh_validate_root_keys() { ssh_validate_key_file "$TEST_TMP/key.pub" "${1:-}"; }
    CONFIG=$'listenaddress 127.0.0.1:2222\nlistenaddress 127.0.0.1:3333'
    sshd() {
        if [[ "${3:-}" == 'user=root,host=localhost,addr=127.0.0.1,laddr=127.0.0.1,lport=22' ]]; then
            printf '%s\nusedns no\n' "$CONFIG"
        else
            printf '%s\n' "$3" >> "$TEST_TMP/contexts"
            if [[ "$3" == *lport=3333 ]]; then
                printf '%s\n' "${POLICY/ssh-ed25519,/}"
            else
                printf '%s\n' "$POLICY"
            fi
        fi
    }
    run ssh_check_root_access
    [ "$status" -ne 0 ]
    grep -q lport=2222 "$TEST_TMP/contexts"
    grep -q lport=3333 "$TEST_TMP/contexts"
}

@test "UseDNS yes uses a forward confirmed lowercase hostname for Match Host" {
    mock_root_policy_contexts
    sshd() {
        if [[ "${3:-}" == 'user=root,host=localhost,addr=127.0.0.1,laddr=127.0.0.1,lport=22' ]]; then
            printf 'usedns %s\n' "$DNS"
        else
            printf '%s\n' "$3" >> "$TEST_TMP/contexts"
            printf '%s\n' "$POLICY"
            if [[ "$3" == *host=client.example,* ]]; then
                echo 'denyusers root'
            fi
        fi
    }
    getent() {
        case "$*" in
            'hosts 192.0.2.10') echo '192.0.2.10 Client.Example' ;;
            'ahosts Client.Example') echo '192.0.2.10 STREAM Client.Example' ;;
            *) return 1 ;;
        esac
    }
    DNS=yes
    run ssh_check_root_policy 192.0.2.10 192.0.2.20 2222
    [ "$status" -ne 0 ]
    grep -q 'host=client.example,addr=192.0.2.10,' "$TEST_TMP/contexts"
    DNS=no
    run ssh_check_root_policy 192.0.2.10 192.0.2.20 2222
    [ "$status" -eq 0 ]
    grep -q 'host=192.0.2.10,addr=192.0.2.10,' "$TEST_TMP/contexts"
}

@test "UseDNS yes refuses absent ambiguous or unconfirmed client hostnames" {
    sshd() { echo 'usedns yes'; }
    getent() { return 1; }
    run ssh_client_hostname 192.0.2.10
    [ "$status" -ne 0 ]
    getent() {
        if [[ "$1" == hosts ]]; then
            echo '192.0.2.10 client.example'
        else
            echo '192.0.2.11 STREAM client.example'
        fi
    }
    run ssh_client_hostname 192.0.2.10
    [ "$status" -ne 0 ]
    getent() { printf '192.0.2.10 one.example\n192.0.2.10 two.example\n'; }
    run ssh_client_hostname 192.0.2.10
    [ "$status" -ne 0 ]
}

@test "ForceCommand other than none prevents administrative access" {
    mock_root_policy_contexts
    local command
    for command in false internal-sftp '/usr/local/bin/admin'; do
        POLICY="${POLICY/forcecommand */forcecommand $command}"
        run ssh_check_root_policy 192.0.2.10 192.0.2.20 22
        [ "$status" -ne 0 ]
        [[ "$output" == *"ForceCommand"* ]]
    done
}

run_restart() {
    export PROJECT_DIR
    bash -c '
        source "$PROJECT_DIR/lib/common.sh"
        source "$PROJECT_DIR/lib/ssh.sh"
        if [[ -f "$PROJECT_DIR/lib/ssh-activation.sh" ]]; then
            source "$PROJECT_DIR/lib/ssh-activation.sh"
        fi
        # Activation recovery has its own tests. Isolate restart order here.
        ssh_activation_prepare() { :; }
        ssh_activation_recover() { :; }
        ssh_activation_discard() { :; }
        ssh_activation_endpoints_ready() { :; }
        ssh_check_root_access() { return "${ACCESS_STATUS:-0}"; }
        ss() { printf "%s\n" "${SS_OUTPUT:-LISTEN 0 128 0.0.0.0:22 0.0.0.0:*}"; }
        sleep() { :; }
        sed "/^source /d; /^require_root$/d" "$PROJECT_DIR/modules/10-ssh-restart.sh" > "$TEST_TMP/restart.sh"
        source "$TEST_TMP/restart.sh"
    '
}

@test "restart aborts before changes when root access fails" {
    export ACCESS_STATUS=1
    run run_restart
    [ "$status" -ne 0 ]
    [ ! -e "$TEST_TMP/systemctl" ]
}

@test "service-only restart enables disabled boot entrypoint and checks listeners" {
    CONFIG=$'port 22\nlistenaddress 0.0.0.0:22'
    SOCKET_INSTALLED=0
    run run_restart
    [ "$status" -eq 0 ]
    grep -qx 'enable ssh.service' "$TEST_TMP/systemctl"
    grep -qx 'restart ssh.service' "$TEST_TMP/systemctl"
}

@test "active or enabled sockets regenerate and use safe stop order" {
    CONFIG=$'port 22\nlistenaddress 0.0.0.0:22'
    for state in active enabled; do
        SOCKET_ACTIVE=0 SOCKET_ENABLED=0
        if [[ "$state" == active ]]; then SOCKET_ACTIVE=1; else SOCKET_ENABLED=1; fi
        : > "$TEST_TMP/systemctl"
        run run_restart
        [ "$status" -eq 0 ]
        local actions
        actions="$(grep -E '^(daemon-reload|enable |stop |restart |start )' "$TEST_TMP/systemctl")"
        [ "$actions" = $'daemon-reload\nenable ssh.socket\nstop ssh.socket\nstop ssh.service\nrestart ssh.socket\nstart ssh.service' ]
        ! grep -q '^disable ' "$TEST_TMP/systemctl"
    done
}

@test "restart detects sshd service and fails when configured listener is missing" {
    SERVICE_INSTALLED=sshd.service
    SOCKET_INSTALLED=0
    CONFIG=$'port 2222\nlistenaddress [::]:2222'
    run run_restart
    [ "$status" -ne 0 ]
    grep -qx 'enable sshd.service' "$TEST_TMP/systemctl"
    [[ "$output" == *"did not become ready"* ]]
}
