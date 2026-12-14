# Build and install wiipair. Plain clang against the macOS SDK; no Xcode or Swift needed.
PREFIX ?= /usr/local
SDK    := $(shell xcrun --sdk macosx --show-sdk-path)
CFLAGS := -isysroot $(SDK) -fobjc-arc -Wall -Wextra -Wno-unused-parameter -O2
LIBS   := -framework Foundation -framework IOBluetooth -framework CoreBluetooth

wiipair: wiipair.m
	clang $(CFLAGS) $(LIBS) -o $@ $<

install: wiipair
	install -m 755 wiipair $(PREFIX)/bin/wiipair
	install -m 644 wiipair.1 $(PREFIX)/share/man/man1/wiipair.1

uninstall:
	rm -f $(PREFIX)/bin/wiipair $(PREFIX)/share/man/man1/wiipair.1

clean:
	rm -f wiipair

.PHONY: install uninstall clean
