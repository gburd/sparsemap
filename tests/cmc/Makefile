# Bounded exhaustive checks of sm.c's per-chunk functions with libcmc.
#
#   make                       build ./chunk_core against ../../sm.c
#   make check                 run every model at its documented bound
#   make SM_DIR=/path/to/dir   check another sm.c (e.g. a release
#                              extracted with git show v5.9.0:sm.c)
#   make LIBCMC=/path          use another libcmc checkout (built)
#
# Build output goes to $(B), never into the source tree.

LIBCMC ?= $(HOME)/ws/libcmc
SM_DIR ?= $(abspath ../..)
B ?= /scratch/sparsemap/wph5/build
CC ?= cc
CFLAGS ?= -O2 -g
SLOTS ?= 4

ALL_CFLAGS = -std=c11 -Wall -Wextra -Wno-unused-function -I$(SM_DIR) \
	-I$(LIBCMC)/include $(CFLAGS)

.PHONY: all check

all: $(B)/chunk_core

$(B):
	mkdir -p $@

$(B)/chunk_core: chunk_core.c $(SM_DIR)/sm.c $(SM_DIR)/sm.h \
		$(LIBCMC)/include/cmc.h $(LIBCMC)/build/libcmc.a | $(B)
	$(CC) $(ALL_CFLAGS) -o $@ chunk_core.c $(LIBCMC)/build/libcmc.a -lpthread

check: $(B)/chunk_core
	$(B)/chunk_core --model chunk --cfg slots=$(SLOTS) --bfs --all-props
