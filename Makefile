# clear-ls build
#
#   make            build bin/clear-ls (fetches and compiles pinned deps)
#   make release    optimised build (use this for editor use)
#   make spec       run specs
#   make spec-fast  run specs without the `slow` tag (real compiler, real stdlib, timers)
#   make format     format Crystal sources (crystal tool format)
#   make format-check   fail if any Crystal source is not formatted
#   make verify-static   check no dynamic Tree-sitter dependency
#   make grammar-check   parse the Crystal stdlib, list grammar failures
#   make grammar-check-ext   same for lib/ and tools/external (Marten, Athena)
#   make grammar-test    run the grammar's corpus tests (tree-sitter test)
#   make grammar-update  re-fetch vendor/tree-sitter-crystal at GRAMMAR_REV
#   make syntax-gen      regenerate src/clear_ls/syntax/kinds.cr
#   make probes          build analysis probes into bin/probes/ (tools/README.md)
#   make macro-parity    run all macro parity checks against Crystal (issue #49)
#   make lsp-check       Python stdio LSP feature suite (tools/lsp_suite/)
#   make nvim-check      headless Neovim real-editor E2E checks (tools/nvim/)
#   make distclean  remove deps and build outputs

CRYSTAL ?= crystal
SHARDS ?= shards
CC ?= cc
AR ?= ar
GIT ?= git
TREE_SITTER_CLI ?= tree-sitter

TREE_SITTER_REPO ?= https://github.com/tree-sitter/tree-sitter
TREE_SITTER_REV ?= v0.26.9
# clear-ls's own grammar: the fork of crystal-lang-tools/
# tree-sitter-crystal (upstream 50ca9e6 plus clear-ls's commits on `main`).
# To try unpushed grammar commits, override GRAMMAR_REPO with the path
# of a local clone, e.g.
#   make grammar-update GRAMMAR_REPO=/path/to/tree-sitter-crystal
GRAMMAR_REPO ?= https://github.com/TunkShif/tree-sitter-crystal
GRAMMAR_REV ?= ae4743f868604ff089def5fe4c6c453f3ce5a74c

ROOT := $(abspath .)
VENDOR := $(ROOT)/vendor
BUILD := $(ROOT)/build
TS_DIR := $(VENDOR)/tree-sitter
GRAMMAR_DIR := $(VENDOR)/tree-sitter-crystal
LIB_DIR := $(BUILD)/lib
PC_DIR := $(BUILD)/pkgconfig
TS_LIB := $(LIB_DIR)/libtree-sitter.a
GRAMMAR_LIB := $(LIB_DIR)/libtree-sitter-crystal.a
TS_PC := $(PC_DIR)/tree-sitter.pc
GRAMMAR_PC := $(PC_DIR)/tree-sitter-crystal.pc
BIN := bin/clear-ls

CFLAGS ?= -O2
CFLAGS += -fPIC
# Tree-sitter uses libc malloc rather than the binding's default Boehm GC
# hook: 17 MB vs 282 MB GC heap for the parsed stdlib, and ~4.7x faster
# parallel parsing. Native trees are freed by `Tree#finalize`.
CRYSTAL_FLAGS ?= -Dcrystal_tree_sitter_no_init

export CRYSTAL_CACHE_DIR ?= $(ROOT)/.crystal-cache
export PKG_CONFIG_PATH := $(PC_DIR):$(PKG_CONFIG_PATH)

SOURCES := $(shell find src -name '*.cr' 2>/dev/null)
# Formatted with `crystal tool format`. tools/fixtures/ is test input
# (positions and layout matter) and stays as written.
FORMAT_PATHS := src spec tools/build/gen_syntax.cr tools/probes

.PHONY: all build release deps spec spec-fast format format-check verify-static grammar-check grammar-check-ext grammar-test grammar-update syntax-gen probes macro-parity lsp-check nvim-check showcase clean distclean

all: build

build: $(BIN)

# The files `deps` makes: real prerequisites, unlike the phony `deps`,
# which would rebuild every target that names it (a debug `$(BIN)` over
# a release one on each `make spec` or `make verify-static`).
DEP_FILES := lib/tree_sitter $(TS_PC) $(GRAMMAR_PC)

deps: $(DEP_FILES)

$(BIN): $(DEP_FILES) $(SOURCES)
	@mkdir -p bin
	$(CRYSTAL) build $(CRYSTAL_FLAGS) src/main.cr -o $(BIN)

