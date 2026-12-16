XCODEGEN := $(shell command -v xcodegen 2>/dev/null || echo /opt/homebrew/opt/xcodegen/bin/xcodegen)
PROJECT := Sukima.xcodeproj
SCHEME := Sukima
BUILD_DIR := build
APP := $(BUILD_DIR)/Build/Products/Release/Sukima.app
INSTALLED_APP := /Applications/Sukima.app

.PHONY: gen build run install clean test measure

gen:
	$(XCODEGEN) generate

build: gen
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration Release -derivedDataPath $(BUILD_DIR) build

measure: build
	bash scripts/measure_memory.sh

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
