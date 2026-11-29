# One-command workflows. Xcode is used through DEVELOPER_DIR so the system's
# xcode-select setting does not matter.
export DEVELOPER_DIR ?= /Applications/Xcode.app/Contents/Developer
DERIVED := .build/DerivedData
XCB := xcodebuild -project Kosarakshaka.xcodeproj -scheme Kosarakshaka -destination 'platform=macOS' -derivedDataPath $(DERIVED)

.PHONY: project build run sandbox release dmg test unit-test ui-test perf-test check notices licenses clean
SANDBOX ?= $(CURDIR)/.build/sandbox

project:            ## Generate Kosarakshaka.xcodeproj from project.yml
	xcodegen generate --quiet

build: project notices
	$(XCB) -configuration Debug build -quiet

run: build          ## Launch the debug app against your real home folder (nothing is removed without review)
	open $(DERIVED)/Build/Products/Debug/Kosarakshaka.app

sandbox: build      ## Launch against a fresh sandbox home with seeded history (safe to click anything)
	open -n $(DERIVED)/Build/Products/Debug/Kosarakshaka.app --args -KosaSandbox $(SANDBOX) -KosaSandboxReset -KosaSeedHistory

unit-test: project notices
	$(XCB) -only-testing:KosaCoreTests test -quiet

ui-test: project notices
	$(XCB) -only-testing:KosarakshakaUITests test -quiet

test: project notices licenses   ## Everything: licence gate, unit + integration, UI journeys (not the hitch tests)
	$(XCB) test -skip-testing:KosarakshakaUITests/MotionPerformanceTests -quiet

perf-test: project notices      ## Hitch tests (T-088) in the optimised, non-shipping Profile build. Physical Mac, other apps quit.
	$(XCB) -configuration Profile -only-testing:KosarakshakaUITests/MotionPerformanceTests test
	scripts/check-no-test-hooks.sh $(DERIVED)/Build/Products/Profile/Kosarakshaka.app && { echo "expected the Profile app to carry the marker"; exit 1; } || echo "release guard refuses the Profile app: OK"

release:            ## Developer ID–signed Release; notarised, stapled and packaged as a .dmg when the notary profile exists
	scripts/release.sh

dmg:                ## Rebuild only the signed, notarised .dmg from the last notarised release
	scripts/dmg.sh

licenses:           ## Licence gate: may we ship what is in the build?
	scripts/license-gate.sh

notices:            ## Regenerate THIRD_PARTY_NOTICES.md
	scripts/notices.sh

check: licenses     ## The local gate
	scripts/name-guard.sh --self-test
	scripts/name-guard.sh
	scripts/notices.sh --check
	scripts/notices.sh --self-test
	$(MAKE) unit-test

clean:
	rm -rf .build Kosarakshaka.xcodeproj
