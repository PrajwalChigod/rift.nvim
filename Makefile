.PHONY: test test-unit test-integration lint fmt

test-unit:
	nvim --headless -u tests/minimal_init.lua -c "PlenaryBustedDirectory tests/unit { minimal_init = 'tests/minimal_init.lua' }"

# `sequential`: the integration specs share one fixture container and one
# `.rift.json`, and one of them recreates the container mid-suite. Plenary
# runs a directory's spec files in parallel by default, which makes them race.
#
# `timeout`: plenary's 50s default is per spec file, and a file that overruns
# it is killed with no output at all. Provisioning happens inside the spec's
# own Neovim -- on a cold cache that means downloading Node and the pyright
# bundle, and compiling gopls from source in a builder container.
#
# It must stay above the largest `TIMEOUT` any spec sets for itself (the Go
# suite's 600s), or the harness kills the file before its own assertions can
# fail with a message that says what never happened. The CI job's
# `timeout-minutes` is the real backstop.
test-integration:
	RIFT_INTEGRATION=1 nvim --headless -u tests/minimal_init.lua -c "PlenaryBustedDirectory tests/integration { minimal_init = 'tests/minimal_init.lua', sequential = true, timeout = 900000 }"

test: test-unit test-integration

lint:
	stylua --check .
	luacheck lua plugin tests

fmt:
	stylua .
