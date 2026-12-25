# Reusable Make + Docker Build & Volume Deduplication Template

This document defines a standalone **Make + Docker** build architecture so projects can reuse the exact same shared volumes, caching rules, and WSL/Docker VMM streaming mechanics without cross-project dependencies or host toolchains.

---

## 1. Design Principles

1. **Zero WSL host bind mounts**: Docker VMM on Windows/WSL does not reliably support host bind mounts. All inputs are streamed into containers with `tar -cf - ... | docker cp - "$id:/workspace"`, and all build outputs are streamed back out with `docker cp "$id:/workspace/..." - | tar -xf - -C ...`.
2. **Zero host build dependencies**: The host only needs `bash`, GNU `tar`, `make`, and `docker`. No local JDK, Android SDK, NDK, Gradle, Node.js, or Python toolchains are required.
3. **Ephemeral containers (zero leftover containers)**: Every `make` target runs a temporary container (`docker run -d ... sleep infinity`) with `trap 'docker rm -f "$$id" ...' EXIT` so `docker ps -a` remains empty after builds finish.
4. **Independent, lean per-project images**: Each project builds its own small `ubuntu:24.04` image containing **only** the OS tools it needs (e.g. headless JDK, CMake, or Node.js) plus the Android `cmdline-tools` bootstrap. **Never bake SDK platforms, NDKs, or Gradle caches into Docker images.**
5. **Deduplicated, on-demand Docker volumes**: Shared volumes deduplicate large caches across all projects while each project installs **only** its own required versions on demand—building Project A never downloads Project B's tools or SDK levels.
6. **Self-documenting `make help` target (required)**: Every `Makefile` using this template **must** provide a `help` target that lists every supported target with a short description of what it does, plus configurable variables and their defaults.
7. **Windows `docker.exe` WSL PTY safety**: When calling Windows `docker.exe` from WSL, unpiped commands attached directly to a Linux PTY can hang, and output lines may contain `\r`. Always:
   - Redirect stdin from `/dev/null` (`</dev/null`) on non-tar `docker` commands.
   - Pipe output (`2>&1 | cat`) with `set -o pipefail` on interactive/long-running commands (`docker build`, `docker exec`).
   - Strip `\r` when capturing container IDs (`tr -d '\r'`).

---

## 2. Shared & Per-Project Volume Registry

Use these exact volume names in every project so Docker automatically deduplicates caches across repositories:

| Volume Name | Container Mount | Scope | Purpose & On-Demand Behavior |
|---|---|---|---|
| `android-sdk-cache` | `/opt/android-sdk` | **Shared** (all Android projects) | Shared `cmdline-tools/latest`, `licenses/`, `platform-tools/`, and versioned `platforms/`, `build-tools/`, `ndk/`, `cmake/`. Each project's `build.sh` checks `package.xml` and installs **only** its own missing components. |
| `gradle-cache` | `/root/.gradle` | **Shared** (all Gradle projects) | Shared Gradle distributions (`/root/.gradle/dists/<version-or-sha>`), Maven dependency cache (`caches/modules-2`), and Gradle build cache (`caches/build-cache-1`). Naturally deduplicated by version/hash. |
| `android-signing` | `/root/.android` | **Shared** (all Android projects) | Shared machine-local private `debug.keystore` (mirrors `~/.android/debug.keystore`). Created with `--label keep=true` so safe cache prunes preserve it. Optional local `.signing/debug.keystore` seeds it if empty. |
| `msvc-xwin-cache` | `/opt/msvc-xwin` | **Shared** (all Windows/MSVC C++ projects) | Shared Microsoft CRT/STL and Windows SDK headers & libs provisioned on demand via `xwin`. Never baked into Docker images. |
| `ccache-cache` | `/root/.cache/ccache` | **Shared** (all C/C++ projects) | Shared content-hashed compiler cache (`ccache`) across ephemeral containers. |
| `<project>-m2` | `/root/.m2` | **Per-project / per-target** | E.g. `my-app-m2`, mounted **only** during `make test` (Robolectric test JARs). Never mounted during `make build` or by unrelated projects. |
| `<project>-npm` | `/opt/<project>-npm` | **Per-project** | E.g. `my-app-npm`, stores `npm-cache/`, `node_modules/`, and `lock.sha256` stamp. Mounted **only** by projects that use Node/npm. |

