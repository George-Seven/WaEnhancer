.DEFAULT_GOAL := build
SHELL := /bin/bash

IMAGE ?= waenhancer-builder:local
WORKERS ?= 2
UNSIGNED ?= 0
SDK_VOLUME ?= android-sdk-cache
GRADLE_VOLUME ?= gradle-cache
SIGNING_VOLUME ?= android-signing
M2_VOLUME ?= waenhancer-m2
SIGNING_KEY := .signing/debug.keystore
INPUTS := gradle gradlew build.gradle.kts settings.gradle.kts gradle.properties build-support app
ifeq ($(filter 1 true yes,$(UNSIGNED)),)
VOLUMES := -v $(SDK_VOLUME):/opt/android-sdk -v $(GRADLE_VOLUME):/root/.gradle -v $(SIGNING_VOLUME):/root/.android
GRADLE_FLAGS :=
else
VOLUMES := -v $(SDK_VOLUME):/opt/android-sdk -v $(GRADLE_VOLUME):/root/.gradle
GRADLE_FLAGS := -Punsigned=true
endif

.PHONY: help image build build-business build-all debug debug-business test

help: ## Show supported make targets and configurable variables
	@printf 'Usage: make [target] [VAR=value ...]\n\nTargets:\n'
	@printf '  %-16s %s\n' \
		'build'          '(default) Build WhatsApp release APK (app/build/outputs/apk/whatsapp/release/)' \
		'build-business' 'Build Business release APK (app/build/outputs/apk/business/release/)' \
		'build-all'      'Build both WhatsApp and Business release APKs' \
		'debug'          'Build WhatsApp debug APK (app/build/outputs/apk/whatsapp/debug/)' \
		'debug-business' 'Build Business debug APK (app/build/outputs/apk/business/debug/)' \
		'test'           'Run unit tests in Docker (mounts $(M2_VOLUME))' \
		'image'          'Build or refresh the lean $(IMAGE) Docker image' \
		'help'           'Show this help message'
	@printf '\nVariables (current defaults):\n'
	@printf '  WORKERS=%s  UNSIGNED=%s  IMAGE=%s\n' '$(WORKERS)' '$(UNSIGNED)' '$(IMAGE)'
	@printf '  SDK_VOLUME=%s  GRADLE_VOLUME=%s  SIGNING_VOLUME=%s  M2_VOLUME=%s\n' \
		'$(SDK_VOLUME)' '$(GRADLE_VOLUME)' '$(SIGNING_VOLUME)' '$(M2_VOLUME)'
	@printf '\nTip: pass UNSIGNED=1 to build truly unsigned release APKs (skips $(SIGNING_VOLUME)).\n'

image:
	@set -o pipefail; docker build --platform linux/amd64 -t "$(IMAGE)" - < build-support/Dockerfile 2>&1 | cat

build:          TASKS := :app:assembleWhatsappRelease
build:          OUT_DIRS := app/build/outputs/apk/whatsapp/release
build-business: TASKS := :app:assembleBusinessRelease
build-business: OUT_DIRS := app/build/outputs/apk/business/release
build-all:      TASKS := :app:assembleWhatsappRelease :app:assembleBusinessRelease
build-all:      OUT_DIRS := app/build/outputs/apk/whatsapp/release app/build/outputs/apk/business/release
debug:          TASKS := :app:assembleWhatsappDebug
debug:          OUT_DIRS := app/build/outputs/apk/whatsapp/debug
debug-business: TASKS := :app:assembleBusinessDebug
debug-business: OUT_DIRS := app/build/outputs/apk/business/debug
test:           TASKS := :app:test
test:           OUT_DIRS :=
test:           VOLUMES += -v $(M2_VOLUME):/root/.m2

build build-business build-all debug debug-business test:
	@docker image inspect "$(IMAGE)" </dev/null >/dev/null 2>&1 || $(MAKE) image
	@set -euo pipefail; \
	unsigned_mode=0; \
	case "$(UNSIGNED)" in 1|true|yes) unsigned_mode=1 ;; esac; \
	if [[ "$$unsigned_mode" == 0 ]]; then \
		docker volume inspect "$(SIGNING_VOLUME)" </dev/null >/dev/null 2>&1 || \
			docker volume create --label keep=true "$(SIGNING_VOLUME)" </dev/null >/dev/null; \
	fi; \
	git_sha=$$(git rev-parse HEAD 2>/dev/null || echo 00000000); \
	sub_shas=$$(git ls-tree HEAD app/src/main/cpp/libopusenc app/src/main/cpp/ogg app/src/main/cpp/opus 2>/dev/null | awk '{print $$4 "=" $$3}' | paste -sd, - || true); \
	id=$$(docker run -d --platform linux/amd64 $(VOLUMES) \
		-e WORKERS="$(WORKERS)" \
		-e CMAKE_BUILD_PARALLEL_LEVEL="$(WORKERS)" \
		-e GIT_SHA="$$git_sha" \
		-e SUBMODULE_SHAS="$$sub_shas" \
		"$(IMAGE)" sleep infinity </dev/null | tr -d '\r'); \
	trap 'docker rm -f "$$id" </dev/null >/dev/null 2>&1 || true' EXIT; \
	if [[ "$$unsigned_mode" == 0 && -f "$(SIGNING_KEY)" ]] && ! docker exec "$$id" test -f /root/.android/debug.keystore </dev/null >/dev/null 2>&1; then \
		tar -C "$(dir $(SIGNING_KEY))" -cf - "$(notdir $(SIGNING_KEY))" | docker cp - "$$id:/root/.android"; \
	fi; \
	tar --exclude=.git --exclude=.gradle --exclude=.cxx --anchored --exclude='app/build' -cf - $(INPUTS) | docker cp - "$$id:/workspace"; \
	docker exec "$$id" bash build-support/build.sh $(TASKS) $(GRADLE_FLAGS) </dev/null 2>&1 | cat; \
	for out in $(OUT_DIRS); do \
		mkdir -p "$$out"; \
		rm -f "$$out"/*.apk; \
		docker cp "$$id:/workspace/$$out/." - </dev/null | tar -xf - -C "$$out"; \
		find "$$out" -maxdepth 1 -name '*.apk' -print; \
	done
