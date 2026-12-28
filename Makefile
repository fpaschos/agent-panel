EMACS ?= emacs
DEPS_DIR ?= .deps
DEPS ?= $(DEPS_DIR)/agent-shell $(DEPS_DIR)/acp $(DEPS_DIR)/shell-maker
LOAD_PATH = -L . $(addprefix -L ,$(DEPS))

ELS = $(sort $(wildcard agent-panel*.el))
TEST_FILES = $(sort $(wildcard tests/*-tests.el))

BATCH = $(EMACS) -Q --batch --eval '(setq load-prefer-newer t)' $(LOAD_PATH)

# The commits agent-panel is tested against (agent-shell, acp, shell-maker).
AGENT_SHELL_SHA = 439f06176ce7429fd29405fa7766b8fddaeecce7
ACP_SHA = d88257acea098a4777366a42c177a27f0b2ca103
SHELL_MAKER_SHA = 6745635b4f5e62c3fe07a0f09b8dd4d92b79839d
# package-lint, for `make lint`.
PACKAGE_LINT_SHA = 1865be780a16098f972fef50a52b21ca6ee04df9

.PHONY: all deps compile lint package-lint checkdoc melpazoid test clean

all: compile lint test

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
	$(call pinned,package-lint,https://github.com/purcell/package-lint,$(PACKAGE_LINT_SHA))

# Every file byte-compiled, a warning an error.
compile:
	$(BATCH) --eval '(setq byte-compile-error-on-warn t)' -f batch-byte-compile $(ELS)

# What MELPA checks: package-lint (it reads MELPA's index, so it needs the
# network once), then checkdoc on every docstring.
lint: package-lint checkdoc

package-lint:
	$(BATCH) -L $(DEPS_DIR)/package-lint \
	  --eval "(require 'package)" \
	  --eval "(setq package-user-dir (expand-file-name \"$(DEPS_DIR)/elpa\"))" \
	  --eval "(add-to-list 'package-archives '(\"melpa\" . \"https://melpa.org/packages/\") t)" \
	  --eval "(package-initialize)" \
	  --eval "(unless package-archive-contents (package-refresh-contents))" \
	  --eval "(require 'package-lint)" \
	  --eval "(setq package-lint-main-file \"agent-panel.el\")" \
	  -f package-lint-batch-and-exit $(ELS)

checkdoc:
	$(BATCH) -l scripts/checkdoc-batch.el $(ELS)

# MELPA's review in a container with the newest Emacs (Docker; a warning
# fails it): scripts/melpazoid.sh, as CI runs it.
melpazoid:
	DEPS_DIR=$(DEPS_DIR) scripts/melpazoid.sh

# The tests, out of reach of the user's Emacs server (scripts/test.sh).
test:
	scripts/test.sh $(BATCH) -L tests -- $(TEST_FILES)

clean:
	rm -f *.elc tests/*.elc test-results.xml
