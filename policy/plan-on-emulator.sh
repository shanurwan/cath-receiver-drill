#!/bin/bash
# Plans infra/ against an AWS emulator (Moto) in London and runs the policies on the plan JSON.
# No AWS account needed. Used by CI. Leaves no state behind.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
W=$(mktemp -d); trap 'docker rm -f cath-plan-moto >/dev/null 2>&1 || true; rm -rf "$W"' EXIT
docker run -d --rm --name cath-plan-moto -p 127.0.0.1:55100:5000 motoserver/moto:5.2.5 >/dev/null
cp -r "$ROOT/infra/." "$W/"; rm -rf "$W/.terraform" "$W"/terraform.tfstate*
[ -d "$W/.build/fn" ] || bash "$ROOT/infra/build.sh" && cp -r "$ROOT/infra/.build" "$W/"
export AWS_ENDPOINT_URL=http://127.0.0.1:55100 AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test
sleep 2
terraform -chdir="$W" init -input=false >/dev/null
terraform -chdir="$W" plan -input=false -out=plan.bin -var region="${REGION:-eu-west-2}" >/dev/null
terraform -chdir="$W" show -json plan.bin > "$W/plan.json"
echo "planned $(python3 -c "import json;print(len(json.load(open('$W/plan.json'))['resource_changes']))" ) resources in ${REGION:-eu-west-2}"
docker run --rm -v "$ROOT/policy":/policy:ro -v "$W":/w:ro openpolicyagent/conftest:v0.62.0 test --policy /policy /w/plan.json
