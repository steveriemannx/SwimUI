# SwimUI -- developer entry points.
#
# SwimUI = the Swim language (Swift syntax compiled directly to C) + the native
# `Dui` module over dui/Skia + the SwiftUI-shaped view layer in examples/ui.
#
# The compiler is self-hosted (`src/swim/`) and bootstrapped by the hand-written
# C seed compiler (`cseed/`); the only build dependency is a C11 compiler.
#
#   make help           list the targets
#   make test           run the Swim language test suite
#   make check          type-check every program in the repository
#   make native         build the native Dui binding (libswimdui)
#   make demo           build the binding if needed, then run the demo
#   make bootstrap      cc -> cseed -> Stage 1 -> Stage 2 + fixed-point check
#
# Variables (override on the command line):
#   CC = cc                 C compiler for the seed compiler and the runtime
#   SWIM = ./bin/Swim       the compiler to use
#   DUI_PREFIX = $(ROOT)/.dui-prefix
#                           the installed dui the binding links against
#   SWIMDUI_WAYLAND = ON    for a dui built with the Wayland backend

CC ?= cc
SWIM ?= ./bin/Swim
ROOT := $(shell pwd)
DUI_PREFIX ?= $(ROOT)/.dui-prefix

# The test scripts and scripts/run-demo.sh honour SWIM_BIN; export it so
# `make SWIM=build/cseed-stage1/swim test` drives the compiler under test.
export SWIM_BIN = $(SWIM)

.PHONY: all help test test-binding test-all check examples native demo \
        demo-snapshot version clean runtime cseed cseed-diff bootstrap \
        bootstrap-from-c stage1 stage2

all: help

help:
	@echo "SwimUI -- make targets"
	@echo
	@echo "  make test           run the Swim language test suite (tests/run_tests.sh)"
	@echo "  make test-binding   run the end-to-end Dui binding test (tests/binding_test.sh)"
	@echo "  make test-all       both suites"
	@echo "  make check          type-check examples, tests and examples/ui"
	@echo "  make examples       run the console example programs"
	@echo "  make native         build the native Dui binding into build/native"
	@echo "  make demo           build (if needed) and run examples/ui/LibraryApp.sw"
	@echo "  make demo-snapshot  run the demo, write build/demo.png and quit"
	@echo "  make bootstrap      cc -> cseed -> Stage 1 -> Stage 2 fixed point"
	@echo "  make bootstrap-from-c  same as bootstrap"
	@echo "  make stage1         build the self-hosted compiler (build/cseed-stage1/swim)"
	@echo "  make stage2         Stage 1 builds itself (build/cseed-stage2/swim)"
	@echo "  make cseed          build the hand-written C seed compiler"
	@echo "  make cseed-diff     run the C seed differential harnesses"
	@echo "  make runtime        compile-check the C runtime"
	@echo "  make version        print the compiler version"
	@echo "  make clean          remove build output and caches"
	@echo
	@echo "  Variables: SWIM=$(SWIM)  CC=$(CC)  DUI_PREFIX=$(DUI_PREFIX)"
	@echo "  Build dui first:  cmake --install <dui>/build --prefix $(DUI_PREFIX)"
	@echo "  Then run:         make native && make demo"

test:
	sh tests/run_tests.sh

# The end-to-end test of the Dui binding: the raw module, the view layer and
# the demo, all driven headlessly through SWIMDUI_IMAGE / SWIMDUI_QUIT_MS.
# It needs the native binding built (`make native`).
test-binding:
	sh tests/binding_test.sh

test-all: test test-binding

