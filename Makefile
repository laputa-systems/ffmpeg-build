export TMPDIR := $(CURDIR)/.work/tmp
XSH ?= sh bootstrap/buildlib-tasks
XSHT ?= sh bootstrap/xsht
HOST_OS := $(shell uname -s)
HOST_ARCH := $(shell uname -m)
ifeq ($(HOST_OS),Darwin)
TARGET ?= aarch64-apple-darwin
else ifeq ($(filter aarch64 arm64,$(HOST_ARCH)),$(HOST_ARCH))
TARGET ?= aarch64-unknown-linux-musl
else
TARGET ?= x86_64-unknown-linux-musl
endif
PROFILES ?= play-sdk tools runtime $(if $(filter x86_64-unknown-linux-musl,$(TARGET)),fixtures)
VERSION = $(shell mkdir -p "$(TMPDIR)" && $(XSH) build.xsh version)

ifneq ($(findstring linux,$(TARGET)),)
build_profile = scripts/linux-build.sh $(TARGET) $(1)
verify_archive = scripts/linux-qualify.sh $(1)
else
build_profile = $(XSH) build.xsh build --target $(TARGET) --profile $(1) && $(XSH) build.xsh audit --target $(TARGET) --profile $(1)
verify_archive = $(XSH) build.xsh qualify --archive $(1)
endif

.PHONY: fetch build package verify lint test coverage clean mutants-diff mutants-xsh

fetch:
	mkdir -p "$(TMPDIR)"
	@set -eu; for profile in $(PROFILES); do $(XSH) build.xsh fetch --target $(TARGET) --profile $$profile; done

build:
	mkdir -p "$(TMPDIR)"
	@set -eu; for profile in $(PROFILES); do \
		$(call build_profile,$$profile); \
		$(XSH) build.xsh package --target $(TARGET) --profile $$profile; \
	done

package:
	mkdir -p "$(TMPDIR)"
	@set -eu; for profile in $(PROFILES); do $(XSH) build.xsh package --target $(TARGET) --profile $$profile; done

verify:
	mkdir -p "$(TMPDIR)"
	@set -eu; version=$(VERSION); for profile in $(PROFILES); do \
		$(call verify_archive,dist/ffmpeg-$$profile-$$version-$(TARGET).tar.xz); \
	done

test:
	mkdir -p "$(TMPDIR)"
	$(XSHT) test

# XSH mutation check: disable one profile-validation refusal at a time and
# require its native test to fail. With BASE set, only changed modules run.
mutants-diff:
	@test -n "$(BASE)" -a -n "$(SHARD)" || { printf '%s\n' 'set BASE and SHARD'; exit 2; }
	@BASE="$(BASE)" $(XSH) scripts/xsh_mutants.xsh

mutants-xsh:
	$(XSH) scripts/xsh_mutants.xsh

coverage:
	mkdir -p "$(TMPDIR)/coverage"
	$(XSHT) test --cov --cov-json "$(TMPDIR)/coverage/coverage.json"

lint:
	mkdir -p "$(TMPDIR)"
	$(XSHT) check build.xsh scripts tests .github/scripts
	shellcheck -S warning scripts/*.sh tests/*.sh

clean:
	@for parent in ./.work; do \
	  if test -L "$$parent"; then printf '%s\n' "make clean: $$parent must be a local directory" >&2; exit 1; fi; \
	done
	@for artifact in ./dist ./.work/build ./.work/stage; do \
	  if test -L "$$artifact" || { test -e "$$artifact" && ! test -d "$$artifact"; }; then \
	    printf '%s\n' "make clean: $$artifact must be a local build directory" >&2; exit 1; \
	  fi; \
	done
	rm -rf -- ./dist ./.work/build ./.work/stage
