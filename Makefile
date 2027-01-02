# Universal (Apple silicon + Intel) build. "make pkg" creates the installer.
VERSION = 2.1.0
MIN = 12.0
ARCHS = arm64 x86_64
SWIFT = src/main.swift src/Net.swift src/Device.swift src/Scan.swift src/Print.swift src/Papers.swift
C = src/hbp.c src/jpegenc.c
HEAD = src/hbp.h src/jpegenc.h src/papers.inc src/ink.inc src/bridge.h

all: build/mfc6890d
build/mfc6890d: $(SWIFT) $(C) $(HEAD)
	@mkdir -p build
	@set -e; for a in $(ARCHS); do ( \
	  for c in $(C); do clang -O2 -Wall -Wextra -target $$a-apple-macos$(MIN) -c $$c -o build/$$a-$$(basename $$c .c).o; done; \
	  swiftc -O -wmo -swift-version 5 -target $$a-apple-macos$(MIN) -import-objc-header src/bridge.h $(SWIFT) build/$$a-hbp.o build/$$a-jpegenc.o -lcups -lcupsimage -o build/mfc6890d-$$a ) & p="$$p $$!"; done; \
	  for x in $$p; do wait $$x; done
	lipo -create $(ARCHS:%=build/mfc6890d-%) -output $@
	codesign -s "$(or $(SIGN_APP),-)" -f --options runtime $(if $(SIGN_APP),--timestamp) $@

# Signing: make pkg SIGN_APP="Developer ID Application: ..." SIGN_PKG="Developer ID Installer: ..."
# then: xcrun notarytool submit dist/*.pkg --keychain-profile PROFILE --wait && xcrun stapler staple dist/*.pkg
PKG = dist/Brother-MFC-6890CDW-$(VERSION).pkg
pkg: $(PKG)
$(PKG): build/mfc6890d $(shell find pkg -type f)
	rm -rf build/root build/driver.pkg && mkdir -p dist build/root/Library/Printers/MFC6890 build/root/Library/LaunchDaemons
	install -m 755 build/mfc6890d pkg/Uninstall.command build/root/Library/Printers/MFC6890/
	install -m 644 pkg/local.mfc6890.driver.plist build/root/Library/LaunchDaemons/
	xattr -cr build/root
	COPYFILE_DISABLE=1 pkgbuild --quiet --root build/root --identifier local.mfc6890.driver --version $(VERSION) --ownership recommended --scripts pkg/scripts build/driver.pkg
	sed 's/@VERSION@/$(VERSION)/' pkg/distribution.xml > build/distribution.xml
	productbuild --quiet --distribution build/distribution.xml --resources pkg/resources --package-path build $(if $(SIGN_PKG),--sign "$(SIGN_PKG)" --timestamp) $@

# make test ORIGINAL_FILTER=.../rastertobrother6490 ORIGINAL_PPD=... also compares with Brother's own driver
build/hbptool: tests/hbptool.c $(C) $(HEAD)
	clang -O2 -Wall -Wextra tests/hbptool.c $(C) -o $@
test: build/mfc6890d build/hbptool
	python3 tests/fake_scanner.py
	python3 tests/print_test.py
	python3 tests/presence_test.py
ifdef ORIGINAL_FILTER
	set -e; for i in 0 1 2 3 4 5; do python3 tests/compare.py "$(ORIGINAL_FILTER)" "$(ORIGINAL_PPD)" build/hbptool $$i 6 & p="$$p $$!"; done; for x in $$p; do wait $$x; done
endif
clean:
	rm -rf build
.PHONY: all clean pkg test
