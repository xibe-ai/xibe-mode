# xibe-mode --- build, byte-compile, test, lint.
#
#   make            build the native grid module (xibe-grid.so)
#   make compile    byte-compile every package .el (warnings as info)
#   make test       run the decoder oracle in batch Emacs
#   make lint       byte-compile with warnings promoted to errors
#   make clean      remove build artifacts (*.so, *.elc)
#   make all        module + compile + test

EMACS   ?= emacs
CC      ?= cc
CFLAGS  ?= -std=c11 -O2 -fPIC -Wall -Wextra
LDFLAGS ?= -shared

# The .el files load the module as xibe-grid.so sitting NEXT TO
# xibe-grid.el (both on load-path), so the artifact lives at the root
# even though its source is under src/.
MODULE  := xibe-grid.so
CSRC    := src/xibe-grid.c

# Package sources: every top-level xibe*.el (xibe.el last so its
# requires resolve), then the agentty.el backward-compat shim.  Exclude
# examples/ and test/.
ELFILES := $(filter-out xibe.el,$(wildcard xibe-*.el)) xibe.el agentty.el

.PHONY: all module compile test lint clean

all: module compile test

module: $(MODULE)

$(MODULE): $(CSRC)
	$(CC) $(CFLAGS) $(LDFLAGS) $< -o $@

compile:
	$(EMACS) -Q --batch -L . \
	  --eval '(setq byte-compile-error-on-warn nil)' \
	  -f batch-byte-compile $(ELFILES)

lint:
	$(EMACS) -Q --batch -L . \
	  --eval '(setq byte-compile-error-on-warn t)' \
	  -f batch-byte-compile $(ELFILES)

test: module
	$(EMACS) -Q --batch -l test/xibe-grid-tests.el

clean:
	rm -f $(MODULE) *.elc test/*.elc
