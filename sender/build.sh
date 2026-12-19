#!/bin/bash
# Builds HMCTS's pip-publication-services at a pinned commit and compiles the harness against it.
# Usage: sender/build.sh   (needs docker; leaves everything under sender/.work)
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
PIN="${PIP_PUBLICATION_SERVICES_COMMIT:-d00b3d0}"
W="$HERE/.work"; mkdir -p "$W/gradle-home" "$W/out"
if [ ! -d "$W/pip-publication-services" ]; then
  git clone -q https://github.com/hmcts/pip-publication-services "$W/pip-publication-services"
fi
git -C "$W/pip-publication-services" checkout -q "$PIN"
docker run --rm -e HOME=/gh -e GRADLE_USER_HOME=/gh -e CP_OUT=/out/cp.txt \
  -v "$W/gradle-home":/gh -v "$W/pip-publication-services":/src -v "$HERE":/h -v "$W/out":/out -w /src \
  eclipse-temurin:21-jdk bash -c '
    ./gradlew -q --no-daemon -I /h/init.gradle harnessClasspath &&
    javac -cp "$(cat /out/cp.txt)" -d /out/classes /h/harness/Harness.java'
echo "built: $W/out/classes (sender commit $(git -C "$W/pip-publication-services" rev-parse --short HEAD))"
