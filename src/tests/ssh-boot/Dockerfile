FROM ubuntu:26.04

ENV DEBIAN_FRONTEND=noninteractive
ENV container=docker
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        systemd systemd-sysv openssh-server openssh-client iproute2 ufw fail2ban sudo python3 \
    && rm -rf /var/lib/apt/lists/* \
    && systemctl enable ssh.socket

COPY src /opt/ridgeguard
COPY src/tests/ssh-boot/prepare.sh /opt/prepare-ssh.sh
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