# Type-check (no link, no window) everything the repository ships.
check:
	@set -e; \
	for f in examples/*.sw examples/programs/*.sw tests/cases/*.sw \
	         tests/projects/*/main.sw tests/extern/*/main.sw; do \
		flags=""; \
		if [ -f "$${f%.sw}.flags" ]; then flags="$$(cat "$${f%.sw}.flags")"; fi; \
		printf 'check %s\n' "$$f"; \
		$(SWIM) check $$flags "$$f"; \
	done
	@set -e; \
	for f in examples/ui/*.sw; do \
		[ -f "$$f" ] || continue; \
		printf 'check %s\n' "$$f"; \
		SWIM_PATH="$(ROOT)/examples/ui" $(SWIM) check "$$f"; \
	done
	@set -e; \
	for f in tests/binding/*.sw; do \
		[ -f "$$f" ] || continue; \
		printf 'check %s\n' "$$f"; \
		SWIM_PATH="$(ROOT)/examples/ui" $(SWIM) check "$$f"; \
	done
	@echo "all programs type-check"

# Run every console example in turn and report OK/FAIL (no GUI involved).
examples:
	@for f in examples/*.sw examples/programs/*.sw; do \
		printf '%-44s' "$$f"; \
		if $(SWIM) run "$$f" >/dev/null 2>&1; then echo OK; else echo FAIL; fi; \
	done

native:
	DUI_PREFIX="$(DUI_PREFIX)" ./scripts/build-native.sh

demo:
	./scripts/run-demo.sh

demo-snapshot:
	./scripts/run-demo.sh --smoke

# ---------------------------------------------------------------------------
# C runtime: the six swimrt translation units plus SwimUI's own native binding
# (swimdui.c links dui's C API, hence -I native/include).
# ---------------------------------------------------------------------------
runtime:
	@for f in runtime/swimrt_core.c runtime/swimrt_collections.c \
		runtime/swimrt_call.c runtime/swimrt_builtin.c \
		runtime/swimrt_error.c runtime/swimrt_system.c \
		runtime/swimdui.c; do \
		$(CC) -std=c11 -Wall -Wextra -Wno-unused-parameter -c "$$f" \
			-I runtime -I native/include -o /dev/null || exit 1; \
	done
	@echo "C runtime compiles cleanly"

# ---------------------------------------------------------------------------
# Hand-written C seed compiler (docs/cseed.md)
# ---------------------------------------------------------------------------
CSEED_SRC := $(wildcard cseed/src/*.c)
CSEED_BIN := build/cseed/cseed

# The bootstrapped compilers, in the order the C seed produces them.
CSEED_STAGE1 := build/cseed-stage1/swim
CSEED_STAGE2 := build/cseed-stage2/swim

cseed: $(CSEED_BIN)

$(CSEED_BIN): $(CSEED_SRC)
	@mkdir -p $(dir $(CSEED_BIN))
	$(CC) -std=c11 -O2 -Wall -Wextra -Wno-unused-parameter $(CSEED_SRC) -o $(CSEED_BIN)

# Differential harnesses for the C seed: both sides are native (the seed is
# compared against the self-hosted compiler).
cseed-diff:
	@found=0; for h in tests/bootstrap/cseed_*_diff.sh; do \
		[ -f "$$h" ] || continue; \
		found=1; \
		echo "== $$h"; \
		sh "$$h" || exit 1; \
	done; \
	if [ "$$found" = "0" ]; then \
		echo "cseed-diff: no harnesses at tests/bootstrap/cseed_*_diff.sh; skipped"; \
	fi


# Build the compiler from source with only the C toolchain:
# cc -> cseed -> Stage 1 -> Stage 2, then verify the fixed point.
bootstrap:
	./scripts/bootstrap-from-c.sh

bootstrap-from-c: bootstrap

# Stage 1: the C seed compiles the self-hosted compiler.
stage1: cseed
	@mkdir -p $(dir $(CSEED_STAGE1))
	$(CSEED_BIN) build src/swim/main.sw -o $(CSEED_STAGE1)

# Stage 2: Stage 1 compiles the self-hosted compiler (must emit identical C).
stage2: stage1
	@mkdir -p $(dir $(CSEED_STAGE2))
	$(CSEED_STAGE1) build src/swim/main.sw -o $(CSEED_STAGE2)


version:
	$(SWIM) version

clean:
	rm -rf build .Swim-cache
	rm -f examples/*.c examples/programs/*.c examples/ui/*.c \
		tests/cases/*.c tests/projects/*/*.c
	@echo "clean: removed build/ and caches (the installed dui in .dui-prefix/ is kept)"
