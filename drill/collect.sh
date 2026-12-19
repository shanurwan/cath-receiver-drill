#!/bin/bash
# Copies the small result files (counts only, no publication content) from results-raw/ into results/.
set -euo pipefail
cd "$(dirname "$0")/.."
for d in results-raw/*/*/; do
  dest="results/${d#results-raw/}"; mkdir -p "$dest"
  for f in result.json result-restored.json result-reconciled.json result-replayed.json audit.json reconcile.json replay.json fault-start fault-end; do
    [ -f "$d$f" ] && cp "$d$f" "$dest"
  done
  [ -f "$d/sender" ] && python3 drill/sender_stats.py "$d/sender" > "$dest/sender-stats.json"
done
echo "collected into results/"
