# fathom.nvim development tasks. `make` runs the unit tests.
#
#   make test        unit tests
#   make test-e2e    a real codediff.nvim in child Neovims
#   make test-file   one file: make test-file FILE=tests/test_config.lua
#   make test-all    unit and e2e
#   make test-live   real GitHub, in the sandbox tjmisko/fathom-sandbox (needs gh)
#   make bench       how long :Fathom takes to show a diff; never fails

SCRATCH := $(CURDIR)/.tests

# Reviews, caches and state written by a run stay out of your own.
SCRATCH_ENV := $(foreach kind,DATA STATE CACHE CONFIG,XDG_$(kind)_HOME=$(SCRATCH)/$(shell echo $(kind) | tr A-Z a-z))
HEADLESS := nvim --headless --noplugin
RUNNER := $(SCRATCH_ENV) $(HEADLESS) -u tests/minimal_init.lua

# gh reads its login from the real config directory, not the scratch one.
GH_LOGIN := $(or $(GH_CONFIG_DIR),$(or $(XDG_CONFIG_HOME),$(HOME)/.config)/gh)

.DEFAULT_GOAL := test
.PHONY: test test-e2e test-file test-all test-live bench deps

test: deps/mini.test
	FATHOM_SUITE=unit $(RUNNER) -c "luafile tests/run.lua"

test-file: deps
	FATHOM_FILE="$(FILE)" $(RUNNER) -c "luafile tests/run.lua"

test-e2e test-all: deps
	FATHOM_SUITE=$(@:test-%=%) $(RUNNER) -c "luafile tests/run.lua"

test-live: deps/mini.test
	FATHOM_SUITE=live GH_CONFIG_DIR="$(GH_LOGIN)" $(RUNNER) -c "luafile tests/run.lua"

bench: deps
	-$(RUNNER) -c "luafile bench/open.lua" -c "qa!"

# codediff downloads its native library on first use; tests/deps.lua does
# that here, so no test waits on it.
deps: deps/mini.test deps/codediff.nvim
	$(HEADLESS) -u tests/e2e/child_init.lua -c "luafile tests/deps.lua"

deps/mini.test:
	git clone --quiet --depth 1 https://github.com/nvim-mini/mini.test $@

deps/codediff.nvim:
	git clone --quiet --depth 1 https://github.com/esmuellert/codediff.nvim $@
