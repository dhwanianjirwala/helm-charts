#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
#
# Pins how pod annotations reach the DCGM exporter.
#
#   1. With no annotations set, the DcgmExporter resource has no annotations block.
#   2. dcgmExporter.podAnnotations lands in the resource's metadata.annotations. The DcgmExporter
#      CRD has no pod-annotation field, and the operator copies the resource's own annotations
#      onto the exporter pods.
#   3. The root podAnnotations is the fallback when the component sets none, and the component's
#      value replaces it when set.
#
# Template-level test: renders locally and never touches a cluster.
#
# Run from anywhere:
#     bash charts/amazon-cloudwatch-observability/tests/dcgm_pod_annotations.sh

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
        --set roleArn=arn:aws:iam::123456789012:role/test \
        --set k8sMode=GKE \
        --set dcgmExporter.enabled=true \
        "$@" > "$out"
}

CDI='nvidia\.cdi\.k8s\.io/container\.dcgm-exporter=management.nvidia.com/gpu=all'
render "${TMP_DIR}/none.yaml"
render "${TMP_DIR}/component.yaml" --set-string "dcgmExporter.podAnnotations.${CDI}"
render "${TMP_DIR}/root.yaml" --set-string podAnnotations.team=obs
render "${TMP_DIR}/both.yaml" --set-string podAnnotations.team=obs --set-string "dcgmExporter.podAnnotations.${CDI}"

python3 - "${TMP_DIR}" <<'PY'
import os
import sys
import yaml

d = sys.argv[1]
fails = 0

def annotations(name):
    for doc in yaml.safe_load_all(open(os.path.join(d, name))):
        if doc and doc.get("kind") == "DcgmExporter":
            return doc["metadata"].get("annotations")
    raise SystemExit("no DcgmExporter in " + name)

def check(label, got, want):
    global fails
    ok = got == want
    print(("PASS " if ok else "FAIL ") + label + ("" if ok else "  got=%r want=%r" % (got, want)))
    fails += 0 if ok else 1

cdi = {"nvidia.cdi.k8s.io/container.dcgm-exporter": "management.nvidia.com/gpu=all"}
check("default: no annotations block", annotations("none.yaml"), None)
check("component annotations land in metadata", annotations("component.yaml"), cdi)
check("root podAnnotations is the fallback", annotations("root.yaml"), {"team": "obs"})
check("component replaces root, no merge", annotations("both.yaml"), cdi)
sys.exit(1 if fails else 0)
PY
