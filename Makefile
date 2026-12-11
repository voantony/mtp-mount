# mtp-mount - build with: make
# Needs macFUSE (libfuse3 in /usr/local) and libmtp (brew install libmtp).
BREW   ?= $(shell brew --prefix 2>/dev/null || echo /opt/homebrew)
FUSE   ?= /usr/local
CC     ?= cc
CFLAGS ?= -O2 -Wall -Wextra
CPPFLAGS += -I$(FUSE)/include/fuse3 -I$(BREW)/include
LDLIBS += -L$(FUSE)/lib -lfuse3 -L$(BREW)/lib -lmtp -lpthread
PREFIX ?= $(HOME)/.local/bin

all: mtpfs

mtpfs: src/mtpfs.c src/redact.h
	$(CC) $(CFLAGS) $(CPPFLAGS) -o $@ src/mtpfs.c $(LDFLAGS) $(LDLIBS)

install: mtpfs
	mkdir -p $(PREFIX)
	install -m 755 mtpfs scripts/mtp-mount scripts/mtp-unmount scripts/mtp-sync scripts/kindle-mount scripts/kindle-unmount $(PREFIX)/

# unit tests: run FUSE ops against an in-memory mock device + resumable sync tests (no device or FUSE needed)
test:
	$(CC) -g -Wall -Wno-unused-function -Wno-unused-variable -Itest/stub -o test/test_ops test/test_ops.c test/mockmtp.c -lpthread
	./test/test_ops
	python3 test/test_sync.py

clean:
	rm -f mtpfs kindle-mtpfs test/test_ops

.PHONY: all install test clean
