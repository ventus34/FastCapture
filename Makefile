.PHONY: build build-release test app app-release run clean

build:
	swift build

build-release:
	swift build -c release

test:
	@if [ -d "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing" ]; then \
		swift test -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing; \
	else \
		swift test; \
	fi

app:
	./scripts/bundle_app.sh

app-release:
	./scripts/bundle_app.sh release

run: app
	open build/FastCapture.app

clean:
	swift package clean
	rm -rf build
