ARG UBUNTU_IMAGE=docker.io/library/ubuntu@sha256:a853f94d226358a79c740cfc7bce0c289748f3fe3488d921d038ccd752c61b60
FROM ${UBUNTU_IMAGE} AS subreaper-builder

RUN apt-get update && apt-get install -y --no-install-recommends busybox-static gcc libc6-dev
COPY koala-subreaper.c /tmp/koala-subreaper.c
RUN cc -O2 -Wall -Wextra -Werror -o /koala-subreaper /tmp/koala-subreaper.c
COPY koala-host-exec.c /tmp/koala-host-exec.c
RUN cc -O2 -Wall -Wextra -Werror -o /koala-host-exec /tmp/koala-host-exec.c
COPY koala-exec-status.c /tmp/koala-exec-status.c
RUN cc -static -O2 -Wall -Wextra -Werror -o /koala-exec-status /tmp/koala-exec-status.c
COPY koala-transfer.c /tmp/koala-transfer.c
RUN cc -static -O2 -Wall -Wextra -Werror -o /koala-transfer /tmp/koala-transfer.c
RUN set -eux; \
    /koala-host-exec server & server=$!; \
    for attempt in 1 2 3 4 5; do test -S /run/koala-host-exec.sock && break; sleep 0.1; done; \
    set +e; \
    /koala-host-exec client 'printf broker-out; printf broker-err >&2; exit 7' \
      >/tmp/broker.stdout 2>/tmp/broker.stderr; \
    status=$?; \
    set -e; \
    test "$status" -eq 7; \
    test "$(cat /tmp/broker.stdout)" = broker-out; \
    test "$(cat /tmp/broker.stderr)" = broker-err; \
    /koala-host-exec client \
      'dd if=/dev/zero of=/tmp/broker-large bs=1M count=3 status=none; stat -c %s /tmp/broker-large' \
      | grep -qx 3145728; \
    install -m 0755 /koala-exec-status /usr/local/sbin/koala-exec-status; \
    /koala-host-exec client-v2 11111111-1111-4111-8111-111111111111 \
      0 0 /tmp 1 3 MARK=structured /bin/bash -c \
      'test "$MARK" = structured; test "$PWD" = /tmp; exit 137'; \
    grep -qx 'v1 exit 137' \
      /var/lib/koala/executions/11111111-1111-4111-8111-111111111111.result; \
    /koala-host-exec client-v2 22222222-2222-4222-8222-222222222222 \
      0 0 / 0 3 /bin/bash -c 'kill -9 $$'; \
    grep -qx 'v1 signal 9' \
      /var/lib/koala/executions/22222222-2222-4222-8222-222222222222.result; \
    /koala-host-exec client-v2 33333333-3333-4333-8333-333333333333 \
      0 0 / 0 1 /definitely-missing; \
    grep -qx 'v1 start_failed 2' \
      /var/lib/koala/executions/33333333-3333-4333-8333-333333333333.result; \
    printf 'stream-input\n' | \
      /koala-host-exec client-v3 0 44444444-4444-4444-8444-444444444444 \
        0 0 / 0 3 /bin/bash -c 'read value; printf "out:%s" "$value"; printf err >&2' | \
      grep -qx 'out:stream-input'; \
    grep -qx 'v1 exit 0' \
      /var/lib/koala/executions/44444444-4444-4444-8444-444444444444.result; \
    /koala-host-exec client-v3 0 55555555-5555-4555-8555-555555555555 \
      0 0 / 0 2 /bin/sleep 30 & streamed=$!; \
    sleep 0.1; kill -TERM "$streamed"; wait "$streamed"; \
    grep -qx 'v1 signal 15' \
      /var/lib/koala/executions/55555555-5555-4555-8555-555555555555.result; \
    kill "$server"; \
    wait "$server" 2>/dev/null || true

FROM ${UBUNTU_IMAGE}

ARG SYSTEMD_VERSION=255.4-1ubuntu8.17
ARG DOCKER_VERSION=5:29.8.2-1~ubuntu.24.04~noble
ARG CONTAINERD_VERSION=2.3.6-1~ubuntu.24.04~noble
ARG BUILDX_VERSION=0.37.1-1~ubuntu.24.04~noble

