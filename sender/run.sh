#!/bin/bash
# Runs the harness. Env: DESTINATION_URL TOKEN_URL CLIENT_ID CLIENT_SECRET SCOPE SCHEDULE RESULTS [THREADS]
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; W="$HERE/.work"
S="$(realpath "$SCHEDULE")"; R="$(realpath -m "$RESULTS")"; mkdir -p "$(dirname "$R")"; : > "$R"
docker run --rm --network host -e HOME=/gh \
  -e DESTINATION_URL -e TOKEN_URL -e CLIENT_ID -e CLIENT_SECRET -e SCOPE -e THREADS \
  -e SCHEDULE=/in/schedule -e RESULTS=/res/results -e APPLICATION_YAML=/src/src/main/resources/application.yaml \
  -v "$W/gradle-home":/gh:ro -v "$W/pip-publication-services":/src:ro -v "$W/out":/out:ro \
  -v "$S":/in/schedule:ro -v "$R":/res/results \
  eclipse-temurin:21-jdk java -cp "/out/classes:$(cat "$W/out/cp.txt")" Harness
