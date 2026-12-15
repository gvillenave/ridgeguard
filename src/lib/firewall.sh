#!/usr/bin/env bash
# Source after common.sh. These checks do not change firewall policy.

# Inspect standard UFW command output, not shell code. Unknown destination
# names need manual review. Source, address family, interface, and rule order
# do not excuse an overlapping deny: this is deliberately conservative.
ufw_rules_conflict() {
    local port="$1" format="$2"
    awk -v port="$port" -v format="$format" '
        function overlaps(value, count, items, bounds, i) {
            sub(/\/tcp$/, "", value)
            if (value ~ /\/udp$/) return 0
            if (value !~ /^[0-9,:]+$/) return 1
            count = split(value, items, ",")
            for (i = 1; i <= count; i++) {
                if (items[i] ~ /:/) {
                    split(items[i], bounds, ":")
                    if (port >= bounds[1] && port <= bounds[2]) return 1
                } else if (items[i] + 0 == port) return 1
            }
            return 0
        }
        format == "added" {
            if ($0 ~ /^[[:space:]]*$/ || $0 ~ /^#/ ||
                $0 ~ /^Added user rules/ || $0 ~ /^[[:space:]]*\(None\)[[:space:]]*$/) next
            if ($1 != "ufw") { conflict = 1; next }
            if ($2 == "route") next
            # The action follows ufw. Comment words are never actions.
            if ($2 != "deny" && $2 != "reject") next
            action = 2
            if ($(action + 1) == "out") next
            destination = ""; protocol = ""; have_to = 0
            for (i = action + 1; i <= NF; i++) {
                if ($i == "comment") break
                if ($i == "proto") protocol = $(i + 1)
                if ($i == "to") have_to = 1
                if ($i == "port" && have_to) destination = $(i + 1)
            }
            if (protocol == "udp") next
            # Simple form: ufw deny [in] 2222/tcp.
            i = action + 1
            if ($i == "in") i++
            if (!have_to && $i != "from" && $i != "on" && $i != "proto")
                destination = $i
            if (destination == "" || overlaps(destination)) conflict = 1
            next
        }
        format == "status" {
            for (i = 1; i <= NF; i++) {
                if ($i == "#") break
                if ($i != "DENY" && $i != "REJECT") continue
                if ($(i + 1) == "OUT" || $(i + 1) == "FWD") next
                if (overlaps($1)) conflict = 1
                next
            }
        }
        END { exit !conflict }
    '
}

ufw_check_ssh_conflicts() {
    local ports="$1" added port
    # Unlike status, show added includes saved rules while UFW is inactive.
    if ! added="$(LC_ALL=C ufw show added)"; then
        error "Cannot inspect saved UFW rules; leaving UFW unchanged"
        return 1
    fi
    while IFS= read -r port; do
        if ufw_rules_conflict "$port" added <<< "$added"; then
            error "UFW deny/reject conflicts with SSH port $port or needs manual review; leaving UFW unchanged"
            return 1
        fi
    done <<< "$ports"
}

ufw_allows_port() {
    local port="$1" need_v6=0
    # A global IPv4 allow is the minimum proof. Also require IPv6 when a
    # listener or the current SSH connection uses it. This can refuse a
    # deliberate IPv6-only SSH policy; it never infers IPv4 from a v6 rule.
    if awk -v port="$port" '
        $4 ~ (":" port "$") {
            address = $4
            sub(/:[^:]*$/, "", address)
            if (address ~ /:/ || address == "*") found = 1
        }
        END { exit !found }
    ' <<< "${LISTENERS:-}"; then
        need_v6=1
    fi
    if [[ "${SSH_CONNECTION:-}" == *:* ]]; then
        local server_port
        read -r _ _ _ server_port _ <<< "$SSH_CONNECTION"
        [[ "$server_port" != "$port" ]] || need_v6=1
    fi
    ufw_rules_conflict "$port" status <<< "$UFW_STATUS" && return 1
    # Check saved rules too. A later global allow must not mask a source deny.
    [[ "${UFW_ADDED_OK:-0}" == 1 ]] || return 1
    ufw_rules_conflict "$port" added <<< "$UFW_ADDED" && return 1
    awk -v port="$port/tcp" -v need_v6="$need_v6" '
        $1 == port {
            i = 2; family = 4
            if ($i == "(v6)") { family = 6; i++ }
            if ($i != "ALLOW") next
            i++
            if ($i == "IN") i++
            if ($i != "Anywhere") next
            i++
            if (family == 6 && $i == "(v6)") i++
            if (i <= NF && $i != "#") next
            if (family == 4) v4 = 1
            else v6 = 1
        }
        END { exit !(v4 && (!need_v6 || v6)) }
    ' <<< "$UFW_STATUS"
}
