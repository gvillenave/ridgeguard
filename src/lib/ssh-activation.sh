#!/usr/bin/env bash
# Source after ssh.sh. Recovery files belong only to this transaction.

ssh_activation_socket_snapshot() {
    local listeners group
    group="$(systemctl show ssh.socket --property=ControlGroup --value)" || return 1
    [[ "$group" == /* && "$group" != *[[:space:]]* ]] || return 1
    listeners="$(ss -H -ltnpe)" || return 1
    # Listen= describes the reloaded unit, not necessarily its open sockets.
    # The kernel cgroup identifies sockets even after a generator changes Listen=.
    awk -v group="cgroup:$group" '
        {
            owned=0; v6only="unknown"
            for (i=1; i<=NF; i++) {
                if ($i == group) owned=1
                if ($i ~ /^v6only:[01]$/) {split($i, value, ":"); v6only=value[2]}
            }
            if (owned) print $4, v6only
        }
    ' <<< "$listeners" | sort -u
}

ssh_activation_socket_endpoints() {
    local snapshot
    snapshot="$(ssh_activation_socket_snapshot)" || return 1
    awk '{print $1}' <<< "$snapshot"
}

# Reload before this check so pending local drop-ins are also visible.
# systemd merges drop-ins by basename, across all unit search paths.
ssh_activation_check_precedence() {
    local unit="$1" managed="$2" paths path name
    local LC_ALL=C
    local -a dropins
    paths="$(systemctl show "$unit" --property=DropInPaths --value)" || return 1
    read -r -a dropins <<< "$paths"
    for path in "${dropins[@]}"; do
        [[ "$path" == /* && "$path" != *\\* ]] || return 1
        name="${path##*/}"
        if [[ "$name" == "${managed##*/}" || "$name" > "${managed##*/}" ]]; then
            error "SSH recovery override can be superseded by $path; SSH was not stopped"
            return 1
        fi
    done
}

ssh_activation_service_endpoints() {
    local listeners pid
    pid="$(systemctl show "$SSH_SERVICE" --property=MainPID --value)" || return 1
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
    listeners="$(ss -H -ltnp)" || return 1
    # Only the unit's main process proves ownership of a recovery listener.
    awk -v pid="$pid" '$0 ~ ("pid=" pid ",") {print $4}' <<< "$listeners" |
        sort -u
}

ssh_activation_endpoints_ready() {
    local expected="$1" actual endpoint port
    if [[ "$SOCKET_MODE" == 1 ]]; then
        actual="$(ssh_activation_socket_endpoints)" || return 1
    else
        actual="$(ssh_activation_service_endpoints)" || return 1
    fi
    # ss can render the IPv6 wildcard as "*". Do not count an unrelated
    # process or a listener in only one address family as a ready endpoint.
    actual="$(awk '{sub(/^\*:/, "[::]:"); print}' <<< "$actual")"
    while IFS= read -r endpoint; do
        port="$(ssh_listen_endpoint_port "$endpoint")" || return 1
        [[ "$endpoint" != "*:$port" ]] || endpoint="[::]:$port"
        grep -Fxq "$endpoint" <<< "$actual" || return 1
    done <<< "$expected"
}

ssh_activation_check_policy() {
    local endpoints="$1" recovery_file="${2:-}" endpoint address port client=127.0.0.1 server="" _ignored
    local context original recovery
    if [[ -n "${SSH_CONNECTION:-}" ]]; then
        read -r client _ignored server _ignored <<< "$SSH_CONNECTION"
    fi
    while IFS= read -r endpoint; do
        port="$(ssh_listen_endpoint_port "$endpoint")" || return 1
        address="${endpoint%:*}"
        address="${address#\[}"
        address="${address%\]}"
        case "$address" in
            0.0.0.0|'*')
                if ssh_valid_ipv4 "$server"; then address="$server"; else address=127.0.0.1; fi ;;
            ::)
                if ssh_valid_ipv6 "$server"; then address="$server"; else address=::1; fi ;;
        esac
        ssh_check_root_policy "$client" "$address" "$port" || return 1
        if [[ -n "$recovery_file" ]]; then
            context="user=root,host=$client,addr=$client,laddr=$address,lport=$port"
            original="$(sshd -T -C "$context")" || return 1
            recovery="$(sshd -T -f "$recovery_file" -C "$context")" || return 1
            original="$(awk '$1 != "port" && $1 != "listenaddress"' <<< "$original")"
            recovery="$(awk '$1 != "port" && $1 != "listenaddress"' <<< "$recovery")"
            [[ "$original" == "$recovery" ]] || {
                error "Recovery changes effective SSH policy; SSH was not stopped"
                return 1
            }
        fi
    done <<< "$endpoints"
}

