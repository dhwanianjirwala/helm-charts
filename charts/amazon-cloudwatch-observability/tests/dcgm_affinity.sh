#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
#
# Pins which nodes the DCGM exporter is scheduled on, and how its pipeline is wired.
#
#   1. dcgmExporter.affinity is empty by default. The default comes from the
#      dcgm-exporter.affinity helper, chosen by k8sMode:
#        GKE         nodes with cloud.google.com/gke-accelerator, any GPU model, and nothing else
#        otherwise   an NVIDIA GPU instance type, and not Fargate
#   2. A dcgmExporter.affinity the customer sets is used as it is, on every platform. It is not
#      merged with a default, and a platform never swaps it for another field.
#   3. The DCGM pipeline has one receiver on every platform. GKE adds a second receiver, for GKE's managed
#      exporter, in a pipeline of its own; every DCGM receiver the config defines is used by some DCGM
#      pipeline. EKS has no such receiver.
#
# Assertions run on the parsed resources (PyYAML), not on rendered text.
# This is a template-level test -- it renders locally and never touches a cluster.
#
# Run from anywhere:
#     bash charts/amazon-cloudwatch-observability/tests/dcgm_affinity.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
HELM="${HELM:-helm}"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

render() {
    local out="$1"; shift
    "$HELM" template "$CHART_DIR" \
        --set region=us-west-2 \
        --set clusterName=test-cluster \
        --set otelContainerInsights.enabled=true \
        --set roleArn=arn:aws:iam::123456789012:role/test \
        "$@" > "$out"
}

cat > "${TMP_DIR}/custom.yaml" <<'EOF'
dcgmExporter:
  affinity:
    nodeAffinity:
      requiredDuringSchedulingIgnoredDuringExecution:
        nodeSelectorTerms:
          - matchExpressions:
              - key: example.com/gpu-pool
                operator: In
                values: ["a100"]
EOF

render "${TMP_DIR}/eks.yaml"
render "${TMP_DIR}/gke.yaml" --set k8sMode=GKE
render "${TMP_DIR}/eks-custom.yaml" -f "${TMP_DIR}/custom.yaml"
render "${TMP_DIR}/gke-custom.yaml" --set k8sMode=GKE -f "${TMP_DIR}/custom.yaml"

python3 - "${TMP_DIR}" <<'PY'
import os
import sys

import yaml

GREEN, RED, YELLOW, RESET = "\033[0;32m", "\033[0;31m", "\033[1;33m", "\033[0m"
passed = failed = 0

NODE_AGENT = "cloudwatch-agent"
PIPELINE = "metrics/cw_k8s_ci_v0_dcgm"
REQUIRED = "requiredDuringSchedulingIgnoredDuringExecution"


def check(desc, ok):
    global passed, failed
    if ok:
        print(f"  {GREEN}PASS{RESET}: {desc}")
        passed += 1
    else:
        print(f"  {RED}FAIL{RESET}: {desc}")
        failed += 1
    return ok


def load(name):
    with open(os.path.join(sys.argv[1], name)) as f:
        return [d for d in yaml.safe_load_all(f) if d]


def exporter(name):
    found = [d for d in load(name) if d.get("kind") == "DcgmExporter"]
    check(f"{name}: exactly one DcgmExporter is rendered", len(found) == 1)
    return found[0]


def terms(name):
    return exporter(name)["spec"]["affinity"]["nodeAffinity"][REQUIRED]["nodeSelectorTerms"]


def node_agent_config(name):
    for d in load(name):
        if d.get("kind") == "AmazonCloudWatchAgent" and d["metadata"]["name"] == NODE_AGENT:
            return yaml.safe_load(d["spec"]["otelConfig"])
    return {}


def pipeline(name):
    return node_agent_config(name).get("service", {}).get("pipelines", {}).get(PIPELINE, {})


def unused_dcgm_receivers(name):
    """DCGM receivers the config defines but the DCGM pipeline does not use. The chart renders its
    config through a YAML round trip, so a key written twice in the template shows up here as a
    receiver that is defined and then left out, not as a duplicate."""
    cfg = node_agent_config(name)
    defined = {r for r in cfg.get("receivers", {}) if r.startswith("prometheus/cw_k8s_ci_v0_dcgm")}
    used = {r for pn, pl in cfg.get("service", {}).get("pipelines", {}).items()
            if pn.startswith("metrics/cw_k8s_ci_v0_dcgm") for r in pl.get("receivers", [])}
    return sorted(defined - used)


print(f"\n{YELLOW}[GKE default]{RESET}")
t = terms("gke.yaml")
check("one node selector term", len(t) == 1)
exprs = t[0]["matchExpressions"]
check("it matches cloud.google.com/gke-accelerator with Exists, and nothing else",
      exprs == [{"key": "cloud.google.com/gke-accelerator", "operator": "Exists"}])
check("the EC2 instance-type list is not rendered",
      "node.kubernetes.io/instance-type" not in yaml.safe_dump(exporter("gke.yaml")["spec"]["affinity"]))
check("GKE's own exporter is not excluded (no gke-gpu-driver-version expression)",
      "gke-gpu-driver-version" not in yaml.safe_dump(exporter("gke.yaml")["spec"]["affinity"]))

print(f"\n{YELLOW}[EKS default]{RESET}")
t = terms("eks.yaml")
check("one node selector term", len(t) == 1)
by_key = {e["key"]: e for e in t[0]["matchExpressions"]}
inst = by_key.get("node.kubernetes.io/instance-type", {})
check("it matches node.kubernetes.io/instance-type In a list of GPU instance types",
      inst.get("operator") == "In" and {"g4dn.xlarge", "p4d.24xlarge"} <= set(inst.get("values", [])))
check("it excludes Fargate",
      by_key.get("eks.amazonaws.com/compute-type") == {
          "key": "eks.amazonaws.com/compute-type", "operator": "NotIn", "values": ["fargate"]})
check("it has no GKE expression", "gke" not in yaml.safe_dump(exporter("eks.yaml")["spec"]["affinity"]))

print(f"\n{YELLOW}[customer-set affinity]{RESET}")
want = [{"matchExpressions": [{"key": "example.com/gpu-pool", "operator": "In", "values": ["a100"]}]}]
check("on EKS it is used as it is", terms("eks-custom.yaml") == want)
check("on GKE it is used as it is", terms("gke-custom.yaml") == want)

print(f"\n{YELLOW}[DCGM pipeline]{RESET}")
eks, gke = pipeline("eks.yaml"), pipeline("gke.yaml")
check("the pipeline exists on EKS and GKE", bool(eks) and bool(gke))
check("the pipeline has the one receiver, on EKS", eks.get("receivers") == ["prometheus/cw_k8s_ci_v0_dcgm"])
check("the pipeline has the one receiver, on GKE", gke.get("receivers") == ["prometheus/cw_k8s_ci_v0_dcgm"])
check("the pipeline's processors are the same on EKS and GKE", eks.get("processors") == gke.get("processors"))
check("every DCGM receiver that is defined is used by a DCGM pipeline, on EKS", unused_dcgm_receivers("eks.yaml") == [])
check("every DCGM receiver that is defined is used by a DCGM pipeline, on GKE", unused_dcgm_receivers("gke.yaml") == [])
check("GKE's managed exporter receiver is not rendered on EKS",
      "gke_managed" not in open(os.path.join(sys.argv[1], "eks.yaml")).read())

total = passed + failed
print("\n=== Summary ===")
if failed:
    print(f"{RED}{failed} of {total} checks failed.{RESET}")
    sys.exit(1)
print(f"{GREEN}All {total} checks passed.{RESET}")
PY
