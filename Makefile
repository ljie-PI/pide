.PHONY: test check format

test:
	@set -e; \
	for f in tests/smoke.lua tests/test_*.lua; do \
		[ -f "$$f" ] || continue; \
		nvim --headless -u tests/minimal_init.lua -l "$$f"; \
	done

check:
	luacheck lua plugin tests
	stylua --check lua plugin tests

format:
	stylua lua plugin tests
