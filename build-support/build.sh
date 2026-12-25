#!/usr/bin/env bash
set -euo pipefail

ensure_git_sha_shim() {
    if [[ ! -d /workspace/.git ]]; then
        local sha="${GIT_SHA:-}"
        if [[ ${#sha} -lt 8 ]]; then
            sha="00000000"
        fi
        mkdir -p /tmp/bin
        cat > /tmp/bin/git <<EOF
#!/usr/bin/env bash
if [[ "\$*" == "rev-parse HEAD" ]]; then
    printf '%s\n' '${sha}'
    exit 0
fi
exec /usr/bin/git "\$@"
EOF
        chmod +x /tmp/bin/git
        export PATH="/tmp/bin:${PATH}"
    fi
}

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

ensure_native_submodules() {
    local -A urls=(
        [app/src/main/cpp/libopusenc]="https://github.com/xiph/libopusenc"
        [app/src/main/cpp/ogg]="https://github.com/xiph/ogg"
        [app/src/main/cpp/opus]="https://github.com/xiph/opus"
    )
    local -A shas=(
        [app/src/main/cpp/libopusenc]="3c65f440baff6220872ec11b0cbde37ef7a48f78"
        [app/src/main/cpp/ogg]="06a5e0262cdc28aa4ae6797627a783b5010440f0"
        [app/src/main/cpp/opus]="22244de5a79bd1d6d623c32e72bf1954b56235be"
    )
    local -A checks=(
        [app/src/main/cpp/libopusenc]="src/opusenc.c"
        [app/src/main/cpp/ogg]="CMakeLists.txt"
        [app/src/main/cpp/opus]="CMakeLists.txt"
    )
    if [[ -n "${SUBMODULE_SHAS:-}" ]]; then
        IFS=',' read -ra pairs <<< "$SUBMODULE_SHAS"
        for pair in "${pairs[@]}"; do
            local p="${pair%%=*}"
            local s="${pair#*=}"
            if [[ -n "$p" && -n "$s" ]]; then
                shas["$p"]="$s"
            fi
        done
    fi
    for path in app/src/main/cpp/libopusenc app/src/main/cpp/ogg app/src/main/cpp/opus; do
        if [[ ! -f "/workspace/${path}/${checks[$path]}" ]]; then
            local sha="${shas[$path]}"
            local url="${urls[$path]}/archive/${sha}.tar.gz"
            local tgz="/tmp/$(basename "$path")-${sha}.tar.gz"
            echo "Fetching missing native submodule ${path} (${sha:0:8})..."
            curl -C - --retry 10 --retry-delay 3 --retry-all-errors -fsSL "$url" -o "$tgz"
            mkdir -p "/workspace/${path}"
            tar -xzf "$tgz" -C "/workspace/${path}" --strip-components=1
            rm -f "$tgz"
        fi
    done
}

ensure_git_sha_shim
ensure_native_submodules
ensure_sdk \
    'platforms;android-37.0' \
    'build-tools;37.0.0' \
    'ndk;28.2.13676358' \
    'cmake;3.22.1' \
    'platform-tools'

gradle_bin="$(ensure_gradle_from_wrapper gradle/wrapper/gradle-wrapper.properties)"

exec "$gradle_bin" --no-daemon --max-workers="${WORKERS:-2}" "$@"
