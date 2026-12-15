#!/usr/bin/env python3
"""Emit the critical fields of packaged multiport action dumps."""
import sys


ports = sys.argv[1]
protocol = sys.argv[2] if len(sys.argv) > 2 else "tcp"
name = sys.argv[3] if len(sys.argv) > 3 else "nftables"
loop = f"for proto in $(echo '{protocol}' | sed 's/,/ /g'); do"
action = {"actname": name, "port": ports, "protocol": protocol}
if name == "nftables":
    action.update(
        table="f2b-table", table_family="inet", chain_type="filter",
        chain_hook="input", blocktype="reject",
        actionstart=(
            "nft add table inet f2b-table\n"
            "nft -- add chain inet f2b-table f2b-chain "
            "\\{ type filter hook input priority -1 \\; \\}\n"
            "nft add set inet f2b-table <addr_set> \\{ type <addr_type>\\; \\}\n"
            f"{loop}\n"
            "nft add rule inet f2b-table f2b-chain $proto dport "
            f"\\{{ $(echo '{ports}' | sed s/:/-/g) \\}} "
            "<addr_family> saddr @<addr_set> reject\n"
            "done"),
        actionban="nft add element inet f2b-table <addr_set> \\{ <ip> \\}")
else:
    rule = f"INPUT -p $proto -m multiport --dports {ports} -j f2b-sshd"
    action.update(
        blocktype="REJECT --reject-with icmp-port-unreachable", returntype="RETURN",
        actionstart=(
            "{ <iptables> -C f2b-sshd -j RETURN >/dev/null 2>&1; } || "
            "{ <iptables> -N f2b-sshd || true; <iptables> -A f2b-sshd -j RETURN; }\n"
            f"{loop}\n"
            f"{{ <iptables> -C {rule} >/dev/null 2>&1; }} || "
            f"{{ <iptables> -I {rule}; }}\n"
            "done"),
        actionban="<iptables> -I f2b-sshd 1 -s <ip> -j <blocktype>")
print(repr(["add", "sshd", "systemd"]))
print(repr(["multi-set", "sshd", "action", name, list(action.items())]))
