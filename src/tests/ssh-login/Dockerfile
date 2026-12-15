FROM ubuntu:26.04

ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
    && apt-get install -y --no-install-recommends openssh-server openssh-client sudo \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /probe
COPY src/lib lib
COPY src/setup.sh setup.sh
COPY src/modules/02-ssh-key-setup.sh modules/02-ssh-key-setup.sh
COPY src/modules/03-ssh-hardening.sh modules/03-ssh-hardening.sh
COPY src/modules/10-ssh-restart.sh modules/10-ssh-restart.sh
COPY src/tests/ssh-login/matrix.sh matrix.sh
COPY src/tests/ssh-login/policy.sh policy.sh
COPY src/tests/ssh-login/container.sh container.sh

CMD ["bash", "/probe/container.sh"]
