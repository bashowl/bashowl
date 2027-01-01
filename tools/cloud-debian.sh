#!/bin/sh
# Only for a cloud session of Claude Code, where every connection goes through a proxy with its own certificate:
# teaches the local copies of these images to use it, so that apt and dnf work when tests/Dockerfile builds on them.
#     sh tools/cloud-debian.sh debian:12 debian:13 debian:testing ubuntu:22.04 ubuntu:24.04 fedora i386/debian:testing
# The session's network settings must allow deb.debian.org, archive.ubuntu.com, security.ubuntu.com and dl.fedoraproject.org.
set -eu
: "${HTTPS_PROXY:?is not set, so this is not needed here}" "${SSL_CERT_FILE:?is not set}"
for image; do
    case $image in i386/*) platform=linux/386 ;; *) platform=linux/amd64 ;; esac
    docker pull -q --platform "$platform" "$image"
    docker build -q --platform "$platform" -t "$image" -f - "$(dirname "$SSL_CERT_FILE")" <<END
FROM $image
COPY $(basename "$SSL_CERT_FILE") /etc/proxy-ca.crt
RUN if [ -d /etc/apt ]; then \
        sed -i 's|http://|https://|' \$(ls /etc/apt/sources.list /etc/apt/sources.list.d/*.sources 2>/dev/null) && \
        printf 'Acquire::https::%s;\n' 'Proxy "$HTTPS_PROXY"' 'CAInfo "/etc/proxy-ca.crt"' > /etc/apt/apt.conf.d/99proxy; \
    else \
        sed -i 's|^metalink=.*repo=fedora-\\\$releasever&.*|baseurl=https://dl.fedoraproject.org/pub/fedora/linux/releases/\$releasever/Everything/\$basearch/os/|; s|^metalink=.*repo=updates-released-f\\\$releasever&.*|baseurl=https://dl.fedoraproject.org/pub/fedora/linux/updates/\$releasever/Everything/\$basearch/|' /usr/share/dnf5/repos.d/fedora.repo /usr/share/dnf5/repos.d/fedora-updates.repo && \
        printf '[main]\nproxy=%s\nsslcacert=%s\n' '$HTTPS_PROXY' /etc/proxy-ca.crt > /etc/dnf/dnf.conf && \
        rm -f /usr/share/dnf5/repos.d/*openh264*; \
    fi
END
done