ENV DEBIAN_FRONTEND=noninteractive

RUN set -eux; \
    printf '#!/bin/sh\nexit 101\n' >/usr/sbin/policy-rc.d; \
    chmod 0755 /usr/sbin/policy-rc.d; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
      ca-certificates curl gnupg systemd="${SYSTEMD_VERSION}" systemd-sysv="${SYSTEMD_VERSION}" \
      dbus dbus-user-session util-linux iproute2 iptables nftables kmod procps \
      bash coreutils findutils grep sed gawk mount e2fsprogs xz-utils tar gzip \
      netcat-openbsd dnsutils bridge-utils jq; \
    install -m 0755 -d /etc/apt/keyrings; \
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc; \
    chmod a+r /etc/apt/keyrings/docker.asc; \
    printf '%s\n' \
      'Types: deb' \
      'URIs: https://download.docker.com/linux/ubuntu' \
      'Suites: noble' \
      'Components: stable' \
      'Architectures: arm64' \
      'Signed-By: /etc/apt/keyrings/docker.asc' \
      >/etc/apt/sources.list.d/docker.sources; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
      docker-ce="${DOCKER_VERSION}" docker-ce-cli="${DOCKER_VERSION}" \
      containerd.io="${CONTAINERD_VERSION}" docker-buildx-plugin="${BUILDX_VERSION}"; \
    update-alternatives --set iptables /usr/sbin/iptables-nft; \
    update-alternatives --set ip6tables /usr/sbin/ip6tables-nft; \
    rm -f /usr/sbin/policy-rc.d; \
    apt-get clean; \
    rm -rf /var/lib/apt/lists/*; \
    : >/etc/machine-id; \
    mkdir -p /var/lib/koala-engine/docker /var/lib/koala-engine/containerd \
      /var/lib/docker /var/lib/containerd /var/lib/koala-sample /mnt/koala-host/root; \
    dpkg-query -W -f='${Package}\t${Version}\t${Architecture}\n' | LC_ALL=C sort \
      >/usr/share/koala-package-lock.txt

COPY vminitd /sbin/vminitd
COPY vmexec /sbin/vmexec
COPY --from=subreaper-builder /koala-subreaper /usr/local/sbin/koala-subreaper
COPY --from=subreaper-builder /koala-host-exec /usr/local/sbin/koala-host-exec
COPY --from=subreaper-builder /koala-exec-status /usr/local/sbin/koala-exec-status
COPY --from=subreaper-builder /koala-transfer /usr/local/sbin/koala-transfer
COPY koala-agent-wrapper /usr/local/sbin/koala-agent-wrapper
COPY koala-host-exec.service /etc/systemd/system/koala-host-exec.service
COPY koala-guest-agent.service /etc/systemd/system/koala-guest-agent.service
COPY var-lib-docker.mount /etc/systemd/system/var-lib-docker.mount
COPY var-lib-containerd.mount /etc/systemd/system/var-lib-containerd.mount
COPY koala-sample.service /etc/systemd/system/koala-sample.service
COPY koala-network.service /etc/systemd/system/koala-network.service
COPY resolv.conf /etc/koala/resolv.conf
COPY daemon.json /etc/docker/daemon.json
COPY containerd.toml /etc/containerd/config.toml

RUN set -eux; \
    chmod 0755 /sbin/vminitd /sbin/vmexec /usr/local/sbin/koala-subreaper \
      /usr/local/sbin/koala-host-exec /usr/local/sbin/koala-exec-status \
      /usr/local/sbin/koala-transfer /usr/local/sbin/koala-agent-wrapper; \
    systemctl enable koala-host-exec.service koala-guest-agent.service koala-network.service \
      var-lib-docker.mount var-lib-containerd.mount \
      containerd.service docker.service; \
    systemctl set-default multi-user.target; \
    systemctl mask systemd-networkd.service systemd-networkd.socket \
      systemd-networkd-wait-online.service apt-daily.service apt-daily.timer \
      apt-daily-upgrade.service apt-daily-upgrade.timer; \
    test -s /etc/koala/resolv.conf

STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
