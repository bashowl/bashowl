# make            build the plugin (needs only gcc; no bash headers)
# make check      compare 1,000 previews with what the commands really do, in scratch folders under /tmp, and check the help texts
# make check-debian   the same inside Debian 12, 13 and testing with git and sudo, and with commands that delete files (podman or docker)
# make check-others   the same inside Ubuntu 22.04, Ubuntu 24.04 and Fedora
# make check-typing   type into a real bash inside all six systems (add -j9 -O to run nine at once: 6 minutes)
# make check-beside   type next to bash-completion, fzf, starship, bash-preexec and ble.sh inside the same six (add -j2 -O: 5 minutes)
# make try        build docs/try-bashowl.sh, the one file people can try without installing
# make install    install under /usr/local (change with PREFIX=)
# make deb        build a Debian package for this machine
VERSION := 0.0
PREFIX  ?= /usr/local
CFLAGS  ?= -O2 -g0 -fstack-protector-strong -D_FORTIFY_SOURCE=2
ARCH    := $(shell dpkg --print-architecture 2>/dev/null)
STAGE   := build/bashowl_$(VERSION)-1_$(ARCH)
# The package carries the name and address that git knows you by.
WHO     := $(shell n=$$(git config user.name); e=$$(git config user.email); [ -n "$$n" ] && [ -n "$$e" ] && echo "$$n <$$e>" || echo "bashowl developers <nobody@localhost>")

all: src/bashowl.so

src/bashowl.so: src/bashowl.c
	$(CC) -std=gnu99 -Wall -Wextra $(CPPFLAGS) $(CFLAGS) $(LDFLAGS) -fPIC -shared -o $@ $<

check: all
	python3 tests/help.py
	python3 tests/truth.py 1000

DEBIAN := 12 13 testing
OTHERS := ubuntu-22.04 ubuntu-24.04 fedora

check-debian: SYSTEMS = $(DEBIAN)
check-others: SYSTEMS = $(OTHERS)
check-debian check-others: all
	for v in $(SYSTEMS); do python3 tests/truth.py 1000 --image bashowl-test:$$v --removals || exit 1; done

TYPING := $(foreach v,$(DEBIAN) $(OTHERS),live.$v setups.$v mirror.$v)
check-typing: $(TYPING)
$(TYPING): all
	python3 tests/$(firstword $(subst ., ,$@)).py $(if $(filter mirror.%,$@),900 1) --image bashowl-test:$(patsubst mirror.%,%,$(patsubst setups.%,%,$(@:live.%=%)))

BESIDE := $(foreach v,$(DEBIAN) $(OTHERS),beside.$v)
check-beside: $(BESIDE)
$(BESIDE): all
	python3 tests/beside.py --image bashowl-test:$(patsubst beside.%,%,$@)

try: docs/try-bashowl.sh

docs/try-bashowl.sh: src/try.sh src/bashowl.c src/engine.bash src/bashowl.bash src/bashowl.so tools/pack.sh
	sh tools/pack.sh > $@.new && bash -n $@.new && mv $@.new $@

install: all
	install -Dm644 src/bashowl.so    $(DESTDIR)$(PREFIX)/lib/bashowl/bashowl.so
	install -Dm644 src/engine.bash      $(DESTDIR)$(PREFIX)/share/bashowl/engine.bash
	install -Dm644 src/bashowl.bash  $(DESTDIR)$(PREFIX)/share/bashowl/bashowl.bash
	install -Dm755 src/bashowl.sh    $(DESTDIR)$(PREFIX)/bin/bashowl
	install -Dm644 src/bashowl.1     $(DESTDIR)$(PREFIX)/share/man/man1/bashowl.1
	sed -i "s/@COMMANDS@/$$(sed -n "s/ /, /g; s/^BASHOWL_COMMANDS='\(.*\)'.*/\1/p" src/engine.bash)/" $(DESTDIR)$(PREFIX)/share/man/man1/bashowl.1
	sed -i 's|/usr/share|$(PREFIX)/share|g; s|/usr/lib|$(PREFIX)/lib|g' $(DESTDIR)$(PREFIX)/share/bashowl/bashowl.bash $(DESTDIR)$(PREFIX)/bin/bashowl $(DESTDIR)$(PREFIX)/share/man/man1/bashowl.1

deb: all
	$(MAKE) install DESTDIR=$(STAGE) PREFIX=/usr
	install -Dm644 README.md         $(STAGE)/usr/share/doc/bashowl/README.md
	install -Dm644 debian/copyright  $(STAGE)/usr/share/doc/bashowl/copyright
	sed 's/@WHO@/$(WHO)/' debian/changelog.in | gzip -9nc > $(STAGE)/usr/share/doc/bashowl/changelog.Debian.gz
	gzip -9nf $(STAGE)/usr/share/man/man1/bashowl.1
	mkdir -p $(STAGE)/DEBIAN
	sed 's/@VERSION@/$(VERSION)-1/; s/@ARCH@/$(ARCH)/; s/@WHO@/$(WHO)/; s/@SIZE@/'$$(du -ks $(STAGE)/usr | cut -f1)'/' debian/control.in > $(STAGE)/DEBIAN/control
	cd $(STAGE) && find usr -type f -print0 | sort -z | xargs -0 md5sum > DEBIAN/md5sums
	dpkg-deb --root-owner-group -Zxz --build $(STAGE) build/

.PHONY: all check check-debian check-others check-typing $(TYPING) check-beside $(BESIDE) try install deb
