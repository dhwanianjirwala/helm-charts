#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
#
# Pins how the DCGM exporter gets the GPU on GKE, and when it asks for profiling fields.
#
#   1. dcgmExporter.profiling (auto | enabled | disabled; booleans accepted). On GKE `auto` leaves the
#      DCGM_FI_PROF_* fields out, because GKE's managed DCGM exporter may hold the profiling counters on
#      a node and nothing reliable says so ahead of time. `enabled` keeps them, `disabled` drops them, and
#      everywhere except GKE `auto` keeps them. An invalid value fails the render. The chart does not look
#      the managed exporter up at install time (see the dcgm-exporter.profilingOmitted helper).
#   2. On GKE the exporter mounts the node's driver libraries read-only at /usr/local/nvidia, sets
#      LD_LIBRARY_PATH, and runs privileged, because NVML needs the libraries AND the device nodes.
#      dcgmExporter.nvidiaDriverMount.enabled=false drops the mount and the env var, and
#      dcgmExporter.securityContext.privileged=false is honoured. Other platforms get none of it.
#   3. The DCGM_EXP_* fields are not profiling fields and stay when profiling is left out.
#   5. dcgmExporter.gpuIdType (uid | device-name) sets DCGM_EXPORTER_KUBERNETES_GPU_ID_TYPE; empty sets nothing; any
#      other value fails the render.
#   4. On GKE in `auto` mode the agent reads the profiling fields from GKE's managed exporter (job
#      dcgm-exporter-gke-managed, its own pipeline, profiling fields only). `enabled`, `disabled` and other
#      platforms have no such receiver or pipeline.
#
# Template-level test -- it renders locally and never touches a cluster.
#
# Run from anywhere:
#     bash charts/amazon-cloudwatch-observability/tests/dcgm_gke_profiling_driver.sh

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
        --set dcgmExporter.enabled=true \
        "$@" > "$out"
}

render "${TMP_DIR}/gke.yaml" --set k8sMode=GKE
render "${TMP_DIR}/gke-enabled.yaml" --set k8sMode=GKE --set dcgmExporter.profiling=enabled
render "${TMP_DIR}/gke-true.yaml" --set k8sMode=GKE --set dcgmExporter.profiling=true
render "${TMP_DIR}/gke-disabled.yaml" --set k8sMode=GKE --set dcgmExporter.profiling=disabled
render "${TMP_DIR}/gke-nomount.yaml" --set k8sMode=GKE --set dcgmExporter.nvidiaDriverMount.enabled=false
render "${TMP_DIR}/gke-unpriv.yaml" --set k8sMode=GKE --set dcgmExporter.securityContext.privileged=false
render "${TMP_DIR}/eks.yaml"
render "${TMP_DIR}/gke-devname.yaml" --set k8sMode=GKE --set dcgmExporter.gpuIdType=device-name
render "${TMP_DIR}/gke-uid.yaml" --set k8sMode=GKE --set dcgmExporter.gpuIdType=uid
if render "${TMP_DIR}/bad-id.yaml" --set k8sMode=GKE --set dcgmExporter.gpuIdType=name 2>"${TMP_DIR}/bad-id.err"; then echo bad > "${TMP_DIR}/bad-id.result"; else grep -q "must be uid or device-name" "${TMP_DIR}/bad-id.err" && echo rejected > "${TMP_DIR}/bad-id.result" || echo other-error > "${TMP_DIR}/bad-id.result"; fi
render "${TMP_DIR}/ci-gke.yaml" --set k8sMode=GKE --set otelContainerInsights.enabled=true
render "${TMP_DIR}/ci-gke-enabled.yaml" --set k8sMode=GKE --set otelContainerInsights.enabled=true --set dcgmExporter.profiling=enabled
render "${TMP_DIR}/ci-gke-disabled.yaml" --set k8sMode=GKE --set otelContainerInsights.enabled=true --set dcgmExporter.profiling=disabled
render "${TMP_DIR}/ci-eks.yaml" --set otelContainerInsights.enabled=true
render "${TMP_DIR}/eks-disabled.yaml" --set dcgmExporter.profiling=disabled
if render "${TMP_DIR}/bad.yaml" --set k8sMode=GKE --set dcgmExporter.profiling=sometimes 2>"${TMP_DIR}/bad.err"; then
    echo "bad" > "${TMP_DIR}/bad.result"
