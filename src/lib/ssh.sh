#!/usr/bin/env bash
# Source after common.sh. All checks are read-only unless named otherwise.

ssh_valid_port() {
    [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

ssh_valid_ipv4() {
    local address="$1" octet
    local -a octets
    [[ "$address" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    IFS=. read -r -a octets <<< "$address"
    for octet in "${octets[@]}"; do
        [[ ${#octet} -le 3 ]] && (( 10#$octet <= 255 )) || return 1
    done
}

ssh_valid_ipv6() {
    local address="$1" suffix compressed=0 group
    local -a groups
    if [[ "$address" == *%* ]]; then
        suffix="${address#*%}"
        [[ "$suffix" =~ ^[a-zA-Z0-9_.-]+$ ]] || return 1
        address="${address%%%*}"
    fi
    [[ "$address" == *:* && "$address" != *:::* ]] || return 1
    if [[ "$address" == *.* ]]; then
        ssh_valid_ipv4 "${address##*:}" || return 1
        address="${address%:*}:0:0"
    fi
    if [[ "$address" == *::* ]]; then
        compressed=1
        suffix="${address#*::}"
        [[ "$suffix" != *::* ]] || return 1
    else
        [[ "$address" != :* && "$address" != *: ]] || return 1
    fi
    IFS=: read -r -a groups <<< "$address"
    local count=0
    for group in "${groups[@]}"; do
        [[ -n "$group" ]] || continue
        [[ "$group" =~ ^[a-fA-F0-9]{1,4}$ ]] || return 1
        count=$((count + 1))
    done
    if [[ "$compressed" == 1 ]]; then
        (( count < 8 ))
    else
        (( count == 8 ))
    fi
}

ssh_listen_endpoint_port() {
    local endpoint="$1" host port
    if [[ "$endpoint" =~ ^\[([^][]+)\]:([0-9]+)$ ]]; then
        host="${BASH_REMATCH[1]}" port="${BASH_REMATCH[2]}"
        ssh_valid_ipv6 "$host" || return 1
    elif [[ "$endpoint" =~ ^([^:]+):([0-9]+)$ ]]; then
        host="${BASH_REMATCH[1]}" port="${BASH_REMATCH[2]}"
        [[ "$host" == '*' ]] || ssh_valid_ipv4 "$host" || return 1
    else
        return 1
    fi
    ssh_valid_port "$port" || return 1
    printf '%s\n' "$((10#$port))"
}

ssh_configured_endpoints() {
    local config endpoints endpoint
    config="$(sshd -T)" || { error "Cannot read effective SSH configuration"; return 1; }
    endpoints="$(awk '$1 == "listenaddress" {if (NF != 2) exit 1; print $2}' <<< "$config")" ||
        { error "Invalid configured SSH listener"; return 1; }
    [[ -n "$endpoints" ]] || { error "SSH configuration has no listeners"; return 1; }
    while IFS= read -r endpoint; do
        ssh_listen_endpoint_port "$endpoint" >/dev/null ||
            { error "Invalid configured SSH listener"; return 1; }
    done <<< "$endpoints"
    printf '%s\n' "$endpoints" | sort -u
}

ssh_configured_ports() {
    local endpoints endpoint ports="" port
    endpoints="$(ssh_configured_endpoints)" || return 1
    while IFS= read -r endpoint; do
        port="$(ssh_listen_endpoint_port "$endpoint")" || return 1
        ports+="${ports:+$'\n'}$port"
    done <<< "$endpoints"
    printf '%s\n' "$ports" | sort -nu
}

ssh_unit_installed() {
    local state
    state="$(systemctl show "$1" --property=LoadState --value)" || return 2
    [[ "$state" == loaded ]]
}

ssh_required_ports() {
    local ports client client_port server server_port extra listens endpoint port socket_state
    ports="$(ssh_configured_ports)" || return 1
    if [[ -n "${SSH_CONNECTION:-}" ]]; then
        read -r client client_port server server_port extra <<< "$SSH_CONNECTION"
        if [[ -z "$client" || -z "$server" || -n "$extra" ]] ||
           ! ssh_valid_port "$client_port" || ! ssh_valid_port "$server_port"; then
            error "Invalid SSH_CONNECTION"; return 1
        fi
        ports+=$'\n'"$server_port"
    fi
    socket_state=0
    ssh_unit_installed ssh.socket || socket_state=$?
    if [[ "$socket_state" == 2 ]]; then
        error "Cannot inspect SSH socket unit"; return 1
    fi
    if [[ "$socket_state" == 0 ]] && systemctl is-active --quiet ssh.socket; then
        listens="$(systemctl show ssh.socket --property=Listen --value)" || return 1
        # systemd renders each entry as "address:port (Stream)".
        [[ -n "$listens" ]] || { error "Active SSH socket has no listeners"; return 1; }
        while [[ -n "$listens" ]]; do
            if [[ "$listens" =~ ^([^[:space:]]+)[[:space:]]+\(Stream\)([[:space:]]|$) ]]; then
                endpoint="${BASH_REMATCH[1]}"
                listens="${listens:${#BASH_REMATCH[0]}}"
                listens="${listens#"${listens%%[![:space:]]*}"}"
            else
                error "Cannot parse SSH socket listeners"; return 1
            fi
            port="${endpoint##*:}"
            ssh_valid_port "$port" || { error "Invalid SSH socket port"; return 1; }
            ports+=$'\n'"$port"
        done
    fi
    printf '%s\n' "$ports" | awk '{print $1 + 0}' | sort -nu
}

# Parse only documented OpenSSH absolute dates. Compare the formatted result
# to reject calendar normalization. Z/UTC suffixes mean UTC; otherwise use TZ.
ssh_key_expiry_epoch() {
    local value="$1" digits iso parsed epoch formatted utc=0
    case "$value" in
        *[zZ]) utc=1; value="${value%?}" ;;
        *[uU][tT][cC]) utc=1; value="${value%???}" ;;
    esac
    [[ "$value" =~ ^[0-9]{8}([0-9]{4}|[0-9]{6})?$ ]] || return 1
    digits="${value}000000"
    digits="${digits:0:14}"
    iso="${digits:0:4}-${digits:4:2}-${digits:6:2} ${digits:8:2}:${digits:10:2}:${digits:12:2}"
    if [[ "$utc" == 1 ]]; then
        parsed="$(date -u -d "$iso" '+%s %Y%m%d%H%M%S' 2>/dev/null)" || return 1
    else
        parsed="$(date -d "$iso" '+%s %Y%m%d%H%M%S' 2>/dev/null)" || return 1
    fi
    read -r epoch formatted <<< "$parsed"
    [[ "$epoch" =~ ^[0-9]+$ && "$formatted" == "$digits" ]] && (( epoch > 0 )) || return 1
    printf '%s\n' "$epoch"
}

ssh_known_key_type() {
    case "$1" in
        ssh-rsa|ssh-dss|ssh-ed25519|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|\
        sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com|\
        ssh-rsa-cert-v01@openssh.com|ssh-dss-cert-v01@openssh.com|ssh-ed25519-cert-v01@openssh.com|\
        ecdsa-sha2-nistp256-cert-v01@openssh.com|ecdsa-sha2-nistp384-cert-v01@openssh.com|\
        ecdsa-sha2-nistp521-cert-v01@openssh.com|sk-ssh-ed25519-cert-v01@openssh.com|\
        sk-ecdsa-sha2-nistp256-cert-v01@openssh.com) return 0 ;;
        *) return 1 ;;
    esac
}

ssh_key_permit_valid() {
    local name="$1" value="$2" host="" port service service_port
    if [[ "$name" == permitlisten && "$value" != *:* ]]; then
        host='*'
        port="$value"
    elif [[ "$value" =~ ^\[([^][]+)\]:([^:]+)$ ]]; then
        host="${BASH_REMATCH[1]}" port="${BASH_REMATCH[2]}"
        ssh_valid_ipv6 "$host" || return 1
    elif [[ "$value" =~ ^([^:[:space:]]+):([^:]+)$ ]]; then
        host="${BASH_REMATCH[1]}" port="${BASH_REMATCH[2]}"
        [[ "$host" =~ ^[a-zA-Z0-9_.*%-]+$ ]] || return 1
    else
        return 1
    fi
    (( ${#host} <= 1024 )) || return 1
    [[ "$port" == '*' ]] && return 0
    ssh_valid_port "$port" && return 0
    # OpenSSH also accepts TCP service names. getent is already required for
    # the root shadow check; do not infer or invent a port for unknown names.
    [[ "$port" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ && "$port" == *[!0-9]* ]] || return 1
    service="$(getent services "$port/tcp" 2>/dev/null)" || return 1
    service_port="$(awk 'NR == 1 {print $2}' <<< "$service")"
    [[ "$service_port" == */tcp ]] || return 1
    ssh_valid_port "${service_port%/tcp}"
}

ssh_key_from_valid() {
    local value="$1" pattern address bits
    local -a patterns
    [[ -n "$value" && "$value" != ,* && "$value" != *, && "$value" != *,,* ]] || return 1
    IFS=, read -r -a patterns <<< "$value"
    for pattern in "${patterns[@]}"; do
        pattern="${pattern#!}"
        [[ "$pattern" =~ ^[a-zA-Z0-9_.*?:%/-]+$ ]] || return 1
        if [[ "$pattern" == */* ]]; then
            address="${pattern%/*}" bits="${pattern##*/}"
            [[ "$bits" =~ ^[0-9]{1,3}$ ]] || return 1
            if [[ "$address" == *:* ]]; then
                ssh_valid_ipv6 "$address" && (( 10#$bits <= 128 )) || return 1
            else
                ssh_valid_ipv4 "$address" && (( 10#$bits <= 32 )) || return 1
            fi
        fi
    done
}

# Return 1/0 on stdout for usable/restricted-or-expired. A nonzero exit means
# malformed options. Never evaluate shell text or print option values.
ssh_key_options_status() {
    local rest="$1" now="$2" token name value has_value closed seen="," usable=1 expiry
    rest="${rest#"${rest%%[![:space:]]*}"}"
    token="${rest%%[[:space:]]*}"
    if ! ssh_known_key_type "$token"; then
        while true; do
            [[ "$rest" =~ ^([a-zA-Z0-9-]+) ]] || return 1
            token="${BASH_REMATCH[1]}"
            rest="${rest:${#token}}"
            name="$(printf '%s' "$token" | LC_ALL=C tr '[:upper:]' '[:lower:]')"
            has_value=0 value=""
            if [[ "$rest" == =* ]]; then
                has_value=1
                rest="${rest:1}"
                [[ "$rest" == \"* ]] || return 1
                rest="${rest:1}" closed=0
                while [[ -n "$rest" ]]; do
                    if [[ "${rest:0:2}" == '\"' ]]; then
                        value+='"'
                        rest="${rest:2}"
                    elif [[ "$rest" == \"* ]]; then
                        rest="${rest:1}" closed=1
                        break
                    else
                        value+="${rest:0:1}"
                        rest="${rest:1}"
                    fi
                done
                [[ "$closed" == 1 ]] || return 1
            fi
            case "$name" in
                restrict|cert-authority|port-forwarding|no-port-forwarding|agent-forwarding|no-agent-forwarding|\
                x11-forwarding|no-x11-forwarding|touch-required|no-touch-required|verify-required|no-verify-required|\
                pty|no-pty|user-rc|no-user-rc)
                    [[ "$has_value" == 0 ]] || return 1
                    [[ "$name" != cert-authority ]] || usable=0 ;;
                command|from|principals|expiry-time|environment|permitopen|permitlisten|tunnel)
                    [[ "$has_value" == 1 ]] || return 1
                    case "$name" in
                        command|from|principals)
                            [[ "$seen" != *",$name,"* ]] || return 1
                            seen+="$name,"
                            usable=0 ;;
                    esac
                    case "$name" in
                        from) ssh_key_from_valid "$value" || return 1 ;;
                        expiry-time)
                            expiry="$(ssh_key_expiry_epoch "$value")" || return 1
                            (( now < expiry )) || usable=0 ;;
                        environment) [[ "$value" =~ ^[a-zA-Z0-9_]+= ]] || return 1 ;;
                        permitopen|permitlisten) ssh_key_permit_valid "$name" "$value" || return 1 ;;
                        tunnel)
                            [[ "$value" =~ ^[aA][nN][yY]$ ]] ||
                                { [[ "$value" =~ ^[0-9]{1,10}$ ]] && (( 10#$value <= 2147483645 )); } || return 1 ;;
                    esac ;;
                *) return 1 ;;
            esac
            if [[ "$rest" == ,* ]]; then
                rest="${rest:1}"
                [[ -n "$rest" && ! "$rest" =~ ^[[:space:]] ]] || return 1
            elif [[ "$rest" =~ ^[[:space:]] ]]; then
                rest="${rest#"${rest%%[![:space:]]*}"}"
                break
            else
                return 1
            fi
        done
    fi
    token="${rest%%[[:space:]]*}"
    ssh_known_key_type "$token" || return 1
    # Certificate contents can impose more constraints. Do not count a
    # certificate or a CA blob as proof of general administrative access.
    [[ "$token" != *-cert-* ]] || usable=0
    printf '%s\n' "$usable"
}

# Validate every line and require at least one usable administrative key.
# ssh-keygen alone ignores unknown options and can skip invalid file lines.
ssh_validate_key_file() {
    local file="$1" line count=0 usable=0 temporary status now
    [[ -f "$file" && ! -L "$file" && -s "$file" ]] ||
        { error "SSH public key file is missing or unsafe"; return 1; }
    temporary="$(mktemp)" || return 1
    chmod 600 "$temporary" || { rm -f "$temporary"; return 1; }
    now="$(date +%s)" || { rm -f "$temporary"; return 1; }
    [[ "$now" =~ ^[0-9]+$ ]] || { rm -f "$temporary"; return 1; }
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
        status="$(ssh_key_options_status "$line" "$now")" || {
            rm -f "$temporary"
            error "SSH public key file contains unknown or malformed key options"
            return 1
        }
        printf '%s\n' "$line" > "$temporary"
        if ! ssh-keygen -l -f "$temporary" >/dev/null 2>&1; then
            rm -f "$temporary"
            error "SSH public key file contains an invalid key"
            return 1
        fi
        count=$((count + 1))
        usable=$((usable + status))
    done < "$file"
    rm -f "$temporary"
    (( count > 0 )) || { error "SSH public key file contains no keys"; return 1; }
    (( usable > 0 )) || {
        error "Root SSH needs an unexpired administrative key without command, source, principal, or certificate restrictions"
        return 1
    }
}

ssh_safe_root_path() {
    local path="$1" metadata uid mode
    [[ ! -L "$path" ]] || { error "Unsafe symlink in root SSH path"; return 1; }
    metadata="$(stat -c '%u %a' "$path")" || return 1
    read -r uid mode <<< "$metadata"
    if [[ "$uid" != 0 || ! "$mode" =~ ^[0-7]{3,4}$ ]] ||
       (( (8#$mode & 0022) != 0 )); then
        error "Root SSH path must be root-owned and not writable by others"
        return 1
    fi
}

ssh_validate_root_keys() {
    [[ -d /root && -d /root/.ssh ]] || { error "Root SSH directory is missing"; return 1; }
    ssh_safe_root_path /root &&
        ssh_safe_root_path /root/.ssh &&
        ssh_safe_root_path /root/.ssh/authorized_keys &&
        ssh_validate_key_file /root/.ssh/authorized_keys
}

ssh_check_root_account() {
    local shadow name password last min max warn_days inactive expiry rest today seconds
    shadow="$(getent shadow root)" || { error "Cannot read root account dates"; return 1; }
    [[ "$shadow" != *$'\n'* ]] || return 1
    [[ "${shadow//[^:]/}" == '::::::::' ]] ||
        { error "Cannot parse root account dates"; return 1; }
    IFS=: read -r name password last min max warn_days inactive expiry rest <<< "$shadow"
    [[ "$name" == root ]] || return 1
    for rest in "$last" "$min" "$max" "$warn_days" "$inactive" "$expiry"; do
        [[ -z "$rest" || "$rest" =~ ^[0-9]{1,9}$ ]] ||
            { error "Cannot parse root account dates"; return 1; }
    done
    seconds="$(date +%s)" || return 1
    [[ "$seconds" =~ ^[0-9]+$ ]] || return 1
    today=$(( seconds / 86400 ))
    if { [[ -n "$last" ]] && (( 10#$last == 0 )); } ||
       { [[ -n "$expiry" ]] && (( today >= 10#$expiry )); } ||
       { [[ -n "$last" && -n "$max" ]] &&
         (( today > 10#$last + 10#$max )); }; then
        error "Root account expiry or password-change policy blocks SSH access"
        return 1
    fi
    # A locked password is valid for public-key access with UsePAM yes.
    if [[ "$password" == '!'* ]]; then
        [[ "${1:-}" == yes ]] ||
            { error "Locked root password requires UsePAM yes for key access"; return 1; }
    fi
}

ssh_check_root_access() {
    local client client_port server server_port extra endpoints endpoint local_address port
    ssh_validate_root_keys || return 1
    if [[ "${1:-}" == --pending-hardening ]]; then
        # Module 03 sets PAM and key policy. Do not require its old settings.
        ssh_check_root_account yes
        return $?
    fi
    client=127.0.0.1
    server=""
    if [[ -n "${SSH_CONNECTION:-}" ]]; then
        read -r client client_port server server_port extra <<< "$SSH_CONNECTION"
        if [[ -z "$client" || -z "$server" || -n "$extra" ]] ||
           ! ssh_valid_port "$client_port" || ! ssh_valid_port "$server_port"; then
            error "Invalid SSH_CONNECTION"; return 1
        fi
    fi
    endpoints="$(ssh_configured_endpoints)" || return 1
    while IFS= read -r endpoint; do
        port="$(ssh_listen_endpoint_port "$endpoint")" || return 1
        if [[ "$endpoint" == \[* ]]; then
            local_address="${endpoint#\[}"
            local_address="${local_address%\]:*}"
        else
            local_address="${endpoint%:*}"
        fi
        case "$local_address" in
            0.0.0.0)
                if ssh_valid_ipv4 "$server"; then local_address="$server"; else local_address=127.0.0.1; fi ;;
            ::)
                if ssh_valid_ipv6 "$server"; then local_address="$server"; else local_address=::1; fi ;;
            '*')
                if ssh_valid_ipv4 "$server" || ssh_valid_ipv6 "$server"; then
                    local_address="$server"
                else
                    local_address=127.0.0.1
                fi ;;
        esac
        ssh_check_root_policy "$client" "$local_address" "$port" || return 1
    done <<< "$endpoints"
}

ssh_check_root_policy() {
    local client="$1" server="$2" server_port="$3" config context
    context="user=root,host=$client,addr=$client,laddr=$server,lport=$server_port"
    config="$(sshd -T -C "$context")" || { error "Cannot check root SSH policy"; return 1; }
    if ! grep -qx 'pubkeyauthentication yes' <<< "$config" ||
       ! grep -Eq '^permitrootlogin (yes|prohibit-password|without-password)$' <<< "$config" ||
       ! grep -Eq '^authorizedkeysfile (.* )?(/root/\.ssh/authorized_keys|\.ssh/authorized_keys|%h/\.ssh/authorized_keys)( |$)' <<< "$config"; then
        error "SSH policy does not permit the root authorized_keys path"
        return 1
    fi
    if grep -Eq '^(allowusers|denyusers|allowgroups|denygroups) ' <<< "$config"; then
        # Do not weaken access restrictions or guess at user@host/glob rules.
        # A plain root AllowUsers entry without other restrictions is provable.
        if grep -Eq '^(denyusers|allowgroups|denygroups) ' <<< "$config" ||
           ! grep -Eq '^allowusers (.* )?root( |$)' <<< "$config"; then
            error "SSH user/group restrictions need review before root access is safe"
            return 1
        fi
    fi
    if grep '^authenticationmethods ' <<< "$config" |
       grep -Evq '^authenticationmethods (any|publickey)$'; then
        error "SSH requires authentication beyond a single public key"; return 1
    fi
    ssh_check_root_account "$(awk '$1 == "usepam" {print $2}' <<< "$config")"
}

# Verify each configured TCP port. Callers bound retries, not this function.
ssh_ports_listening() {
    local ports="$1" listeners port
    listeners="$(ss -H -ltn)" || return 1
    while IFS= read -r port; do
        ssh_valid_port "$port" || return 1
        awk -v port="$port" '$1 == "LISTEN" {n=split($4,a,":"); if (a[n] == port) found=1}
            END {exit !found}' <<< "$listeners" || return 1
    done <<< "$ports"
}