release: deps
	@mkdir -p bin
	$(CRYSTAL) build --release $(CRYSTAL_FLAGS) src/main.cr -o $(BIN)

spec: deps $(BIN)
	$(CRYSTAL) spec $(CRYSTAL_FLAGS)

spec-fast: deps $(BIN)
	$(CRYSTAL) spec $(CRYSTAL_FLAGS) --tag '~slow'

format:
	$(CRYSTAL) tool format $(FORMAT_PATHS)

format-check:
	$(CRYSTAL) tool format --check $(FORMAT_PATHS)

lib/tree_sitter: shard.yml
	$(SHARDS) install
	@touch $@

$(TS_DIR):
	$(GIT) clone --quiet --depth 1 --branch $(TREE_SITTER_REV) $(TREE_SITTER_REPO) $@

$(GRAMMAR_DIR):
	$(GIT) clone --quiet $(GRAMMAR_REPO) $@
	$(GIT) -C $@ checkout --quiet $(GRAMMAR_REV)

# After a GRAMMAR_REV bump: fetch and check out the pinned commit,
# rebuild the grammar archive (then `make` relinks clear-ls).
grammar-update:
	@test -d $(GRAMMAR_DIR) || $(MAKE) $(GRAMMAR_DIR)
	$(GIT) -C $(GRAMMAR_DIR) remote set-url origin $(GRAMMAR_REPO)
	$(GIT) -C $(GRAMMAR_DIR) fetch --quiet origin $(GRAMMAR_REV)
	$(GIT) -C $(GRAMMAR_DIR) checkout --quiet $(GRAMMAR_REV)
	rm -f $(GRAMMAR_LIB) $(GRAMMAR_PC) $(BUILD)/obj/crystal-*.o
	$(MAKE) $(GRAMMAR_PC)

$(TS_LIB): | $(TS_DIR)
	@mkdir -p $(BUILD)/obj $(LIB_DIR)
	$(CC) $(CFLAGS) -I$(TS_DIR)/lib/include -I$(TS_DIR)/lib/src -c $(TS_DIR)/lib/src/lib.c -o $(BUILD)/obj/tree-sitter.o
	$(AR) rcs $@ $(BUILD)/obj/tree-sitter.o

# Tree-sitter emits `#pragma clang optimize off` / `#pragma GCC optimize ("O0")`
# at the top of generated parser.c to avoid slow builds on giant lexers; our
# `ts_lex` is small (~140 KB) and compiles in ~2 s at -O2, cutting its code size
# more than half and speeding up stdlib parsing by ~10-15%.
$(GRAMMAR_LIB): | $(GRAMMAR_DIR)
	@mkdir -p $(BUILD)/obj $(LIB_DIR)
	sed -e 's/#pragma clang optimize off//' -e 's/#pragma GCC optimize ("O0")//' $(GRAMMAR_DIR)/src/parser.c > $(BUILD)/obj/crystal-parser.c
	$(CC) $(CFLAGS) -I$(GRAMMAR_DIR)/src -c $(BUILD)/obj/crystal-parser.c -o $(BUILD)/obj/crystal-parser.o
	rm -f $(BUILD)/obj/crystal-parser.c
	$(CC) $(CFLAGS) -I$(GRAMMAR_DIR)/src -c $(GRAMMAR_DIR)/src/scanner.c -o $(BUILD)/obj/crystal-scanner.o
	$(AR) rcs $@ $(BUILD)/obj/crystal-parser.o $(BUILD)/obj/crystal-scanner.o

# Local pkg-config files name the archives directly so the linker cannot
# pick a same-named shared library from the system.
$(TS_PC): $(TS_LIB)
	@mkdir -p $(PC_DIR)
	@printf 'Name: tree-sitter\nDescription: static runtime\nVersion: %s\nLibs: %s\nCflags:\n' \
	  "$(TREE_SITTER_REV)" "$(TS_LIB)" > $@

$(GRAMMAR_PC): $(GRAMMAR_LIB)
	@mkdir -p $(PC_DIR)
	@printf 'Name: tree-sitter-crystal\nDescription: static grammar\nVersion: 0\nLibs: %s\nCflags:\n' \
	  "$(GRAMMAR_LIB)" > $@

