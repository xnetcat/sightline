# Sightline builds with the Swift toolchain from Command Line Tools or Xcode.
# Command Line Tools ship Swift Testing's macro plugin outside the compiler's default search path, so point
# swiftc at it when it is there; Xcode's toolchain finds it on its own and gets no extra flags.
TESTING_PLUGINS := $(shell xcode-select -p)/usr/lib/swift/host/plugins/testing
TEST_FLAGS := $(if $(wildcard $(TESTING_PLUGINS)),-Xswiftc -plugin-path -Xswiftc $(TESTING_PLUGINS),)
VERSION := $(shell tr -d '[:space:]' < VERSION)
DMG := dist/Sightline-$(VERSION)-arm64.dmg

.PHONY: publish deps build test bench app run install dmg notarize release clean

deps:
	./scripts/fetch-deps.sh

build:
	swift build -c release

test: ## all tests
	swift test $(TEST_FLAGS)

bench:
	./scripts/bench.sh

# Ad hoc signed unless SIGHTLINE_SIGN_IDENTITY is set (see docs/RELEASING.md).
app:
	./scripts/build-app.sh

run: app
	open dist/Sightline.app

install: app
	rm -rf /Applications/Sightline.app
	cp -R dist/Sightline.app /Applications/Sightline.app

# Packages the existing dist/Sightline.app; signs the DMG when SIGHTLINE_SIGN_IDENTITY is set.
dmg:
	./scripts/package.sh

notarize:
	./scripts/notarize.sh $(DMG)

# Signed, notarized and stapled release: app first (so the app inside the image is stapled), then the DMG.
release: export SIGHTLINE_SIGN_IDENTITY ?= auto
release:
	./scripts/build-app.sh
	./scripts/notarize.sh dist/Sightline.app
	./scripts/package.sh
	./scripts/notarize.sh $(DMG)

# Publishes the notarized dist/ image as the GitHub release for VERSION (run `make release` first).
publish:
	./scripts/publish-release.sh

clean:
	rm -rf .build dist
