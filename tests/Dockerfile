# A Debian with git and sudo, for tests that delete files or need root. tests/truth.py builds it by itself for
# --image bashowl-test:12, :13 or :testing. The scratch containers made from it have no network.
ARG VERSION=13
FROM debian:$VERSION
RUN apt-get update && apt-get install -y --no-install-recommends git sudo && rm -rf /var/lib/apt/lists/*
# sudo works only for users the system knows, so the person who runs the tests gets a name here.
ARG WHO=1000
RUN getent passwd "$WHO" || useradd --uid "$WHO" tester
RUN echo 'ALL ALL=(ALL:ALL) NOPASSWD: ALL' > /etc/sudoers.d/tests && chmod 440 /etc/sudoers.d/tests
