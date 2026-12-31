#!/bin/sh
# Only for a cloud session of Claude Code, where every connection goes through a proxy with its own certificate:
# teaches the local copies of these images to use it, so that apt works when tests/Dockerfile builds on them.
#     sh tools/cloud-debian.sh debian:12 debian:13 debian:testing
# The session's network settings must allow deb.debian.org.
set -eu
: "${HTTPS_PROXY:?is not set, so this is not needed here}" "${SSL_CERT_FILE:?is not set}"
for image; do
    docker pull -q "$image"
    docker build -q -t "$image" -f - "$(dirname "$SSL_CERT_FILE")" <<END
FROM $image
COPY $(basename "$SSL_CERT_FILE") /etc/proxy-ca.crt
RUN sed -i 's|http://|https://|' /etc/apt/sources.list.d/*.sources && \
    printf 'Acquire::https::%s;\n' 'Proxy "$HTTPS_PROXY"' 'CAInfo "/etc/proxy-ca.crt"' > /etc/apt/apt.conf.d/99proxy
END
done