else
    grep -q "must be auto, enabled or disabled" "${TMP_DIR}/bad.err" && echo "rejected" > "${TMP_DIR}/bad.result" || echo "other-error" > "${TMP_DIR}/bad.result"
fi

python3 - "${TMP_DIR}" <<'PY'
import os
import sys
import yaml

d = sys.argv[1]
fails = 0

def exporter(name):
    for doc in yaml.safe_load_all(open(os.path.join(d, name))):
        if doc and doc.get("kind") == "DcgmExporter":
            return doc
    raise SystemExit("no DcgmExporter in " + name)

def fields(name, prefix):
    return [l.split(",")[0] for l in exporter(name)["spec"]["metricsConfig"].splitlines() if l.startswith(prefix)]

def check(label, ok, detail=""):
    global fails
    print(("PASS " if ok else "FAIL ") + label + ("" if ok else "  " + detail))
    fails += 0 if ok else 1

def container_env(name):
    return {e["name"]: e.get("value") for e in exporter(name)["spec"].get("env", [])}

def mounts(name):
    return [m["mountPath"] for m in exporter(name)["spec"].get("volumeMounts", [])]

def volumes(name):
    return [v["name"] for v in exporter(name)["spec"].get("volumes", [])]

def priv(name):
    return exporter(name)["spec"].get("securityContext", {}).get("privileged")

for name, want_prof in [("gke.yaml", False), ("gke-enabled.yaml", True), ("gke-true.yaml", True),
                        ("gke-disabled.yaml", False), ("eks.yaml", True), ("eks-disabled.yaml", False)]:
    got = len(fields(name, "DCGM_FI_PROF_")) > 0
    check("%s: profiling fields %s" % (name, "kept" if want_prof else "left out"), got == want_prof, "has PROF=%s" % got)
check("gke.yaml: DCGM_EXP_* fields stay when profiling is left out", len(fields("gke.yaml", "DCGM_EXP_")) > 0)
check("gke.yaml: non-profiling fields stay", "DCGM_FI_DEV_GPU_UTIL" in fields("gke.yaml", "DCGM_FI_DEV_"))

check("gke.yaml: driver libraries mounted at /usr/local/nvidia", "/usr/local/nvidia" in mounts("gke.yaml"), str(mounts("gke.yaml")))
check("gke.yaml: LD_LIBRARY_PATH includes /usr/local/nvidia/lib64", "/usr/local/nvidia/lib64" in (container_env("gke.yaml").get("LD_LIBRARY_PATH") or ""))
check("gke.yaml: runs privileged", priv("gke.yaml") is True, str(priv("gke.yaml")))
check("gke.yaml: keeps the SYS_ADMIN capability", "SYS_ADMIN" in exporter("gke.yaml")["spec"]["securityContext"]["capabilities"]["add"])
vols = {v["name"]: v for v in exporter("gke.yaml")["spec"]["volumes"]}
check("gke.yaml: the mount is the GKE driver directory",
      vols.get("nvidia-driver", {}).get("hostPath", {}).get("path") == "/home/kubernetes/bin/nvidia", str(vols.get("nvidia-driver")))

check("gke-nomount.yaml: no driver mount, volume or LD_LIBRARY_PATH",
      "/usr/local/nvidia" not in mounts("gke-nomount.yaml") and "nvidia-driver" not in volumes("gke-nomount.yaml")
      and "LD_LIBRARY_PATH" not in container_env("gke-nomount.yaml"))
check("gke-nomount.yaml: still privileged by default", priv("gke-nomount.yaml") is True)
check("gke-unpriv.yaml: privileged=false is honoured", priv("gke-unpriv.yaml") is False, str(priv("gke-unpriv.yaml")))

