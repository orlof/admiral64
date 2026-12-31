# make run   = build, make the disk and start it in VICE
# make       = build and make the disk build/admiral.d64
# make test  = tests without windows, T="gfx editor" runs only some
# make wiki  = publish the directory wiki/ to the GitHub wiki
VICE_BIN ?= /Applications/vice-arm64-gtk3-3.10/bin
PYTHON   ?= python3
# override saved VICE settings: window visible, sound on
VICE_FLAGS ?= +minimized -sound
export VICE_BIN

D64     = build/admiral.d64
SOURCES = $(wildcard src/* lib/* boot/* samples/*.py tools/*.py)

.PHONY: all build run test bench wiki clean help
.DELETE_ON_ERROR:

all: $(D64)

# If something was saved on the disk, it is kept as admiral-<time>.d64.
$(D64): $(SOURCES)
	@mkdir -p build
	@if [ -f $@ ] && ! cmp -s $@ build/admiral.orig.d64; then \
		old=build/admiral-$$(date +%Y%m%d-%H%M%S).d64; cp $@ $$old && echo "Old disk kept as: $$old"; fi
	$(PYTHON) tools/makedisk.py
	@test -s $@ && cp $@ build/admiral.orig.d64

build:
	$(PYTHON) tools/build.py

run: $(D64)
	"$(VICE_BIN)/x64sc" $(VICE_FLAGS) -autostart $(D64)

test:
	$(PYTHON) tests/test.py $(T)

bench:
	$(PYTHON) bench/bench.py

wiki:
	$(PYTHON) tools/wiki.py --publish

# disks stay, because they may contain your own programs
clean:
	rm -f build/*.prg build/*.lbl build/*.inc build/*.compiler build/*.qmath build/*.editor build/emu

help:
	@sed -n '1,4s/^# //p' Makefile
