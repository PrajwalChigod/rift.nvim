.PHONY: test test-unit test-integration lint fmt

test-unit:
	nvim --headless -u tests/minimal_init.lua -c "PlenaryBustedDirectory tests/unit { minimal_init = 'tests/minimal_init.lua' }"

test-integration:
	RIFT_INTEGRATION=1 nvim --headless -u tests/minimal_init.lua -c "PlenaryBustedDirectory tests/integration { minimal_init = 'tests/minimal_init.lua' }"

test: test-unit test-integration

lint:
	stylua --check .
	luacheck lua plugin tests

fmt:
	stylua .