verify-static: $(BIN)
	@if command -v ldd >/dev/null 2>&1 && ldd $(BIN) | grep -q tree-sitter; then \
	  echo "FAIL: dynamic tree-sitter dependency"; ldd $(BIN); exit 1; fi
	@if command -v otool >/dev/null 2>&1 && otool -L $(BIN) | grep -q tree-sitter; then \
	  echo "FAIL: dynamic tree-sitter dependency"; otool -L $(BIN); exit 1; fi
	@nm $(BIN) | grep -qE ' T _?tree_sitter_crystal$$' || { echo "FAIL: grammar not embedded"; exit 1; }
	@nm $(BIN) | grep -qE ' T _?ts_parser_new$$' || { echo "FAIL: runtime not embedded"; exit 1; }
	@echo "OK: tree-sitter runtime and crystal grammar statically linked"

STDLIB := $(shell $(CRYSTAL) env CRYSTAL_PATH 2>/dev/null | tr ':' '\n' | grep -v '^lib$$' | tail -1)

grammar-check: | $(GRAMMAR_DIR)
	@mkdir -p $(BUILD)
	@find $(STDLIB) -name '*.cr' | sort > $(BUILD)/stdlib-files.txt
	@cd $(GRAMMAR_DIR) && $(TREE_SITTER_CLI) parse -r -q -s --paths $(BUILD)/stdlib-files.txt 2>&1 | \
	  sed 's|$(STDLIB)/||' | grep -E 'ERROR|MISSING|Total parses' || true

# lib/ (shards) and the external projects of tools/bench/external.sh.
EXTERNAL := $(wildcard tools/external/marten/src tools/external/athena/src)

grammar-check-ext: | $(GRAMMAR_DIR)
	@mkdir -p $(BUILD)
	@find -L lib $(EXTERNAL) -name '*.cr' | sed 's|^|$(ROOT)/|' | sort > $(BUILD)/external-files.txt
	@cd $(GRAMMAR_DIR) && $(TREE_SITTER_CLI) parse -r -q -s --paths $(BUILD)/external-files.txt 2>&1 | \
	  sed 's|$(ROOT)/||' | grep -E 'ERROR|MISSING|Total parses' || true

grammar-test: | $(GRAMMAR_DIR)
	@cd $(GRAMMAR_DIR) && $(TREE_SITTER_CLI) test -r 2>&1 | grep -E 'Total parses|✗|failure' || true

syntax-gen: | $(GRAMMAR_DIR)
	$(CRYSTAL) run tools/build/gen_syntax.cr -- $(GRAMMAR_DIR)/src/node-types.json src/clear_ls/syntax/kinds.cr

PROBES := $(patsubst tools/probes/%.cr,bin/probes/%,$(wildcard tools/probes/*.cr))

probes: $(PROBES)

bin/probes/%: tools/probes/%.cr $(wildcard tools/probes/support/*.cr) $(DEP_FILES) $(SOURCES)
	@mkdir -p bin/probes
	$(CRYSTAL) build --release $(CRYSTAL_FLAGS) $< -o $@

macro-parity: bin/probes/macro_eval_batch bin/probes/macro_book_probe
	python3 tools/macros/parity/api_matrix.py --check tools/macros/parity/baseline_1.22.json
	python3 tools/macros/parity/method_fuzz.py --random 200
	python3 tools/macros/parity/ast_roundtrip.py
	python3 tools/macros/parity/macro_book_diff.py

# Python stdio feature & semantics suite (multi-server, real Crystal stdlib).
LSP_SUITE_SERVERS ?= clear-ls
LSP_SUITE_ARGS ?= --exclude-tag tradeoffs
lsp-check: release
	python3 tools/lsp_suite/cli.py --server $(LSP_SUITE_SERVERS) $(LSP_SUITE_ARGS)

# Copies each fixture project to a temp dir and drives the release binary
# from headless Neovim for real-editor E2E checks (completion/snippets,
# WorkspaceEdit application, autotrigger, multi-root, LspProgress, compiler).
NVIM ?= nvim
NVIM_CHECKS ?= editing snippets navigation annotations multiroot progress compiler entries

nvim-check: release
	@for c in $(NVIM_CHECKS); do echo "== $$c"; tools/nvim/run.sh $$c || exit 1; done

SHOWCASE_ONLY ?=
showcase:
	python3 tools/showcase/generate.py $(if $(SHOWCASE_ONLY),--only $(SHOWCASE_ONLY),)

clean:
	rm -rf bin $(CRYSTAL_CACHE_DIR)

distclean: clean
	rm -rf $(BUILD) $(VENDOR) lib
