XCODEGEN := $(shell command -v xcodegen 2>/dev/null || echo /opt/homebrew/opt/xcodegen/bin/xcodegen)
PROJECT := Sukima.xcodeproj
SCHEME := Sukima
BUILD_DIR := build
APP := $(BUILD_DIR)/Build/Products/Release/Sukima.app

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

clean:
	rm -rf $(BUILD_DIR) $(PROJECT)
