# RidgeGuard

Automated toolset for bootstrapping a fresh Ubuntu 26.04 server with security hardening and Docker (rootful by default, rootless optional). It prepares the server for a PaaS manager such as Coolify.

## What It Does

| Step | Module | Description |
|------|--------|-------------|
| 01 | system-update | Runs `apt update && apt upgrade` |
| 02 | ssh-key-setup | Validates root keys and repairs key file permissions; prompts if no key exists |
| 03 | ssh-hardening | Disables password and keyboard-interactive auth, retains PAM, allows root keys |
| 04 | ufw-setup | Allows required SSH ports before deny-by-default, plus ports 80 and 443 |
| 05 | ufw-docker-rules | Adds Docker-compatible iptables rules to UFW |
| 06 | fail2ban | Installs fail2ban with SSH jail protection |
| 07 | sysctl-hardening | Hardens kernel network parameters (SYN cookies, anti-spoofing, etc.) |
| 08 | unattended-upgrades | Enables automatic Ubuntu security updates |
| 09 | logwatch | Installs logwatch (postfix bound to loopback) and auditd for log monitoring |
| 10 | ssh-restart | Checks root access, updates SSH listeners, and ensures SSH starts at boot |
| 11 | docker-user | Creates a `docker` user with sudo privileges |
| 12 | docker-engine | Installs Docker Engine in rootful (default) or rootless mode, or skips it |
| 13 | lazydocker | *(optional)* Installs lazydocker for terminal-based container management |
| 14 | dokploy | *(optional)* Installs Dokploy self-hosted PaaS |
| 15 | verify | Checks services and access prerequisites; returns failure if a check fails |

## Prerequisites

- Fresh Ubuntu 26.04 LTS (or later) server. Other releases are refused unless `RIDGEGUARD_ALLOW_UNSUPPORTED_OS=1` is set.
- Root privileges through sudo or root login
- Active SSH connection recommended. Console use requires unconditional SSH policy.

## Installation

### From .deb package