### Why share `android-signing` instead of using the public AOSP `testkey`?

- AOSP's `testkey` private key is public: any third-party APK signed with it could install as an "upgrade" over your app and take over its private data directory, and Play Protect / OEM scanners flag it more readily.
- Sharing a machine-local `android-signing` volume gives every project on your machine a consistent, private signing key automatically (just like Android Studio's `~/.android/debug.keystore`).
- If `android-signing` is empty on a fresh machine, Gradle auto-generates `/root/.android/debug.keystore` on the first build and persists it in the volume. If a repo has a local `.signing/debug.keystore` backup, the `Makefile` seeds `android-signing` from it automatically.

---

## 3. Lean Builder Image Pattern (`build-support/Dockerfile`)

Keep the image minimal so it builds quickly and never duplicates SDKs across images.

### Variant A: Android + Native (JDK 21 + CMake/Ninja)

```dockerfile
FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive \
    JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64 \
    ANDROID_HOME=/opt/android-sdk \
    ANDROID_SDK_ROOT=/opt/android-sdk \
    PATH=/usr/lib/jvm/java-21-openjdk-amd64/bin:/opt/android-sdk/cmdline-tools/latest/bin:/opt/android-sdk/platform-tools:${PATH}
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates curl git unzip zip openjdk-21-jdk-headless \
    cmake ninja-build python3 pkg-config patch file \
    && rm -rf /var/lib/apt/lists/*
RUN mkdir -p /opt/android-sdk-bootstrap/cmdline-tools \
    && CLT_ZIP="$(curl -fsSL https://developer.android.com/studio | grep -oE 'commandlinetools-linux-[0-9]+_latest\.zip' | head -n 1 || true)" \
    && CLT_ZIP="${CLT_ZIP:-commandlinetools-linux-11076708_latest.zip}" \
    && curl -C - --retry 10 --retry-delay 3 --retry-all-errors -fsSL "https://dl.google.com/android/repository/${CLT_ZIP}" -o /tmp/cmdline-tools.zip \
    && unzip -q /tmp/cmdline-tools.zip -d /opt/android-sdk-bootstrap/cmdline-tools \
    && mv /opt/android-sdk-bootstrap/cmdline-tools/cmdline-tools /opt/android-sdk-bootstrap/cmdline-tools/latest \
    && rm -f /tmp/cmdline-tools.zip
WORKDIR /workspace
```

### Variant B: Node + Android Gradle (Node 22 + JDK 17)

```dockerfile
FROM ubuntu:24.04
ARG NODE_VERSION=22.22.1
ENV DEBIAN_FRONTEND=noninteractive \
    JAVA_HOME=/usr/lib/jvm/java-17-openjdk-amd64 \
    ANDROID_HOME=/opt/android-sdk \
    ANDROID_SDK_ROOT=/opt/android-sdk \
    PATH=/usr/local/node/bin:/usr/lib/jvm/java-17-openjdk-amd64/bin:/opt/android-sdk/cmdline-tools/latest/bin:/opt/android-sdk/platform-tools:${PATH}
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates curl git unzip zip xz-utils openjdk-17-jdk-headless \
    && rm -rf /var/lib/apt/lists/*
RUN curl -C - --retry 10 --retry-delay 3 --retry-all-errors -fsSL "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-x64.tar.xz" -o /tmp/node.tar.xz \
    && mkdir -p /usr/local/node \
    && tar -xJf /tmp/node.tar.xz -C /usr/local/node --strip-components=1 \
    && rm -f /tmp/node.tar.xz
RUN mkdir -p /opt/android-sdk-bootstrap/cmdline-tools \
    && CLT_ZIP="$(curl -fsSL https://developer.android.com/studio | grep -oE 'commandlinetools-linux-[0-9]+_latest\.zip' | head -n 1 || true)" \
    && CLT_ZIP="${CLT_ZIP:-commandlinetools-linux-11076708_latest.zip}" \
    && curl -C - --retry 10 --retry-delay 3 --retry-all-errors -fsSL "https://dl.google.com/android/repository/${CLT_ZIP}" -o /tmp/cmdline-tools.zip \
    && unzip -q /tmp/cmdline-tools.zip -d /opt/android-sdk-bootstrap/cmdline-tools \
    && mv /opt/android-sdk-bootstrap/cmdline-tools/cmdline-tools /opt/android-sdk-bootstrap/cmdline-tools/latest \
    && rm -f /tmp/cmdline-tools.zip
WORKDIR /workspace
```

> **Note**: Always use `openjdk-*-jdk-headless` to avoid pulling ~200 MB of X11/GTK/Mesa packages, and always pass `curl -C - --retry 10 --retry-delay 3 --retry-all-errors` so large downloads resume cleanly across transient drops.

---

## 4. On-Demand Provisioning Pattern (`build-support/build.sh`)

### A. On-demand Android SDK provisioning (into shared `android-sdk-cache`)

```bash
ensure_sdk() {
    if [[ ! -x "$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager" ]]; then
        mkdir -p "$ANDROID_HOME"
        cp -r /opt/android-sdk-bootstrap/cmdline-tools "$ANDROID_HOME/"
    fi
    if [[ ! -f "$ANDROID_HOME/licenses/android-sdk-license" ]]; then
        { yes || true; } | sdkmanager --licenses >/dev/null
    fi
    for component in "$@"; do
        if [[ ! -f "$ANDROID_HOME/${component/;/\/}/package.xml" ]]; then
            local ok=0
            for _ in 1 2 3 4; do
                if sdkmanager "$component"; then ok=1; break; fi
                rm -rf "$ANDROID_HOME/.temp"
                sleep 3
            done
            test "$ok" = 1
        fi
    done
}
```

Example call:
```bash
ensure_sdk 'platforms;android-37.0' 'build-tools;37.0.0' 'ndk;29.0.14206865' 'cmake;3.31.6' 'platform-tools'
```

### B. On-demand Gradle distribution cache (into shared `gradle-cache`)

Using resumable `curl -C -` + SHA-256 verification into `/root/.gradle/dists/` avoids Gradle wrapper's short Java socket timeout on slow networks and shares the unpacked Gradle distribution across all projects that use the same version:

```bash
ensure_gradle_from_wrapper() {
    local props="${1:-gradle/wrapper/gradle-wrapper.properties}"
    local dist_url dist_sha gradle_home zip_path stage
    dist_url="$(grep '^distributionUrl=' "$props" | cut -d= -f2- | sed 's/\\:/:/g' | tr -d '\r')"
    dist_sha="$(grep '^distributionSha256Sum=' "$props" | cut -d= -f2- | tr -d '\r' || true)"
    local key="${dist_sha:-$(basename "$dist_url" .zip)}"
    gradle_home="/root/.gradle/dists/${key}"
    if [[ ! -x "${gradle_home}/bin/gradle" ]]; then
        mkdir -p /root/.gradle/dists
        zip_path="/tmp/gradle-${key}.zip"
        curl -C - --retry 10 --retry-delay 3 --retry-all-errors -fsSL "$dist_url" -o "$zip_path"
        if [[ -n "$dist_sha" ]]; then
            echo "${dist_sha}  ${zip_path}" | sha256sum -c -
        fi
        stage="/root/.gradle/dists/.stage-${key}"
        rm -rf "$stage" "$gradle_home"
        mkdir -p "$stage"
        unzip -q "$zip_path" -d "$stage"
        mv "$stage"/gradle-* "$gradle_home"
        rm -rf "$stage" "$zip_path"
    fi
    printf '%s\n' "${gradle_home}/bin/gradle"
}
```

### C. On-demand npm cache (into project-specific `<project>-npm`)

Run `npm ci` directly inside the npm volume (not through a symlink, since `npm ci` deletes and recreates `./node_modules`), gate it on the SHA-256 of `package-lock.json`, and then symlink `/workspace/node_modules`:

```bash
export NODE_OPTIONS="${NODE_OPTIONS:+${NODE_OPTIONS} }--dns-result-order=ipv4first"
export npm_config_cache="/opt/<project>-npm/npm-cache"

ensure_deps() {
    local cache_dir="/opt/<project>-npm"
    local stamp="${cache_dir}/lock.sha256"
    local current
    current="$(sha256sum /workspace/package-lock.json | awk '{print $1}')"
    mkdir -p "$cache_dir"
    if [[ ! -d "${cache_dir}/node_modules/.bin" || ! -f "$stamp" || "$(cat "$stamp")" != "$current" ]]; then
        cp /workspace/package.json /workspace/package-lock.json "$cache_dir/"
        (cd "$cache_dir" && npm ci --no-audit --no-fund)
        printf '%s\n' "$current" > "$stamp"
    fi
    ln -sfn "${cache_dir}/node_modules" /workspace/node_modules
}
```

> **Tip for GitHub release binary downloads** (e.g. native prebuilds): If a CDN IP intermittently blackholes TLS inside Docker Desktop, iterate `getent ahostsv4 release-assets.githubusercontent.com` with `curl --resolve "release-assets.githubusercontent.com:443:${ip}"` as a fallback.

### D. On-demand Git submodule fallback (no host network required)

When a project relies on Git submodules (e.g. native C/C++ libraries) that may not be initialized on the host—or when WSL host networking is flaky—avoid running `git submodule update` on the host. Instead:

1. In `Makefile`, read the pinned submodule commit SHAs locally from the Git tree (offline) and pass them via `SUBMODULE_SHAS`:
   ```makefile
   sub_shas=$$(git ls-tree HEAD path/to/sub1 path/to/sub2 2>/dev/null | awk '{print $$4 "=" $$3}' | paste -sd, - || true); \
   docker run -d ... -e SUBMODULE_SHAS="$$sub_shas" ...
   ```
2. In `build-support/build.sh`, check whether each submodule's sentinel file is already present in `/workspace` (streamed from the host if already initialized). For any missing submodule, fetch its exact pinned GitHub archive tarball (`<repo_url>/archive/<sha>.tar.gz`) inside the container with resumable retries (`curl -C - --retry 10 --retry-delay 3 --retry-all-errors`) and extract it with `tar --strip-components=1`:
   ```bash
   ensure_native_submodules() {
       local -A urls=( [path/to/sub1]="https://github.com/org/sub1" )
       local -A shas=( [path/to/sub1]="<fallback-pinned-sha>" )
       local -A checks=( [path/to/sub1]="CMakeLists.txt" )
       if [[ -n "${SUBMODULE_SHAS:-}" ]]; then
           IFS=',' read -ra pairs <<< "$SUBMODULE_SHAS"
           for pair in "${pairs[@]}"; do
               local p="${pair%%=*}" s="${pair#*=}"
               [[ -n "$p" && -n "$s" ]] && shas["$p"]="$s"
           done
       fi
       for path in "${!urls[@]}"; do
           if [[ ! -f "/workspace/${path}/${checks[$path]}" ]]; then
               local sha="${shas[$path]}"
               local tgz="/tmp/$(basename "$path")-${sha}.tar.gz"
               curl -C - --retry 10 --retry-delay 3 --retry-all-errors -fsSL \
                   "${urls[$path]}/archive/${sha}.tar.gz" -o "$tgz"
               mkdir -p "/workspace/${path}"
               tar -xzf "$tgz" -C "/workspace/${path}" --strip-components=1
               rm -f "$tgz"
           fi
       done
   }
   ```

> **Tip for `git rev-parse HEAD` in build scripts**: Because `.git` is excluded from `tar`, projects whose `build.gradle.kts` invokes `git rev-parse HEAD` for version naming should pass `-e GIT_SHA="$$(git rev-parse HEAD 2>/dev/null || echo 00000000)"` from the `Makefile` and install a tiny `/tmp/bin/git` shim in `build.sh` that responds to `rev-parse HEAD` when `/workspace/.git` is absent.

---

## 5. Streaming `Makefile` Template

### Template for a Gradle / Android project

```makefile
.DEFAULT_GOAL := build
SHELL := /bin/bash
IMAGE ?= <project>-builder:local
WORKERS ?= 2
SDK_VOLUME ?= android-sdk-cache
GRADLE_VOLUME ?= gradle-cache
SIGNING_VOLUME ?= android-signing
M2_VOLUME ?= <project>-m2
SIGNING_KEY := .signing/debug.keystore
INPUTS := gradle gradlew *.gradle.kts gradle.properties build-support app
VOLUMES := -v $(SDK_VOLUME):/opt/android-sdk -v $(GRADLE_VOLUME):/root/.gradle -v $(SIGNING_VOLUME):/root/.android
.PHONY: help image build test

help: ## Show supported make targets and configurable variables
	@printf 'Usage: make [target] [VAR=value ...]\n\nTargets:\n'
	@printf '  %-10s %s\n' \
		'build' '(default) Build and verify app/build/outputs/apk/release/app-release.apk' \
		'test'  'Run unit tests in Docker (mounts $(M2_VOLUME))' \
		'image' 'Build or refresh the lean $(IMAGE) Docker image' \
		'help'  'Show this help message'
	@printf '\nVariables (current defaults):\n'
	@printf '  WORKERS=%s  IMAGE=%s\n' '$(WORKERS)' '$(IMAGE)'
	@printf '  SDK_VOLUME=%s  GRADLE_VOLUME=%s  SIGNING_VOLUME=%s  M2_VOLUME=%s\n' \
		'$(SDK_VOLUME)' '$(GRADLE_VOLUME)' '$(SIGNING_VOLUME)' '$(M2_VOLUME)'

image:
	@set -o pipefail; docker build --platform linux/amd64 -t "$(IMAGE)" - < build-support/Dockerfile 2>&1 | cat

build: TASKS := :app:assembleRelease
test: TASKS := :app:test
test: VOLUMES += -v $(M2_VOLUME):/root/.m2
build test:
	@docker image inspect "$(IMAGE)" </dev/null >/dev/null 2>&1 || $(MAKE) image
	@set -euo pipefail; \
	docker volume inspect "$(SIGNING_VOLUME)" </dev/null >/dev/null 2>&1 || \
		docker volume create --label keep=true "$(SIGNING_VOLUME)" </dev/null >/dev/null; \
	id=$$(docker run -d --platform linux/amd64 $(VOLUMES) \
		-e WORKERS="$(WORKERS)" -e CMAKE_BUILD_PARALLEL_LEVEL="$(WORKERS)" \
		"$(IMAGE)" sleep infinity </dev/null | tr -d '\r'); \
	trap 'docker rm -f "$$id" </dev/null >/dev/null 2>&1 || true' EXIT; \
	if [[ -f "$(SIGNING_KEY)" ]] && ! docker exec "$$id" test -f /root/.android/debug.keystore </dev/null >/dev/null 2>&1; then \
		tar -C "$(dir $(SIGNING_KEY))" -cf - "$(notdir $(SIGNING_KEY))" | docker cp - "$$id:/root/.android"; \
	fi; \
	tar --exclude=.git --exclude=.gradle --exclude=.cxx --anchored --exclude='app/build' -cf - $(INPUTS) | docker cp - "$$id:/workspace"; \
	docker exec "$$id" bash build-support/build.sh $(TASKS) </dev/null 2>&1 | cat; \
	if [[ "$@" == test ]]; then exit 0; fi; \
	out=app/build/outputs/apk/release; mkdir -p "$$out"; \
	docker cp "$$id:/workspace/$$out/app-release.apk" - </dev/null | tar -xf - -C "$$out"; \
	echo "$$out/app-release.apk"
```

### Target-scoped volume mounting (for multi-stage repos)

Only mount the volumes required by the invoked target so pure-JS targets (`make agent`, `make lint`) never touch Android SDK or signing volumes:

```makefile
agent: VOLUMES := -v $(NPM_VOLUME):/opt/<project>-npm
lint:  VOLUMES := -v $(NPM_VOLUME):/opt/<project>-npm
apk:   VOLUMES := -v $(SDK_VOLUME):/opt/android-sdk -v $(GRADLE_VOLUME):/root/.gradle -v $(SIGNING_VOLUME):/root/.android
build: VOLUMES := -v $(NPM_VOLUME):/opt/<project>-npm -v $(SDK_VOLUME):/opt/android-sdk -v $(GRADLE_VOLUME):/root/.gradle -v $(SIGNING_VOLUME):/root/.android
```

### Optional Unsigned APK Mode (`UNSIGNED=1`) & Ephemeral CI Runners

Locally, the persistent `android-signing` volume guarantees every build is signed with the same machine-local key. On ephemeral CI runners (such as GitHub Actions) without a configured keystore secret, however, an empty `android-signing` volume would cause Gradle to generate a brand-new random `debug.keystore` on every run—breaking in-place upgrades (`INSTALL_FAILED_UPDATE_INCOMPATIBLE`).

To preserve default local signing while supporting truly unsigned release APKs on demand (and automatically in keyless CI):

1. **Gradle (`app/build.gradle.kts`)**: Support `-Punsigned=true` on the `release` build type (and optionally append `-unsigned` to the APK filename):
   ```kotlin
   release {
       val isUnsigned = project.findProperty("unsigned")?.toString()?.toBoolean() == true
       signingConfig = when {
           isUnsigned -> null
           signingConfigs["config"].storeFile != null -> signingConfigs["config"]
           else -> signingConfigs["debug"]
       }
   }
   ```
2. **`Makefile`**: Add `UNSIGNED ?= 0` (defaulting to `0` so local builds still create/reuse `android-signing`). When `UNSIGNED=1`, skip creating/mounting `SIGNING_VOLUME` and pass `-Punsigned=true` to Gradle:
   ```makefile
   UNSIGNED ?= 0
   ifeq ($(filter 1 true yes,$(UNSIGNED)),)
   VOLUMES := -v $(SDK_VOLUME):/opt/android-sdk -v $(GRADLE_VOLUME):/root/.gradle -v $(SIGNING_VOLUME):/root/.android
   GRADLE_FLAGS :=
   else
   VOLUMES := -v $(SDK_VOLUME):/opt/android-sdk -v $(GRADLE_VOLUME):/root/.gradle
   GRADLE_FLAGS := -Punsigned=true
   endif
   ```
   Pass `$(GRADLE_FLAGS)` to `build-support/build.sh $(TASKS) $(GRADLE_FLAGS)` and gate `docker volume create "$(SIGNING_VOLUME)"` / `.signing/debug.keystore` seeding on `UNSIGNED` being falsy.
3. **GitHub Actions CI**: Decode an optional `DEBUG_KEYSTORE_BASE64` secret into `.signing/debug.keystore` when present (yielding consistent signatures across runs); if absent (or when an `unsigned` dispatch input is checked), pass `UNSIGNED=1` to `make`:
   ```yaml
   - name: Configure signing or unsigned mode
     id: signing
     env:
       DEBUG_KEYSTORE_BASE64: ${{ secrets.DEBUG_KEYSTORE_BASE64 }}
     run: |
       if [[ "${{ inputs.unsigned }}" == "true" || -z "$DEBUG_KEYSTORE_BASE64" ]]; then
         echo "unsigned=1" >> "$GITHUB_OUTPUT"
       else
         mkdir -p .signing
         printf '%s' "$DEBUG_KEYSTORE_BASE64" | base64 --decode > .signing/debug.keystore
         echo "unsigned=0" >> "$GITHUB_OUTPUT"
       fi
   ```

---

## 6. Adopting This Template in a New Project

1. Create `build-support/Dockerfile`, `build-support/build.sh`, and `Makefile` following Variant A (Android/native) or Variant B (Node + Android) above.
2. Set a unique `IMAGE ?= <project>-builder:local` and project-specific `INPUTS` / output paths.
3. Keep the shared volume names unchanged (`android-sdk-cache`, `gradle-cache`, `android-signing`) so caches and your machine signing key are automatically reused.
4. Set unique names for any project-only volumes (`<project>-npm`, `<project>-m2`).
5. Enable `org.gradle.caching=true` in `gradle.properties` so Gradle stores and reuses task outputs in the shared `gradle-cache` volume across ephemeral containers.
6. Add `.signing/` and `*.keystore` to `.gitignore`.
7. Implement `make help` listing every target with a clear description and configurable variables, and verify `make help` output before committing.

---

## 7. Cache Maintenance & Safe Pruning

### Prune build caches WITHOUT deleting your signing key

Because `android-signing` is labeled `keep=true`, you can safely reclaim disk space from all build caches while preserving your signing key:

```bash
docker volume prune -a --filter "label!=keep=true"
```

### Back up or restore `android-signing` (`debug.keystore`)

```bash
# Back up to a local gitignored folder:
mkdir -p .signing
id=$(docker create --platform linux/amd64 -v android-signing:/root/.android ubuntu:24.04 true | tr -d '\r')
docker cp "$id:/root/.android/debug.keystore" .signing/debug.keystore
docker rm -f "$id"

# Restore on another machine:
# Place the backed-up file at .signing/debug.keystore and run `make` once;
# the Makefile automatically seeds an empty `android-signing` volume from it.
```

### Check volume usage

```bash
docker system df -v
```

---

## 8. Windows / MSVC C++ Cross-Compile Variant (`clang-cl` + `xwin`) & Known Quirks

For native Windows C++ `.vcxproj` projects (MSVC v143, Win32/DirectX/DLLs) built from Linux Docker (`ubuntu:24.04`), use `clang-cl` + `lld-link` + `llvm-rc` + `ninja` + `ccache` + `xwin`, sharing `msvc-xwin-cache` (`/opt/msvc-xwin`) and `ccache-cache` (`/root/.cache/ccache`).

### Quirks & Workarounds

1. **Ubuntu 24.04 `clang-cl` symlink**: Installing `clang` provides `/usr/bin/clang`, `/usr/bin/lld-link`, and `/usr/bin/llvm-rc`, but no unversioned `clang-cl` binary. Create `ln -sf /usr/bin/clang /usr/local/bin/clang-cl` in the Dockerfile so `ccache clang-cl` recognizes MSVC-style `/Fo` flags.
2. **`xwin` cross-device link error (`os error 18`)**: Never set `xwin --cache-dir /tmp/...` when splatting into a mounted Docker volume (`/opt/msvc-xwin`) — `/tmp` is on container overlayfs and `rename(2)` fails with `EXDEV`. Put `--cache-dir "${XWIN_DIR}/.xwin-dl"` inside the same volume and `rm -rf` it after `splat`.
3. **`xwin 0.6.5` manifest mismatch on `Win11SDK_10.0.26100`**: Pin `--sdk-version 10.0.22621` on `xwin` (or upgrade `xwin` past 0.6.5) so header/lib resolution succeeds deterministically.
4. **Missing MFC `winres.h` in Windows SDK**: `.rc` files generated by Visual Studio `#include "winres.h"`. If `${XWIN_DIR}/sdk/include/um/winres.h` is absent after `xwin splat`, generate a 1-line shim containing `#pragma once` + `#include <winresrc.h>`.
5. **MSVC STL 14.44+ vs Ubuntu 24.04 Clang 18 (`STL1000`)**: Pass `/D_ALLOW_COMPILER_AND_STL_VERSION_MISMATCH` to `clang-cl` so MSVC STL headers accept Clang 18.
6. **MSVC-only C++ quirks without modifying original source**:
   - Pass `-Wno-invalid-constexpr` for non-constant `constexpr` helpers accepted by MSVC, and `/FORCE:MULTIPLE` to `lld-link` when MSVC's internal-linkage `static` redeclarations collide with header declarations.
   - Keep any source-level MSVC syntax fixes (e.g. `##` token pasting, `T::T(...)` constructor calls, `unsigned int(...)` casts) as unified diffs in `build-support/patches/*.patch` applied only inside the ephemeral container `/workspace` copy, leaving the host repo untouched.
7. **GitHub Releases TLS blackhole inside Docker Desktop**: When downloading prebuilt binaries (e.g. `xwin`) from GitHub Releases in a `Dockerfile`, iterate `getent ahostsv4 release-assets.githubusercontent.com` with `curl -4 --resolve "release-assets.githubusercontent.com:443:${ip}"`.
8. **WSL `docker.exe` `\r` in piped cleanup commands**: Always pipe through `tr -d '\r'` when passing `docker ps -aq` to `xargs` (e.g. `docker ps -aq </dev/null | tr -d '\r' | xargs -r docker rm -f`). Note that `SIGKILL` (`kill -9`) bypasses bash `EXIT` traps, whereas normal exits, build errors, and `Ctrl+C` (`SIGINT`/`SIGTERM`) auto-remove the ephemeral container.
