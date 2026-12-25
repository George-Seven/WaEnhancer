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
