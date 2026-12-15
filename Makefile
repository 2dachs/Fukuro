XCODEGEN := $(shell command -v xcodegen 2>/dev/null || echo /opt/homebrew/opt/xcodegen/bin/xcodegen)
PROJECT := Sukima.xcodeproj
SCHEME := Sukima
BUILD_DIR := build
APP := $(BUILD_DIR)/Build/Products/Release/Sukima.app
# Stable local signing identity so macOS privacy permissions (Accessibility) survive rebuilds.
# Ad-hoc signatures change on every build and silently invalidate the Accessibility grant.
SIGN_IDENTITY ?= $(shell security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development|Developer ID Application/ {print $$2; exit}')

.PHONY: gen build run install clean test

gen:
	$(XCODEGEN) generate

build: gen
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration Release -derivedDataPath $(BUILD_DIR) build

test: gen
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration Debug -derivedDataPath $(BUILD_DIR) test

run: build
	open "$(APP)"

install: build
	rm -rf /Applications/Sukima.app
	cp -R "$(APP)" /Applications/
	@if [ -n "$(SIGN_IDENTITY)" ]; then \
		codesign --force --sign "$(SIGN_IDENTITY)" --preserve-metadata=entitlements /Applications/Sukima.app; \
	else \
		echo "warning: no stable signing identity; Accessibility permission must be re-granted after each install"; \
	fi

clean:
	rm -rf $(BUILD_DIR) $(PROJECT)
