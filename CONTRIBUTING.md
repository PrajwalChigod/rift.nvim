# Contributing

## Tests

```sh
make lint          # stylua --check and luacheck; `make fmt` fixes formatting
make test-unit     # needs plenary.nvim, found through $PLENARY_DIR
```

CI checks formatting with stylua 2.5.2. Use that version locally: others
may format some code differently and fail the check.

The integration suite runs real servers against fixture containers, so it
needs a Docker daemon and takes a few minutes:

```sh
tests/integration/setup.sh     # builds the fixture images, (re)creates the containers
make test-integration
```

`setup.sh` recreates the `rift-it-*` containers. Once they exist, start and
stop them rather than running it again, unless a fixture image changed.