Download the latest `.deb` from [GitHub Releases](https://github.com/cedarcipher/ridgeguard/releases) and install:

```bash
sudo dpkg -i ridgeguard_*.deb
sudo env SSH_CONNECTION="$SSH_CONNECTION" ridgeguard
```

### From source

```bash
git clone https://github.com/cedarcipher/ridgeguard.git
cd ridgeguard/src
sudo env SSH_CONNECTION="$SSH_CONNECTION" bash setup.sh
```

## Quick Start

```bash
sudo env SSH_CONNECTION="$SSH_CONNECTION" bash setup.sh
```

The default setup installs rootful Docker. The script asks whether to install the optional tools (Dokploy, lazydocker). Both default to "no". Without a TTY, both are skipped. Flags override the prompts:

```bash
sudo env SSH_CONNECTION="$SSH_CONNECTION" bash setup.sh --dokploy --lazydocker
sudo env SSH_CONNECTION="$SSH_CONNECTION" bash setup.sh --no-dokploy --no-lazydocker
```

### Prepare a server for Coolify

```bash
sudo env SSH_CONNECTION="$SSH_CONNECTION" bash setup.sh --coolify
```

Then install Coolify with its official installer. `--coolify` does this:

- Forces rootful Docker (Coolify does not support rootless Docker).
- Opens ports 8000, 6001 and 6002 (dashboard, realtime, terminal) in UFW.
- Keeps root SSH login with keys only, which Coolify uses to manage the server.
- Cannot be combined with `--dokploy`.

After you set a domain for Coolify, close the extra ports:

```bash
sudo ufw delete allow 8000/tcp
sudo ufw delete allow 6001/tcp
sudo ufw delete allow 6002/tcp
sudo ufw route delete allow proto tcp from any to any port 8080
sudo ufw route delete allow proto tcp from any to any port 6001
sudo ufw route delete allow proto tcp from any to any port 6002
```

### Docker modes

| Flag | Mode | Notes |
|------|------|-------|
| *(default)*, `--rootful` | Rootful | System-wide daemon. Needed for Coolify and Dokploy. |
| `--rootless` | Rootless | Daemon runs as the `docker` user. Not compatible with Coolify or Dokploy. |
| `--no-docker` | None | Skip Docker. Hardening only. |

You can also set `DOCKER_MODE=rootful|rootless|none` in the environment.

## Resume From a Step

If the setup was interrupted or a step failed, resume from any step:

```bash
sudo env SSH_CONNECTION="$SSH_CONNECTION" bash setup.sh --from 6
```

## Run Individual Modules

Each module can be run standalone:

```bash
sudo env SSH_CONNECTION="$SSH_CONNECTION" bash modules/04-ufw-setup.sh
```

## What Gets Configured

**Firewall (UFW):**
- Default: deny incoming, allow outgoing
- Open ports: configured SSH ports (22 by default), 80 (HTTP), 443 (HTTPS)
- Keeps the current SSH connection port and active SSH socket ports open during setup
- Docker-compatible rules via ufw-docker

**SSH (`/etc/ssh/sshd_config`):**
- Password authentication: disabled
- Public key authentication: enabled
- Keyboard-interactive authentication: disabled
- PAM: enabled for account and session controls
- Root login: allowed (key-only)

Setup applies this policy to the main configuration and standard
`/etc/ssh/sshd_config.d/*.conf` drop-ins, including `Match` overrides.
It refuses custom or nested `Include` paths before it changes any file.
Hardening and recovery refuse quoted or escaped Include paths and paths with
embedded `#`, `=`, or apostrophes, even with valid client context.
An Include comment must start after whitespace, not inside a path.
It checks the effective root policy and restores all edited files if a write
or validation fails. Root's password entry stays unchanged.

Setup validates root key content and permissions before it activates SSH changes.
It also checks authorization options and requires a currently usable
administrative key. A key with a forced command, source restriction, or
certificate-only role does not by itself prove administrative access.
Setup preserves these restrictions and stops if no suitable key remains.
The first entry for a key identity controls its eligibility. Later duplicates
cannot override an earlier restriction. Keys must also satisfy the effective
algorithm, minimum RSA size, and revocation policy on each target listener.
The validated root key file must be the first `AuthorizedKeysFile` path.
Setup refuses earlier paths because their key restrictions can take precedence.
Binary key files and server-side forced commands stop administrative setup.
Key expiry must include an explicit `Z` or `UTC` suffix. Setup does not infer
the SSH daemon's timezone from the caller's environment.
With `UseDNS yes`, setup requires a forward-confirmed client hostname.
Uncertain name resolution stops setup instead of bypassing `Match Host` rules.
Preserve the original `SSH_CONNECTION` through sudo as shown above. Setup
validates its numeric addresses and ports. It does not derive a remote client
from localhost. Without this context, setup permits only configurations with
no `Match` blocks and only the exact, unquoted
`Include /etc/ssh/sshd_config.d/*.conf` path, without nested Includes.
Client context does not bypass Include validation. Console users must review
conditional policies before setup.
It reports expired accounts and forced password changes without clearing them.
It handles both SSH socket activation and service startup at boot.
If replacement activation fails, setup restores the working listener and
returns failure.
Recovery keeps a private configuration copy under
`/etc/ssh/ridgeguard-activation-recovery` and managed SSH unit overrides for
the next boot. Review these files with console access available before a retry;
do not remove them blindly. Custom service commands, SSH options, ambiguous
Include scope, or existing recovery files stop activation before SSH is stopped.
Unit drop-ins that can override recovery also stop activation. Recovery preserves
dual-stack socket behavior across a service-only boot. Unknown or mixed IPv6
socket behavior requires manual review before activation.
Verification checks these prerequisites, but it cannot prove that your own
private key works from your network. Keep the current session open until a
second, fresh connection succeeds.

Failures in key setup, SSH hardening, UFW setup, SSH restart, or final verification
cannot be skipped. Other failed steps still make setup return failure.
Strict reverse-path filtering still requires a symmetric management route.
Review that policy before setup on multi-NIC or policy-routed hosts.

UFW setup checks saved rules even when the firewall is inactive. An inbound
deny or reject that overlaps an SSH port requires manual review. Setup does
not remove or reorder that rule. Verification requires unrestricted IPv4
allows and IPv6 allows when an IPv6 or ambiguous wildcard listener needs them.
These conservative checks can refuse valid restricted or IPv6-only policies.
They do not evaluate custom iptables/nftables rules or prove external access.

**Fail2ban:**
- SSH jail with 1h ban, 3 max retries in 10m window
- Uses systemd backend, aggressive filter mode, and matches the `sshd-session` process (OpenSSH 9.8+), so key-only failures are counted
- Checks resolved inbound firewall action ports before restart. Conflicting
  later files or action parameters stop setup. Preflight failure restores
  managed configuration and leaves the running service unchanged.
- Automatic coverage checks support standard `nftables` and `iptables-multiport`
  actions. Other actions and custom selectors require manual review.

**Kernel (sysctl):**
- SYN flood protection enabled
- ICMP redirects disabled
- Source routing disabled
- Reverse path filtering enabled
- Martian packet logging enabled

**Docker (rootful, default):**
- System-wide Docker Engine from Docker's official apt repository
- Container log rotation in `/etc/docker/daemon.json` (an existing file is not changed)
- The `docker` user joins the `docker` group
- UFW routes ports 80 and 443 to containers, so a reverse proxy (Traefik, Caddy) works

**Docker (rootless, `--rootless`):**
- Installed under the `docker` user
- System Docker daemon disabled
- Starts automatically on boot via linger
- If Docker is already installed in root mode, prompts to reinstall in rootless mode or skip

**lazydocker (optional):**
- Terminal UI for Docker, installed only on request

**Dokploy (optional):**
- Self-hosted PaaS (alternative to Heroku/Vercel/Netlify)
- Needs rootful Docker. Setup refuses `--dokploy` with `--rootless`
- Runs on Docker Swarm, deployed via official install script
- Dashboard accessible on port 3000
- UFW automatically opens port 3000 when enabled

## Post-Setup

SSH into the server as the docker user:
```bash
ssh docker@your-server-ip
```

Run Docker containers (no sudo needed in rootless mode; in rootful mode the `docker` user is in the `docker` group):
```bash
docker run --rm hello-world
docker compose up -d
```

Docker bypasses normal UFW input rules for published ports. Ridgeguard blocks inbound traffic to containers by default. To expose a container port, match the port inside the container:
```bash
sudo ufw route allow proto tcp from any to any port 8080
```

## Testing

The toolset includes four testing layers:

### Local root SSH login regression test

Run this isolated Ubuntu test from the repository root:

```bash
bash src/tests/ssh-login/run.sh
```

The test uses real SSH key authentication on container loopback. It requires
root key login to succeed after SSH hardening and a daemon restart, including
accounts with locked password entries. It also checks that other authentication
methods stay disabled. It does not expose a host port or change host accounts.
It restarts the SSH daemon, not the host. The script removes its test container
and image tag after the test.

An unexpected login result makes the test fail.

### Local SSH boot regression test

```bash
bash src/tests/ssh-boot/run.sh
```

This test needs privileged Docker containers with private cgroup namespaces.
It uses an internal Docker network, no host ports, and no host bind mounts.
It tests custom SSH ports, a stale socket listener, disabled service startup,
explicit `ListenAddress` ports, UFW, fail2ban, and fresh root key login before and after a full systemd
shutdown/start cycle. Containers share the Docker host kernel; this is not
a separate kernel reboot. The script removes its own test resources.

Both SSH regression suites run in CI.

### Local SSH firewall regression test

```bash
bash src/tests/ssh-firewall/run.sh
```

This isolated privileged container test checks active and inactive UFW conflicts
and verifies that a source-specific deny cannot hide behind a global allow.
It also runs in CI. No host ports or host bind mounts are used.

### Existing test suites

**Run all tests:**
```bash
bash tests/run-all.sh
```

**Individual test suites:**
```bash
# ShellCheck linting (requires: apt install shellcheck)
bash tests/shellcheck.sh

# BATS unit tests (requires: apt install bats)
bats tests/unit/*.bats

# Docker integration tests (requires: docker)
docker build -t ridgeguard-test -f tests/integration/Dockerfile .
docker run --rm ridgeguard-test

# Penetration tests on ports 22 and 2222 (from repository root)
bash src/tests/pentest/run.sh

# Run only the custom-port case
bash src/tests/pentest/run.sh 2222
```

| Layer | What it tests | Prerequisites |
|-------|--------------|---------------|
| ShellCheck | Syntax, quoting, bash pitfalls | `shellcheck` |
| BATS | `lib/common.sh` functions, module logic, key validation, idempotency | `bats` |
| Docker | Real module execution in an Ubuntu container | `docker` |
| Pentest | SSH attacks, port scanning, privilege escalation, config audit | `docker compose` |

### Penetration Tests

The pentest suite uses two containers (attacker + target) connected via a Docker network:

- **Target**: systemd-enabled Ubuntu 26.04 with selected hardening modules applied (rootful Docker routing rules, no Docker daemon)
- **Attacker**: Probes the target with nmap and fresh SSH connections

The runner tests ports 22 and 2222 in isolated Compose projects. It removes its
containers, network, keys, and image tags on exit. The target uses a private
cgroup namespace and no host bind mounts. Privileged Docker is required.
SSH, UFW, fail2ban, and docker-user setup failures stop the target before boot.
The harness rejects leftover `nologin` files instead of deleting them.

Each authentication assertion opens a fresh connection without an SSH agent or
connection reuse. Password and keyboard-interactive checks must observe a real
authentication rejection. A network error cannot satisfy them.
Negative probes use separate source addresses. A valid-key login from the
attack address must work before its ban and fail after it. OpenSSH's native
per-source penalties are disabled only in this fixture, so they cannot hide a
fail2ban enforcement defect. The separate administrative address must remain usable.
CI runs both SSH port variants.

The default fixture does not install Dokploy. `DOKPLOY_ENABLED` selects extra
audit expectations only; those checks need a target with Dokploy already set up.

Test categories:
- **SSH attacks**: fresh root/docker key login; password, keyboard-interactive, and wrong-key rejection; fail2ban detection and enforcement
- **Network/firewall**: selected SSH port plus 80/443, old port 22 blocked in the custom-port fixture, blocked ports filtered, UFW policies
- **Privilege escalation**: sudo access control, file permissions, SUID audit, user isolation
- **Config audit**: sysctl params, sshd settings, service status, audit rules, listening services, Dokploy checks
