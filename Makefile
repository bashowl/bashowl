# make            build the plugin (needs only gcc; no bash headers)
# make check      compare 1,000 previews with what the commands really do, in scratch folders under /tmp
# make check-debian   the same inside Debian 12, 13 and testing with git and sudo, and with commands that delete files (podman or docker)
# make check-typing   type into a real bash inside the same three systems (add -j9 -O to run them all at once: 3 minutes)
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
	python3 tests/truth.py 1000

check-debian: all
	for v in 12 13 testing; do python3 tests/truth.py 1000 --image bashowl-test:$$v --removals || exit 1; done

TYPING := $(foreach v,12 13 testing,live.$v setups.$v mirror.$v)
check-typing: $(TYPING)
$(TYPING): all
	python3 tests/$(basename $@).py $(if $(filter mirror.%,$@),900 1) --image bashowl-test:$(patsubst .%,%,$(suffix $@))

try: docs/try-bashowl.sh

docs/try-bashowl.sh: src/try.sh src/bashowl.c src/engine.bash src/bashowl.bash src/bashowl.so tools/pack.sh
	sh tools/pack.sh > $@.new && bash -n $@.new && mv $@.new $@

install: all
	install -Dm644 src/bashowl.so    $(DESTDIR)$(PREFIX)/lib/bashowl/bashowl.so
	install -Dm644 src/engine.bash      $(DESTDIR)$(PREFIX)/share/bashowl/engine.bash
	install -Dm644 src/bashowl.bash  $(DESTDIR)$(PREFIX)/share/bashowl/bashowl.bash
	install -Dm755 src/bashowl.sh    $(DESTDIR)$(PREFIX)/bin/bashowl
	sed -i 's|/usr/share|$(PREFIX)/share|g; s|/usr/lib|$(PREFIX)/lib|g' $(DESTDIR)$(PREFIX)/share/bashowl/bashowl.bash $(DESTDIR)$(PREFIX)/bin/bashowl

deb: all
	$(MAKE) install DESTDIR=$(STAGE) PREFIX=/usr
	install -Dm644 README.md         $(STAGE)/usr/share/doc/bashowl/README.md
	install -Dm644 debian/copyright  $(STAGE)/usr/share/doc/bashowl/copyright
	sed 's/@WHO@/$(WHO)/' debian/changelog.in | gzip -9nc > $(STAGE)/usr/share/doc/bashowl/changelog.Debian.gz
	mkdir -p $(STAGE)/DEBIAN
	sed 's/@VERSION@/$(VERSION)-1/; s/@ARCH@/$(ARCH)/; s/@WHO@/$(WHO)/; s/@SIZE@/'$$(du -ks $(STAGE)/usr | cut -f1)'/' debian/control.in > $(STAGE)/DEBIAN/control
	cd $(STAGE) && find usr -type f -print0 | sort -z | xargs -0 md5sum > DEBIAN/md5sums
	dpkg-deb --root-owner-group -Zxz --build $(STAGE) build/

.PHONY: all check check-debian check-typing $(TYPING) try install deb