check("eks.yaml: no driver mount, no LD_LIBRARY_PATH, not privileged",
      "/usr/local/nvidia" not in mounts("eks.yaml") and "LD_LIBRARY_PATH" not in container_env("eks.yaml") and not priv("eks.yaml"))
check("eks.yaml: security context unchanged (SYS_ADMIN only)",
      exporter("eks.yaml")["spec"]["securityContext"] == {"capabilities": {"add": ["SYS_ADMIN"]}}, str(exporter("eks.yaml")["spec"]["securityContext"]))

def otel(name):
    for doc in yaml.safe_load_all(open(os.path.join(d, name))):
        if doc and doc.get("kind") == "AmazonCloudWatchAgent":
            c = doc["spec"].get("otelConfig")
            c = yaml.safe_load(c) if isinstance(c, str) else c
            if c and "service" in c and "pipelines" in c["service"]:
                return c
    raise SystemExit("no collector config in " + name)

PIPE = "metrics/cw_k8s_ci_v0_dcgm_gke_managed"
cfg = otel("ci-gke.yaml")
pl = cfg["service"]["pipelines"].get(PIPE)
check("ci-gke.yaml: auto has the GKE managed exporter pipeline", pl is not None)
if pl is not None:
    undefined = [x for x in pl["receivers"] if x not in cfg["receivers"]] + [x for x in pl["processors"] if x not in cfg["processors"]] + [x for x in pl["exporters"] if x not in cfg["exporters"]]
    check("ci-gke.yaml: every component of that pipeline is defined", not undefined, str(undefined))
    job = cfg["receivers"]["prometheus/cw_k8s_ci_v0_dcgm_gke_managed"]["config"]["scrape_configs"][0]
    check("ci-gke.yaml: scrapes gke-managed-system pods by the managed exporter label",
          job["job_name"] == "dcgm-exporter-gke-managed" and job["kubernetes_sd_configs"][0]["namespaces"]["names"] == ["gke-managed-system"]
          and any(r.get("regex") == "gke-managed-dcgm-exporter" for r in job["relabel_configs"]), str(job))
    check("ci-gke.yaml: keeps only the profiling fields",
          cfg["processors"]["filter/cw_k8s_ci_v0_dcgm_gke_managed"]["metrics"]["metric"] == ['not IsMatch(name, "^DCGM_FI_PROF_")'])
check("ci-gke.yaml: this chart's own exporter pipeline is still there", "metrics/cw_k8s_ci_v0_dcgm" in cfg["service"]["pipelines"])
for name in ("ci-gke-enabled.yaml", "ci-gke-disabled.yaml", "ci-eks.yaml"):
    c = otel(name)
    check(name + ": no GKE managed exporter pipeline, receiver or filter",
          PIPE not in c["service"]["pipelines"] and "prometheus/cw_k8s_ci_v0_dcgm_gke_managed" not in c["receivers"]
          and "filter/cw_k8s_ci_v0_dcgm_gke_managed" not in c["processors"])

ID = "DCGM_EXPORTER_KUBERNETES_GPU_ID_TYPE"
check("gke.yaml: no GPU id type is set by default", ID not in container_env("gke.yaml"), str(container_env("gke.yaml")))
check("eks.yaml: no GPU id type is set by default", ID not in container_env("eks.yaml"))
check("gke-devname.yaml: gpuIdType=device-name is passed to the exporter", container_env("gke-devname.yaml").get(ID) == "device-name", str(container_env("gke-devname.yaml")))
check("gke-uid.yaml: gpuIdType=uid is passed to the exporter", container_env("gke-uid.yaml").get(ID) == "uid", str(container_env("gke-uid.yaml")))
check("an invalid dcgmExporter.gpuIdType fails the render", open(os.path.join(d, "bad-id.result")).read().strip() == "rejected")
check("an invalid dcgmExporter.profiling fails the render", open(os.path.join(d, "bad.result")).read().strip() == "rejected")
sys.exit(1 if fails else 0)
PY
