# agentty-mode — build the native grid decoder module.
#
#   make          build agentty-grid.so
#   make clean    remove build artifacts (*.so, *.elc)
#   make test     run the decoder oracle in batch Emacs

CC      ?= cc
EMACS   ?= emacs
CFLAGS  ?= -std=c11 -O2 -fPIC -Wall -Wextra
LDFLAGS ?= -shared

MODULE  := agentty-grid.so
SRC     := agentty-grid.c

.PHONY: all clean test

all: $(MODULE)

$(MODULE): $(SRC)
	$(CC) $(CFLAGS) $(LDFLAGS) $< -o $@

test: $(MODULE)
	$(EMACS) -Q --batch -L . -l tests-oracle.el

clean:
	rm -f $(MODULE) *.elc
