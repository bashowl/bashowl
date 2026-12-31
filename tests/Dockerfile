# A Debian with git and sudo, for tests that delete files or need root, and with pyte and ps for the typing tests.
# tests/truth.py and tests/live.py build it by themselves for --image bashowl-test:12, :13 or :testing. The scratch containers made from it have no network.
ARG VERSION=13
FROM debian:$VERSION
RUN apt-get update && apt-get install -y --no-install-recommends git sudo procps python3-pyte && rm -rf /var/lib/apt/lists/*
# sudo works only for users the system knows, so the person who runs the tests gets a name here.
ARG WHO=1000
RUN getent passwd "$WHO" || useradd --uid "$WHO" tester
RUN echo 'ALL ALL=(ALL:ALL) NOPASSWD: ALL' > /etc/sudoers.d/tests && chmod 440 /etc/sudoers.d/tests
