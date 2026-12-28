GO ?= go
JOBS ?= 3
APP := Mailcatcher
XCB := xcodebuild -project apple/$(APP).xcodeproj -scheme $(APP) -configuration Release -jobs $(JOBS) MCATCH_FLEET_URL="$(MCATCH_FLEET_URL)"
BIN ?= $(CURDIR)/build/mcatch
OUT ?= dist
MAC_BUILD ?= build/apple
APP_VERSION ?= $(shell awk '/^MARKETING_VERSION =/ {print $$3; exit}' apple/App.xcconfig)
STAMP = -X mailcatcher/internal/update.Version=$(APP_VERSION) -X mailcatcher/internal/update.Repository=$(UPDATE_REPO) -X mailcatcher/internal/update.PublicKey=$(UPDATE_PUBLIC_KEY)

.PHONY: build test smoke fleet mac mac-updating ios testflight android apple-test android-test notifications-test demo release release-key release-notarized

build:
	$(GO) build -trimpath -ldflags '$(STAMP)' -o "$(BIN)" ./cmd/mcatch

# These targets run locally. Neither creates a tag nor publishes any files.
export RELEASE_KEY RELEASE_REPO RELEASE_TAG
release-key:
	$(GO) run ./cmd/release keygen

release:
	$(GO) run ./cmd/release package

# Accept a finished, stapled ZIP from the signing Mac. Never rebuild it after notarization.
export NOTARIZED_MAC_ZIP DEVELOPER_TEAM
release-notarized:
	$(GO) run ./cmd/release package-notarized

test:
	$(GO) test -race ./...
	$(GO) vet ./...

notifications-test:
	@test -n "$(WEBBUILDR_DIR)" || { echo 'Set WEBBUILDR_DIR to the Webbuildr checkout.' >&2; exit 1; }
	WEBBUILDR_DIR="$(abspath $(WEBBUILDR_DIR))" $(GO) test -race -count=1 -timeout=90s -run '^TestWebbuildrNativeNotifications$$' ./internal/server

smoke: build
	python3 scripts/smoke.py "$(BIN)"

fleet:
	@mkdir -p "$(OUT)"
	@set -e; for os in darwin linux; do \
		for arch in arm64 amd64; do \
			echo "Building $$os/$$arch"; \
			CGO_ENABLED=0 GOOS=$$os GOARCH=$$arch $(GO) build -p $(JOBS) -trimpath -ldflags='-s -w $(STAMP)' -o "$(OUT)/mcatch-$$os-$$arch" ./cmd/mcatch; \
		done; \
	done
	cd "$(OUT)" && shasum -a 256 mcatch-* > SHA256SUMS

# Use the public feed without requiring access to the release signing key.
mac-updating: UPDATE_REPO = coreybain/mailcatcher
mac-updating: UPDATE_PUBLIC_KEY = $(shell cat docs/release.pub)
mac-updating: docs/release.pub mac

mac: build
	$(XCB) -destination 'platform=macOS,arch=arm64' -derivedDataPath "$(MAC_BUILD)" ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGN_IDENTITY=- MARKETING_VERSION="$(APP_VERSION)" MCATCH_BINARY="$(BIN)" build
	codesign --verify --deep --strict "$(MAC_BUILD)/Build/Products/Release/Mailcatcher.app"
	mkdir -p "$(OUT)"
	ditto -c -k --keepParent "$(MAC_BUILD)/Build/Products/Release/Mailcatcher.app" "$(OUT)/Mailcatcher-macOS-arm64.zip"

ios:
	$(XCB) -destination 'generic/platform=iOS Simulator' -derivedDataPath build/apple-ios CODE_SIGNING_ALLOWED=NO build
	mkdir -p dist
	ditto -c -k --keepParent build/apple-ios/Build/Products/Release-iphonesimulator/Mailcatcher.app dist/Mailcatcher-iOS-Simulator.zip

testflight:
	@test -n "$(DEVELOPMENT_TEAM)" || { echo 'Set DEVELOPMENT_TEAM to the Apple team ID for this app.' >&2; exit 1; }
	$(XCB) -destination 'generic/platform=iOS' -derivedDataPath build/apple-device -archivePath build/testflight/Mailcatcher.xcarchive -allowProvisioningUpdates DEVELOPMENT_TEAM="$(DEVELOPMENT_TEAM)" archive
	codesign --verify --deep --strict build/testflight/Mailcatcher.xcarchive/Products/Applications/Mailcatcher.app
	xcodebuild -exportArchive -archivePath build/testflight/Mailcatcher.xcarchive -exportPath build/testflight/upload -exportOptionsPlist apple/TestFlight.plist -allowProvisioningUpdates

apple-test: build
	MCATCH_BINARY="$(BIN)" swift test --package-path apple --jobs $(JOBS)

android:
	cd android && ./gradlew --max-workers $(JOBS) :app:assembleDebug
	mkdir -p dist
	cp android/app/build/outputs/apk/debug/app-debug.apk dist/Mailcatcher-Android-debug.apk

android-test:
	cd android && ./gradlew --max-workers $(JOBS) :app:testDebugUnitTest :app:lintDebug

demo: build
	"$(BIN)" run --project Harbour --name "Cabin booking" -- python3 examples/booking.py --inbox

.PHONY: link-test
link-test: build
	@test -n "$(WEBBUILDR_DIR)" || { echo 'Set WEBBUILDR_DIR to the Webbuildr checkout.' >&2; exit 1; }
	cd "$(WEBBUILDR_DIR)" && NODE_ENV=test MCATCH_BINARY="$(abspath $(BIN))" node --import tsx "$(CURDIR)/connect/test.mjs"
