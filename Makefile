EMACS ?= emacs
DEPS_DIR ?= .deps
DEPS ?= $(DEPS_DIR)/agent-shell $(DEPS_DIR)/acp $(DEPS_DIR)/shell-maker
LOAD_PATH = -L . $(addprefix -L ,$(DEPS))

ELS = $(sort $(wildcard agent-panel*.el))
TEST_FILES = $(sort $(wildcard tests/*-tests.el))

BATCH = $(EMACS) -Q --batch --eval '(setq load-prefer-newer t)' $(LOAD_PATH)

# The commits ~/.config/doom/packages.el pins (agent-shell, acp, shell-maker).
AGENT_SHELL_SHA = 439f06176ce7429fd29405fa7766b8fddaeecce7
ACP_SHA = d88257acea098a4777366a42c177a27f0b2ca103
SHELL_MAKER_SHA = 6745635b4f5e62c3fe07a0f09b8dd4d92b79839d

.PHONY: all deps compile test clean

all: compile test

# The dependencies, at the pinned commits, fetched once into .deps/.
define pinned
	@test -d $(DEPS_DIR)/$(1) || { mkdir -p $(DEPS_DIR)/$(1) && cd $(DEPS_DIR)/$(1) && git init -q && \
	  git remote add origin $(2) && git fetch -q --depth 1 origin $(3) && git checkout -q FETCH_HEAD; }
endef

deps:
	@mkdir -p $(DEPS_DIR)
	$(call pinned,agent-shell,https://github.com/xenodium/agent-shell,$(AGENT_SHELL_SHA))
	$(call pinned,acp,https://github.com/xenodium/acp.el,$(ACP_SHA))
	$(call pinned,shell-maker,https://github.com/xenodium/shell-maker,$(SHELL_MAKER_SHA))

# Every file byte-compiled, a warning an error.
compile:
	$(BATCH) --eval '(setq byte-compile-error-on-warn t)' -f batch-byte-compile $(ELS)

# The tests, out of reach of the user's Emacs server (scripts/test.sh).
test:
	scripts/test.sh $(BATCH) -L tests -- $(TEST_FILES)

clean:
	rm -f *.elc tests/*.elc test-results.xml