# Expand only simple, absolute Includes before Match. Keep all policy lines.
# Refuse ambiguous Include syntax rather than alter Match scope or restrictions.
ssh_activation_copy_config() {
    local file="$1" depth="${2:-0}" line keyword rest included pattern matched=0
    local -a patterns
    (( depth < 16 )) && [[ -f "$file" && ! -L "$file" ]] || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        read -r keyword rest <<< "$line"
        keyword="$(printf '%s' "$keyword" | tr '[:upper:]' '[:lower:]')"
        if [[ "$keyword" != \#* && "$keyword" == *=* ]]; then return 1; fi
        case "$keyword" in
            match)
                # Included Match blocks can have file-local scope.
                (( depth == 0 )) || return 1
                matched=1
                printf '%s\n' "$line" ;;
            include)
                [[ "$matched" == 0 && "$rest" != *[\"\'\\]* ]] || return 1
                read -r -a patterns <<< "${rest%%#*}"
                for pattern in "${patterns[@]}"; do
                    [[ "$pattern" == /* && "$pattern" != *[[:space:]]* ]] || return 1
                    # Do not evaluate configuration as shell text.
                    while IFS= read -r included; do
                        ssh_activation_copy_config "$included" "$((depth + 1))" || return 1
                    done < <(compgen -G "$pattern" | LC_ALL=C sort)
                done ;;
            port|listenaddress)
                [[ "$matched" == 0 ]] || return 1 ;;
            *) printf '%s\n' "$line" ;;
        esac
    done < "$file"
}

ssh_activation_prepare() {
    local unit state endpoint exec_start environment_files environment socket_state=0
    local snapshot v6only bind_mode=""
    SSH_RECOVERY_DIR=/etc/ssh/ridgeguard-activation-recovery
    SSH_RECOVERY_SOCKET=/etc/systemd/system/ssh.socket.d/zzzz-ridgeguard-recovery.conf
    SSH_RECOVERY_SERVICE="/etc/systemd/system/$SSH_SERVICE.d/zzzz-ridgeguard-recovery.conf"
    # An existing recovery belongs to an earlier failed activation. Do not erase it.
    for unit in "$SSH_RECOVERY_DIR" "$SSH_RECOVERY_SOCKET" "$SSH_RECOVERY_SERVICE"; do
        [[ ! -e "$unit" && ! -L "$unit" ]] || {
            error "SSH recovery already exists at $unit; review it before another activation"
            return 1
        }
    done
    SSH_OLD_SERVICE_ACTIVE=0 SSH_OLD_SOCKET_ACTIVE=0
    systemctl is-active --quiet "$SSH_SERVICE" && SSH_OLD_SERVICE_ACTIVE=1
    SSH_OLD_SERVICE_ENABLED="$(systemctl is-enabled "$SSH_SERVICE" 2>/dev/null)" || :
    [[ -n "$SSH_OLD_SERVICE_ENABLED" ]] || return 1
    SSH_OLD_SOCKET_ENABLED=""
    ssh_unit_installed ssh.socket || socket_state=$?
    [[ "$socket_state" != 2 ]] || return 1
    if [[ "$socket_state" == 0 ]]; then
        systemctl is-active --quiet ssh.socket && SSH_OLD_SOCKET_ACTIVE=1
        SSH_OLD_SOCKET_ENABLED="$(systemctl is-enabled ssh.socket 2>/dev/null)" || :
        [[ -n "$SSH_OLD_SOCKET_ENABLED" ]] || return 1
    fi
    for state in "$SSH_OLD_SERVICE_ENABLED" "$SSH_OLD_SOCKET_ENABLED"; do
        case "$state" in enabled|enabled-runtime|disabled|"") ;;
            *) error "Cannot safely restore SSH unit state: $state"; return 1 ;;
        esac
    done
    if [[ "$SSH_OLD_SOCKET_ACTIVE" == 1 ]]; then
        snapshot="$(ssh_activation_socket_snapshot)" || return 1
        SSH_OLD_ENDPOINTS="$(awk '{print $1}' <<< "$snapshot")"
        while read -r endpoint v6only; do
            [[ "$endpoint" == \[* || "$endpoint" == \*:* ]] || continue
            case "$v6only" in
                0) state=both ;;
                1) state=ipv6-only ;;
                *) error "Cannot prove SSH socket IPv6 semantics; SSH was not stopped"; return 1 ;;
            esac
            [[ -z "$bind_mode" || "$bind_mode" == "$state" ]] || {
                error "Mixed SSH socket IPv6 semantics need manual recovery; SSH was not stopped"
                return 1
            }
            bind_mode="$state"
            if [[ "$v6only" == 0 && "$endpoint" != '[::]:'* && "$endpoint" != \*:* ]]; then
                error "Non-wildcard dual-stack SSH socket needs manual recovery; SSH was not stopped"
                return 1
            fi
        done <<< "$snapshot"
    elif [[ "$SSH_OLD_SERVICE_ACTIVE" == 1 ]]; then
        SSH_OLD_ENDPOINTS="$(ssh_activation_service_endpoints)" || return 1
    else
        error "No active SSH listener can establish a safe recovery"
        return 1
    fi
    [[ -n "$SSH_OLD_ENDPOINTS" ]] || return 1
    SSH_OLD_ENDPOINTS="$(awk '{sub(/^\*:/, "[::]:"); print}' <<< "$SSH_OLD_ENDPOINTS")"
    SSH_OLD_BIND_IPV6_ONLY="${bind_mode:-ipv6-only}"
    SSH_RECOVERY_ENDPOINTS="$SSH_OLD_ENDPOINTS"
    if [[ "$bind_mode" == both ]]; then
        # OpenSSH uses IPv6-only sockets. Its standalone fallback needs a
        # separate IPv4 wildcard for each dual-stack systemd wildcard.
        while IFS= read -r endpoint; do
            if [[ "$endpoint" == '[::]:'* ]]; then
                SSH_RECOVERY_ENDPOINTS+=$'\n'"0.0.0.0:${endpoint##*:}"
            fi
        done <<< "$SSH_OLD_ENDPOINTS"
        SSH_RECOVERY_ENDPOINTS="$(sort -u <<< "$SSH_RECOVERY_ENDPOINTS")"
    fi
    systemctl daemon-reload || return 1
    ssh_activation_check_precedence "$SSH_SERVICE" "$SSH_RECOVERY_SERVICE" || return 1
    if [[ "$socket_state" == 0 ]]; then
        ssh_activation_check_precedence ssh.socket "$SSH_RECOVERY_SOCKET" || return 1
    fi
    ssh_activation_check_policy "$SSH_RECOVERY_ENDPOINTS" || {
        error "Recovery endpoints do not permit safe root access; SSH was not stopped"
        return 1
    }
    # A disabled socket can still be active while the service is enabled.
    # Prepare the daemon fallback too, so that exact enable-state restoration
    # does not send the next service-only boot back to the failed endpoint.
    exec_start="$(systemctl show "$SSH_SERVICE" --property=ExecStart --value)" || return 1
    [[ "$exec_start" == *"argv[]=/usr/sbin/sshd -D \$SSHD_OPTS ;"* ]] || {
        error "Custom SSH ExecStart needs manual recovery setup; SSH was not stopped"
        return 1
    }
    environment_files="$(systemctl show "$SSH_SERVICE" --property=EnvironmentFiles --value)" || return 1
    [[ -z "$environment_files" || "$environment_files" == '/etc/default/ssh (ignore_errors=yes)' ]] || {
        error "Custom SSH EnvironmentFiles need manual recovery setup; SSH was not stopped"
        return 1
    }
    environment="$(systemctl show "$SSH_SERVICE" --property=Environment --value)" || return 1
    if [[ "$environment" == *SSHD_OPTS=* ]]; then
        error "Unit SSHD_OPTS needs manual recovery setup; SSH was not stopped"
        return 1
    fi
    if [[ -f /etc/default/ssh ]] &&
       grep -E '^[[:space:]]*SSHD_OPTS[[:space:]]*=' /etc/default/ssh |
           grep -Evq '^[[:space:]]*SSHD_OPTS=(""|'\'''\''|)[[:space:]]*(#.*)?$'; then
        error "Custom SSHD_OPTS needs manual recovery setup; SSH was not stopped"
        return 1
    fi
    mkdir -m 700 "$SSH_RECOVERY_DIR" || return 1
    while IFS= read -r endpoint; do
        printf 'ListenAddress %s\n' "$endpoint"
    done <<< "$SSH_RECOVERY_ENDPOINTS" > "$SSH_RECOVERY_DIR/sshd_config" || return 1
    if ! ssh_activation_copy_config /etc/ssh/sshd_config >> "$SSH_RECOVERY_DIR/sshd_config" ||
       ! sshd -t -f "$SSH_RECOVERY_DIR/sshd_config" ||
       ! ssh_activation_check_policy "$SSH_RECOVERY_ENDPOINTS" "$SSH_RECOVERY_DIR/sshd_config"; then
        rm -f "$SSH_RECOVERY_DIR/sshd_config"
        rmdir "$SSH_RECOVERY_DIR"
        error "Cannot prepare a policy-preserving SSH recovery; SSH was not stopped"
        return 1
    fi
}

ssh_activation_restore_enabled() {
    local unit="$1" state="$2"
    case "$state" in
        enabled) systemctl enable "$unit" ;;
        enabled-runtime)
            systemctl disable "$unit" && systemctl enable --runtime "$unit" ;;
        disabled) systemctl disable "$unit" ;;
        "") return 0 ;;
    esac
}

ssh_activation_recover() {
    local endpoint ports=""
    error "SSH activation failed. Restoring the prior listeners and boot unit states."
    systemctl stop ssh.socket "$SSH_SERVICE" 2>/dev/null || true
    if [[ "$SSH_OLD_SOCKET_ACTIVE" == 1 || "$SSH_OLD_SOCKET_ENABLED" == enabled* ]]; then
        mkdir -p "$(dirname "$SSH_RECOVERY_SOCKET")" || return 1
        {
            printf '# Managed by RidgeGuard after failed SSH activation.\n[Socket]\nListenStream=\n'
            printf 'BindIPv6Only=%s\n' "$SSH_OLD_BIND_IPV6_ONLY"
            while IFS= read -r endpoint; do
                printf 'ListenStream=%s\n' "$endpoint"
            done <<< "$SSH_OLD_ENDPOINTS"
        } > "$SSH_RECOVERY_SOCKET" || return 1
    fi
    mkdir -p "$(dirname "$SSH_RECOVERY_SERVICE")" || return 1
    printf '# Managed by RidgeGuard after failed SSH activation.\n[Service]\nExecStart=\nExecStart=/usr/sbin/sshd -D -f %s/sshd_config\n' \
        "$SSH_RECOVERY_DIR" > "$SSH_RECOVERY_SERVICE" || return 1
    systemctl daemon-reload || return 1
    ssh_activation_restore_enabled "$SSH_SERVICE" "$SSH_OLD_SERVICE_ENABLED" || return 1
    ssh_activation_restore_enabled ssh.socket "$SSH_OLD_SOCKET_ENABLED" || return 1
    # A failed candidate can consume this unit's start limit.
    systemctl reset-failed "$SSH_SERVICE" 2>/dev/null || true
    if [[ "$SOCKET_MODE" == 1 || "$SSH_OLD_SOCKET_ACTIVE" == 1 ]]; then
        systemctl reset-failed ssh.socket 2>/dev/null || true
    fi
    if [[ "$SSH_OLD_SOCKET_ACTIVE" == 1 ]]; then
        systemctl start ssh.socket || return 1
    fi
    if [[ "$SSH_OLD_SERVICE_ACTIVE" == 1 ]]; then
        systemctl start "$SSH_SERVICE" || return 1
    fi
    while IFS= read -r endpoint; do
        ports+="$(ssh_listen_endpoint_port "$endpoint")"$'\n'
    done <<< "$SSH_OLD_ENDPOINTS"
    ssh_ports_listening "${ports%$'\n'}" || return 1
    SOCKET_MODE="$SSH_OLD_SOCKET_ACTIVE" ssh_activation_endpoints_ready "$SSH_OLD_ENDPOINTS" || return 1
    if [[ "$SSH_OLD_SERVICE_ACTIVE" == 1 ]]; then
        systemctl is-active --quiet "$SSH_SERVICE" || return 1
    fi
    error "Prior SSH listeners restored. Recovery files remain in /etc for the next boot."
    error "Review $SSH_RECOVERY_DIR and the managed unit override before retrying."
}

ssh_activation_discard() {
    rm -f "$SSH_RECOVERY_DIR/sshd_config"
    rmdir "$SSH_RECOVERY_DIR"
}
