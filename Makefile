.PHONY: build build-daemon build-mcp test test-daemon test-mcp install install-copy verify smoke uninstall clean

build: build-daemon build-mcp

build-daemon:
	./scripts/build-daemon-app.sh

build-mcp:
	./scripts/build-mcp.sh

test: test-daemon test-mcp

test-daemon:
	cd daemon-swift && swift test -Xswiftc -warnings-as-errors

test-mcp:
	cd mcp-server && npm test

install:
	./scripts/install-plugin.sh

install-copy:
	./scripts/install-plugin.sh --copy

smoke:
	node ./scripts/smoke-test-daemon.mjs

verify:
	node ./scripts/verify-plugin-e2e.mjs

uninstall:
	./scripts/uninstall-plugin.sh

clean:
	cd daemon-swift && swift package clean
	rm -rf mcp-server/dist mcp-server/dist-test
