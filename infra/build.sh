#!/bin/bash
# Builds the Lambda package into infra/.build/fn (arm64, Python 3.12). Needs docker and curl.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; B="$HERE/.build/fn"
rm -rf "$B"; mkdir -p "$B"
cp "$HERE"/../receiver/{common,intake,worker,inapp,report}.py "$HERE"/../receiver/schema.sql "$B/"
docker run --rm -v "$B":/out python:3.12-slim pip install -q --no-cache-dir --target /out pg8000==1.31.2 scramp==1.4.5
curl -fsS https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem -o "$B/global-bundle.pem"
echo "built $B"
