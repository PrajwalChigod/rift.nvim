.PHONY: test test-unit test-integration lint fmt

test-unit:
	nvim --headless -u tests/minimal_init.lua -c "PlenaryBustedDirectory tests/unit { minimal_init = 'tests/minimal_init.lua' }"

# `sequential`: the integration specs share one fixture container and one
# `.rift.json`, and one of them recreates the container mid-suite. Plenary
# runs a directory's spec files in parallel by default, which makes them race.
#
# `timeout`: plenary's 50s default is per spec file and a file that overruns
# it is killed with no output at all -- the download of Node, the pyright
# bundle and two binaries happens inside the spec's own Neovim, so a cold
# artifact cache alone can exceed it.
test-integration:
	RIFT_INTEGRATION=1 nvim --headless -u tests/minimal_init.lua -c "PlenaryBustedDirectory tests/integration { minimal_init = 'tests/minimal_init.lua', sequential = true, timeout = 300000 }"

test: test-unit test-integration

lint:
	stylua --check .
	luacheck lua plugin tests

fmt:
	stylua .
