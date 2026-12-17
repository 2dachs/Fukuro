XCODEGEN := $(shell command -v xcodegen 2>/dev/null || echo /opt/homebrew/opt/xcodegen/bin/xcodegen)
PROJECT := Hoot.xcodeproj
SCHEME := Hoot
BUILD_DIR := build
APP := $(BUILD_DIR)/Build/Products/Release/Hoot.app
INSTALLED_APP := /Applications/Hoot.app

.PHONY: gen build run install clean test measure

gen:
	$(XCODEGEN) generate

build: gen
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration Release -derivedDataPath $(BUILD_DIR) build

measure: build
	bash scripts/measure_memory.sh

test: gen
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration Debug -derivedDataPath $(BUILD_DIR) test
	rm -rf "$(BUILD_DIR)/Build/Products/Debug/Hoot.app"

run: install
	@pkill -x Hoot && sleep 0.3 || true
	open "$(INSTALLED_APP)"

install: build
	rm -rf "$(INSTALLED_APP)"
	mv "$(APP)" "$(INSTALLED_APP)"

clean:
	rm -rf $(BUILD_DIR) $(PROJECT)
