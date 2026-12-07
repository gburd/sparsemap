# Bounded exhaustive checks of sm.c's per-chunk functions with libcmc.
# README.md says what is proved and over what bounds.
#
#   make check            the bounds README.md states (about 4 minutes
#                         with 16 workers)
#   make quick            the subset the mutation check runs
#   make check-degen      MIXED 0 / ~0 payloads; needs an sm_validate that
#                         rejects them (WP-H2), e.g. SM_DIR=that tree
#   make teeth            v5.9.0's sm.c must FAIL (the sm_rank NONE bug)
#   make mutants          every planted mutation must be caught
#   make SM_DIR=dir ...   check the sm.c and sm.h in another directory
#   make LIBCMC=path ...  use another libcmc checkout (default ~/ws/libcmc)
#
# libcmc is built out of tree from LIBCMC into $(B)/libcmc, so the
# library always matches the header it is compiled with.  Nothing is
# written into the libcmc checkout or this source tree.

LIBCMC ?= $(HOME)/ws/libcmc
SM_DIR ?= $(abspath ../..)
B ?= /scratch/sparsemap/wph5/build
CC ?= cc
CFLAGS ?= -O2 -g
WORKERS ?= 16

LIBCMC_A = $(B)/libcmc/libcmc.a
WARN = -std=c11 -Wall -Wextra -Wshadow -Wno-unused-function
V590 = $(B)/v5.9.0

.PHONY: all check check-degen quick teeth mutants FORCE

all: $(B)/chunk_core

$(B):
	mkdir -p $@

# libcmc's own Makefile decides whether its library is current.
$(LIBCMC_A): FORCE | $(B)
	$(MAKE) -s -C $(LIBCMC) B=$(B)/libcmc $(LIBCMC_A)

$(B)/chunk_core: chunk_core.c $(SM_DIR)/sm.c $(SM_DIR)/sm.h \
		$(LIBCMC)/include/cmc.h $(LIBCMC_A) | $(B)
	$(CC) $(WARN) -I$(SM_DIR) -I$(LIBCMC)/include $(CFLAGS) -o $@ \
	    chunk_core.c $(LIBCMC_A) -lpthread
	@want=$$(sed -n 's/^#define CMC_VERSION[^"]*"\(.*\)"/\1/p' \
	    $(LIBCMC)/include/cmc.h); \
	got=$$($@ --version | sed 's/.* //'); \
	if [ "$$want" != "$$got" ]; then \
		echo "cmc.h is $$want but the library is $$got" >&2; \
		rm -f $@; exit 1; \
	fi

check: $(B)/chunk_core
	sh check.sh $(B)/chunk_core $(WORKERS)

check-degen: $(B)/chunk_core
	sh check.sh $(B)/chunk_core $(WORKERS) degen

quick: $(B)/chunk_core
	sh check.sh $(B)/chunk_core $(WORKERS) quick

teeth: $(LIBCMC_A)
	mkdir -p $(V590)
	git -C $(SM_DIR) show v5.9.0:sm.c > $(V590)/sm.c
	git -C $(SM_DIR) show v5.9.0:sm.h > $(V590)/sm.h
	$(CC) $(WARN) -I$(V590) -I$(LIBCMC)/include $(CFLAGS) \
	    -o $(V590)/chunk_core chunk_core.c $(LIBCMC_A) -lpthread
	! $(V590)/chunk_core --model chunk --cfg slots=2 --bfs --all-props

mutants: $(LIBCMC_A)
	python3 mutants.py $(SM_DIR) $(LIBCMC) $(LIBCMC_A) $(B)/mutants
