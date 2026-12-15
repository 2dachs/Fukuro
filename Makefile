XCODEGEN := $(shell command -v xcodegen 2>/dev/null || echo /opt/homebrew/opt/xcodegen/bin/xcodegen)
PROJECT := Sukima.xcodeproj
SCHEME := Sukima
BUILD_DIR := build
APP := $(BUILD_DIR)/Build/Products/Release/Sukima.app
INSTALLED_APP := /Applications/Sukima.app
# Stable local signing identity so macOS privacy permissions (Accessibility) survive rebuilds.
# Ad-hoc signatures change on every build and silently invalidate the Accessibility grant.
SIGN_IDENTITY ?= $(shell security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development|Developer ID Application/ {print $$2; exit}')

.PHONY: gen build sign run install clean test

gen:
	$(XCODEGEN) generate

build: gen
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration Release -derivedDataPath $(BUILD_DIR) build
	@$(MAKE) --no-print-directory sign APP_PATH="$(APP)"

# Re-sign with a stable identity (if available) so the Accessibility grant survives rebuilds
# and is shared by every copy of the app.
sign:
	@if [ -n "$(SIGN_IDENTITY)" ]; then \
		codesign --force --sign "$(SIGN_IDENTITY)" --preserve-metadata=entitlements "$(APP_PATH)"; \
	else \
		echo "warning: no stable signing identity; Accessibility permission must be re-granted after each build"; \
	fi

test: gen
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration Debug -derivedDataPath $(BUILD_DIR) test
	rm -rf "$(BUILD_DIR)/Build/Products/Debug/Sukima.app"

run: install
	@pkill -x Sukima || true
	open "$(INSTALLED_APP)"

install: build
	rm -rf "$(INSTALLED_APP)"
	mv "$(APP)" "$(INSTALLED_APP)"

clean:
	rm -rf $(BUILD_DIR) $(PROJECT)
