# SwimUI -- developer entry points.
#
# SwimUI = the Swim language (Swift syntax compiled directly to C) + the native
# `Dui` module over dui/Skia + the SwiftUI-shaped view layer in examples/ui.
#
#   make help           list the targets
#   make test           run the Swim compiler test suite
#   make check          type-check every program in the repository
#   make native         build the native Dui binding (libswimdui)
#   make demo           build the binding if needed, then run the demo
#
# Variables (override on the command line):
#   PYTHON = python3        Python 3 interpreter
#   DUI_PREFIX = .dui-prefix  the installed dui the binding links against
#   SWIMDUI_WAYLAND = ON    for a dui built with the Wayland backend

PYTHON ?= python3
SWIM   := ./bin/Swim
ROOT   := $(shell pwd)
DUI_PREFIX ?= $(ROOT)/.dui-prefix

.PHONY: all help test test-binding test-all check examples native demo \
        demo-snapshot version clean

all: help

help:
	@echo "SwimUI -- make targets"
	@echo
	@echo "  make test           run the Swim compiler test suite (tests/run_tests.py)"
	@echo "  make test-binding   run the end-to-end Dui binding test (tests/binding_test.py)"
	@echo "  make test-all       both suites"
	@echo "  make check          type-check examples, tests and examples/ui"
	@echo "  make examples       run the console example programs"
	@echo "  make native         build the native Dui binding into build/native"
	@echo "  make demo           build (if needed) and run examples/ui/LibraryApp.sw"
	@echo "  make demo-snapshot  run the demo, write build/demo.png and quit"
	@echo "  make version        print the compiler version"
	@echo "  make clean          remove build output and caches"
	@echo
	@echo "  Variables: PYTHON=$(PYTHON)  DUI_PREFIX=$(DUI_PREFIX)"
	@echo "  Build dui first:  cmake --install <dui>/build --prefix $(DUI_PREFIX)"
	@echo "  Then run:         make native && make demo"

test:
	$(PYTHON) tests/run_tests.py

# The end-to-end test of the Dui binding: the raw module, the view layer and
# the demo, all driven headlessly through SWIMDUI_IMAGE / SWIMDUI_QUIT_MS.
# It needs the native binding built (`make native`); tests/binding_test.py
# checks that itself and reports the missing library instead of failing oddly.
test-binding:
	@if [ -f tests/binding_test.py ]; then \
		$(PYTHON) tests/binding_test.py; \
	else \
		echo "make test-binding: tests/binding_test.py is missing from the checkout."; \
		echo "The C-level test is tests/native/smoke.c (see docs/dui.md, \"Testing\")."; \
	fi

test-all: test test-binding

# Type-check (no link, no window) everything the repository ships.
check:
	@set -e; \
	for f in examples/*.sw examples/programs/*.sw tests/cases/*.sw \
	         tests/projects/*/main.sw; do \
		flags=""; \
		if [ -f "$${f%.sw}.flags" ]; then flags="$$(cat "$${f%.sw}.flags")"; fi; \
		printf 'check %s\n' "$$f"; \
		$(SWIM) check $$flags "$$f"; \
	done
	@if ls examples/ui/*.sw >/dev/null 2>&1; then \
		for f in examples/ui/*.sw; do \
			printf 'check %s\n' "$$f"; \
			SWIM_PATH="$(ROOT)/examples/ui" $(SWIM) check "$$f" || exit 1; \
		done; \
	else \
		echo "check: examples/ui has no .sw programs; skipped"; \
	fi
	@if ls tests/binding/*.sw >/dev/null 2>&1; then \
		for f in tests/binding/*.sw; do \
			printf 'check %s\n' "$$f"; \
			SWIM_PATH="$(ROOT)/examples/ui" $(SWIM) check "$$f" || exit 1; \
		done; \
	fi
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

version:
	$(SWIM) version

clean:
	rm -rf build .Swim-cache
	rm -rf src/swimc/__pycache__ tests/__pycache__ __pycache__
	rm -f examples/*.c examples/programs/*.c
	find . -name '*.pyc' -delete 2>/dev/null || true
	@echo "clean: removed build/ and caches (the installed dui in .dui-prefix/ is kept)"
