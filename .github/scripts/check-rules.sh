#!/usr/bin/env bash
# Rule tests (spec 006 R14): renders the shophub chart's PrometheusRules as deployed and runs the
# promtool tests in .github/tests/rules/ on them. Requires helm, yq v4 and docker.
# The Prometheus version is the one kube-state's monitoring release runs.
set -euo pipefail
IMAGE="${PROMETHEUS_IMAGE:-quay.io/prometheus/prometheus:v3.16.0}"
CHART="${1:-charts/shophub}"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
chmod 755 "$out"
helm template shophub "$CHART" -n shophub --api-versions monitoring.coreos.com/v1 \
  | yq eval-all 'select(.kind == "PrometheusRule") | .spec' - > "$out/rules.yaml"
[[ -s "$out/rules.yaml" ]] || { echo "ERROR: the chart renders no PrometheusRule" >&2; exit 1; }
# The dashboard tests must test what the dashboards ask.
while IFS= read -r expr; do
  jq -e --arg e "$expr" -s 'any(.[].panels[].targets[]; .expr == $e)' \
    "$CHART"/charts/monitoring/dashboards/*.json charts/shop-operator/files/shop-dashboard.json >/dev/null \
    || { echo "ERROR: no dashboard has the tested query: $expr" >&2; exit 1; }
done < <(yq -N '.tests[].promql_expr_test[].expr' .github/tests/rules/dashboards_test.yaml)
cp .github/tests/rules/*_test.yaml "$out/"
chmod 644 "$out"/*
docker run --rm -v "$out:/rules:ro" --entrypoint promtool "$IMAGE" check rules /rules/rules.yaml
for t in "$out"/*_test.yaml; do
  docker run --rm -v "$out:/rules:ro" -w /rules --entrypoint promtool "$IMAGE" test rules "/rules/$(basename "$t")"
done
