#!/usr/bin/env bash
# Check the resolved action parameters, not the generated configuration text.
fail2ban_check_ssh_ports() {
    local required="$1" dump_file="$2"
    python3 - "$required" "$dump_file" <<'PY'
import ast
import re
import socket
import sys


def port_ranges(value):
    ranges = []
    for token in value.split(","):
        token = token.strip()
        if re.fullmatch(r"[0-9]+(?::[0-9]+)?", token):
            bounds = [int(part) for part in token.split(":")]
            start, end = bounds[0], bounds[-1]
        else:
            start = end = socket.getservbyname(token, "tcp")
        if not 1 <= start <= end <= 65535:
            raise ValueError("invalid port")
        ranges.append((start, end))
    return ranges


def check_ports(value, required):
    ranges = port_ranges(value)
    if not all(any(start <= port <= end for start, end in ranges)
               for port in required):
        raise ValueError("conflicting action ports")


def check_protocol(value):
    protocols = value.split(",")
    if "tcp" not in protocols or any(p not in {"tcp", "udp"} for p in protocols):
        raise ValueError("unsupported action protocol")


def check_selector(name, action, required):
    # Trust packaged command bodies, but not configurable rule selectors.
    # Check the expanded selector: type/match/pre-rule can disappear from Init.
    if action.get("type", "multiport") != "multiport":
        raise ValueError("unsupported action mode")
    if action.get("application", "") or action.get("pre-rule", ""):
        raise ValueError("unsupported action selector")
    lines = action["actionstart"].splitlines()
    loops = [i for i, line in enumerate(lines) if line.startswith("for proto ")]
    if len(loops) != 1:
        raise ValueError("unsupported protocol loop")
    index = loops[0]
    loop = re.fullmatch(
        r"for proto in \$\(echo '([^']+)' \| sed 's/,/ /g'\); do", lines[index])
    if not loop or index + 2 != len(lines) - 1 or lines[-1] != "done":
        raise ValueError("unsupported protocol loop")
    check_protocol(loop[1])
    selector = lines[index + 1]
    if name == "nftables":
        if (action.get("chain_type") != "filter" or
                action.get("chain_hook") != "input" or
                action.get("table_family") != "inet"):
            raise ValueError("unsupported nftables placement")
        verdict = action["blocktype"]
        if verdict not in {"drop", "reject", "reject with icmpx type port-unreachable",
                           "reject with icmpx type host-unreachable"}:
            raise ValueError("unsupported nftables verdict")
        table = action["table"]
        # The jail's chain parameter can be <known/chain>. Read the actual chain.
        chain_line = re.fullmatch(
            r"nft -- add chain inet " + re.escape(table) +
            r" ([A-Za-z0-9_-]+) \\\{ type filter hook input priority -?[0-9]+ \\; \\\}",
            lines[index - 2] if index >= 2 else "")
        if not chain_line:
            raise ValueError("unsupported nftables chain")
        pattern = (
            re.escape(f"nft add rule inet {table} {chain_line[1]} ") +
            r"\$proto dport \\\{ \$\(echo '([^']+)' \| sed s/:/-/g\) \\\} " +
            re.escape("<addr_family> saddr @<addr_set> " + verdict))
        match = re.fullmatch(pattern, selector)
        if not match:
            raise ValueError("unsupported nftables selector")
        check_ports(match[1], required)
        if action["actionban"] != (
                f"nft add element inet {table} <addr_set> \\{{ <ip> \\}}"):
            raise ValueError("unsupported nftables ban")
    else:
        verdict = action["blocktype"]
        if verdict not in {"DROP", "REJECT",
                           "REJECT --reject-with icmp-port-unreachable",
                           "REJECT --reject-with icmp6-port-unreachable"}:
            raise ValueError("unsupported iptables verdict")
        if action.get("returntype") != "RETURN":
            raise ValueError("unsupported iptables return")
        rule = r"INPUT -p \$proto -m multiport --dports ([^ ]+) -j (f2b-[A-Za-z0-9_-]+)"
        match = re.fullmatch(
            r"\{ <iptables> -C " + rule +
            r" >/dev/null 2>&1; \} \|\| \{ <iptables> -I " +
            r"INPUT -p \$proto -m multiport --dports \1 -j \2; \}", selector)
        if not match:
            raise ValueError("unsupported iptables selector")
        check_ports(match[1], required)
        if action["actionban"] != f"<iptables> -I {match[2]} 1 -s <ip> -j <blocktype>":
            raise ValueError("unsupported iptables ban")


try:
    required = {int(port) for port in sys.argv[1].split(",")}
    if not required or any(not 1 <= port <= 65535 for port in required):
        raise ValueError("invalid required ports")
    actions = {}
    enabled = False
    with open(sys.argv[2], encoding="utf-8") as stream:
        for line in stream:
            if not line.strip():
                continue
            command = ast.literal_eval(line)
            if not isinstance(command, list):
                raise ValueError("invalid configuration dump")
            if command[:2] == ["add", "sshd"]:
                enabled = True
            elif command[:3] == ["multi-set", "sshd", "action"]:
                actions.setdefault(command[3], {}).update(command[4])
            elif command[:3] == ["set", "sshd", "action"]:
                actions.setdefault(command[3], {})[command[4]] = command[5]
    checked = 0
    for name, action in actions.items():
        # Only these packaged firewall actions use the checked port selector.
        # Notification and application-profile actions can expose unused ports.
        if name not in {"nftables", "iptables-multiport"} or action.get("actname") != name:
            continue
        check_protocol(action["protocol"])
        check_ports(action["port"], required)
        for key, value in action.items():
            # Conditional parameters can replace the IPv6 action values.
            if key == "protocol" or key.startswith("protocol?"):
                check_protocol(value)
            if key == "port" or key.startswith("port?"):
                check_ports(value, required)
        check_selector(name, action, required)
        conditions = {key.split("?", 1)[1] for key in action if "?" in key}
        for condition in conditions:
            effective = dict(action)
            for key, value in action.items():
                if key.endswith("?" + condition):
                    effective[key.split("?", 1)[0]] = value
            check_selector(name, effective, required)
        checked += 1
    if not enabled or not checked:
        raise ValueError("cannot establish SSH action ports")
except (OSError, ValueError, TypeError, SyntaxError, IndexError, KeyError, AttributeError):
    # Do not print the dump. Custom actions can contain credentials.
    sys.exit(1)
PY
}
