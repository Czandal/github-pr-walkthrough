NVIM ?= nvim
FILTER ?=

.PHONY: test lint format check

# Runs the suite headless with throwaway XDG directories, so no user config or state is read or written.
test:
	@tmp=$$(mktemp -d); \
	XDG_CONFIG_HOME=$$tmp/config XDG_DATA_HOME=$$tmp/data XDG_STATE_HOME=$$tmp/state XDG_CACHE_HOME=$$tmp/cache \
	$(NVIM) --headless --clean -l tests/run.lua $(FILTER); \
	code=$$?; rm -rf "$$tmp"; exit $$code

lint:
	luacheck lua plugin tests
	stylua --check lua plugin tests

format:
	stylua lua plugin tests

check: lint test
