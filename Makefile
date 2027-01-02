SHELL := /bin/bash
CONFIGURATION ?= Debug
APP_BUNDLE := .build/app/Charlotte.app
RUST_CRATE := Rust/charlotte-cards

.PHONY: help fetch-deps rust generate build test app archive-notarize verify clean

help:
	@echo "Charlotte for macOS build targets (macOS 27.0+ arm64):"
	@echo "  make fetch-deps        Download and SHA-256 verify static arm64 ffmpeg & HarfBuzzSubset.xcframework"
	@echo "  make rust              Build release static arm64 libcharlotte_cards.a"
	@echo "  make generate          Generate Charlotte.xcodeproj from project.yml via XcodeGen"
	@echo "  make build             Build Charlotte.app and charlotte-cli (CONFIGURATION=Debug|Release)"
	@echo "  make test              Run Swift Testing suites across all packages and CharlotteAppTests"
	@echo "  make app               Build, embed helpers, and Hardened-Runtime sign .build/app/Charlotte.app"
	@echo "  make archive-notarize  Archive with Developer ID, notarize via Xcode pipeline, export, and install into Organizer"
	@echo "  make verify            Run strict bundle self-containment & codesign checks on Charlotte.app"
	@echo "  make clean             Remove build outputs and generated Charlotte.xcodeproj"

fetch-deps:
	@./Scripts/fetch-native-deps.sh

rust:
	@echo "==> Building static arm64 libcharlotte_cards.a"
	@cd "$(RUST_CRATE)" && cargo build --release

generate:
	@echo "==> Generating Charlotte.xcodeproj via XcodeGen"
	@xcodegen generate --spec project.yml

build: rust generate
	@echo "==> Building Charlotte.app ($(CONFIGURATION), arm64, macOS 27.0)"
	@xcodebuild \
		-project Charlotte.xcodeproj \
		-scheme Charlotte \
		-configuration "$(CONFIGURATION)" \
		-destination "platform=macOS,arch=arm64" \
		-derivedDataPath .build/DerivedData \
		ARCHS=arm64 \
		ONLY_ACTIVE_ARCH=YES \
		build
	@echo "==> Building charlotte-cli ($(CONFIGURATION), arm64)"
	@if [ "$(CONFIGURATION)" = "Release" ]; then \
		swift build --package-path Packages/CharlotteEngine -c release --product charlotte-cli --arch arm64; \
	else \
		swift build --package-path Packages/CharlotteEngine -c debug --product charlotte-cli --arch arm64; \
	fi

app:
	@CONFIGURATION="$(CONFIGURATION)" ./Scripts/build-app.sh

archive-notarize:
	@./Scripts/archive-notarize.sh

verify:
	@./Scripts/verify-bundle.sh "$(APP_BUNDLE)"

test: rust generate
	@set -euo pipefail; \
	for pkg in Packages/CharlotteMedia Packages/CharlotteResources Packages/CharlotteGPU Packages/CharlotteEngine; do \
		if [ -f "$$pkg/Package.swift" ]; then \
			echo "==> Running swift test in $$pkg"; \
			(cd "$$pkg" && swift test --arch arm64); \
		fi; \
	done; \
	echo "==> Running xcodebuild test (CharlotteAppTests)"; \
	xcodebuild \
		-project Charlotte.xcodeproj \
		-scheme Charlotte \
		-configuration Debug \
		-destination "platform=macOS,arch=arm64" \
		-derivedDataPath .build/DerivedData \
		ARCHS=arm64 \
		ONLY_ACTIVE_ARCH=YES \
		test

clean:
	@rm -rf .build/app .build/DerivedData Charlotte.xcodeproj
	@rm -rf Packages/CharlotteMedia/.build Packages/CharlotteResources/.build Packages/CharlotteGPU/.build Packages/CharlotteEngine/.build
	@if [ -d "$(RUST_CRATE)/target" ]; then (cd "$(RUST_CRATE)" && cargo clean); fi
