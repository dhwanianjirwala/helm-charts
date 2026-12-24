#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
#
# Pins the shape of the GKE TPU branch of the OTEL Container Insights pipeline
# (metrics/cw_k8s_ci_v0_tpu): when it renders, how it discovers its node, which
# metrics it keeps, how it attributes them to pods, and that it runs the same
# chart-wide processors, in the same order, as the DCGM device pipeline.
#
# Assertions run on the parsed otelConfig (PyYAML), not on rendered text.
# This is a template-level test -- it renders locally and never touches a cluster.
#
# Run from anywhere:
#     bash charts/amazon-cloudwatch-observability/tests/tpu_pipeline_shape.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
HELM="${HELM:-helm}"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

ROLE=arn:aws:iam::123456789012:role/test

# render <out> <args...>: base flags = Container Insights on, GKE, DCGM on (for the
# order comparison). Later --set flags override earlier ones.
render() {
    local out="$1"; shift
    "$HELM" template "$CHART_DIR" \
        --set region=us-west-2 \
        --set clusterName=test-cluster \
        --set otlp.enabled=false \
        --set otelContainerInsights.enabled=true \
        --set k8sMode=GKE \
        --set roleArn="$ROLE" \
        --set dcgmExporter.enabled=true \
        "$@" > "$out"
}

render "${TMP_DIR}/default.yaml"
render "${TMP_DIR}/filters.yaml" \
    --set-json 'otelFilters={"namespaces":{"exclude":["kube-system"]},"metricNames":{"exclude":["duty_cycle"]},"nodeLabels":{"include":["*","karpenter.k8s.aws/instance-gpu-name"]}}'
render "${TMP_DIR}/tpu_off.yaml" --set otelContainerInsights.solutions.tpu.enabled=false
render "${TMP_DIR}/solutions_off.yaml" --set otelContainerInsights.solutions.enabled=false
render "${TMP_DIR}/not_gke.yaml" --set k8sMode=K8S
render "${TMP_DIR}/ci_off.yaml" --set otelContainerInsights.enabled=false

python3 - "${TMP_DIR}" <<'PY'
import sys

import yaml

D = sys.argv[1]
NODE_AGENT = "cloudwatch-agent"
SCRAPER = "cloudwatch-agent-cluster-scraper"
PIPELINE = "metrics/cw_k8s_ci_v0_tpu"
DCGM = "metrics/cw_k8s_ci_v0_dcgm"
RECEIVER = "prometheus/cw_k8s_ci_v0_tpu"
PROMOTE = "transform/cw_k8s_ci_v0_tpu_promote"
SCOPE = "transform/cw_k8s_ci_v0_set_scope_tpu"
FILTER = "filter/cw_k8s_ci_v0_tpu"
GROUPBY = "groupbyattrs/cw_k8s_ci_v0_tpu"
SET_UNIT = "transform/cw_k8s_ci_v0_set_unit"
OPTIONAL = {  # processor -> otelFilters setting that adds it
    "transform/cw_k8s_ci_v0_device_namespaces": "namespaces",
    "transform/cw_k8s_ci_v0_metrics_labels": "nodeLabels",
    "filter/cw_k8s_ci_v0_metric_names": "metricNames",
}
METRICS = {
    "tensorcore_utilization", "memory_bandwidth_utilization", "duty_cycle",
    "memory_used", "memory_total",
}
METRICS |= {m + "_node" for m in set(METRICS)}

GREEN, RED, YELLOW, RESET = "\033[0;32m", "\033[0;31m", "\033[1;33m", "\033[0m"
passed = failed = 0


def check(desc, ok):
    global passed, failed
    if ok:
        print(f"  {GREEN}PASS{RESET}: {desc}")
        passed += 1
    else:
        print(f"  {RED}FAIL{RESET}: {desc}")
        failed += 1
    return ok


def otel_config(name, agent):
    with open(f"{D}/{name}.yaml") as f:
        for doc in yaml.safe_load_all(f):
            if (doc or {}).get("kind") == "AmazonCloudWatchAgent" and \
                    doc["metadata"]["name"] == agent:
                return yaml.safe_load(doc["spec"].get("otelConfig") or "{}") or {}
    return {}


def pipelines(cfg):
    return (cfg.get("service") or {}).get("pipelines") or {}


def has_tpu(cfg):
    p = cfg.get("processors") or {}
    return (PIPELINE in pipelines(cfg) or RECEIVER in (cfg.get("receivers") or {})
            or any(k.endswith("_tpu") or k.endswith("_tpu_promote") for k in p))


# --- Gating ---------------------------------------------------------------------
print(f"\n{YELLOW}[gating]{RESET}")
cfg = otel_config("default", NODE_AGENT)
check("node agent renders an otelConfig", bool(cfg))
check("default on GKE: pipeline renders on the node agent", PIPELINE in pipelines(cfg))
check("default on GKE: receiver renders", RECEIVER in (cfg.get("receivers") or {}))
scraper = otel_config("default", SCRAPER)
check("cluster scraper never gets the TPU pipeline", not has_tpu(scraper))
for case, why in [("tpu_off", "solutions.tpu.enabled=false"),
                  ("solutions_off", "solutions.enabled=false"),
                  ("not_gke", "k8sMode is not GKE"),
                  ("ci_off", "otelContainerInsights.enabled=false")]:
    c = otel_config(case, NODE_AGENT)
    check(f"no TPU config when {why}", not has_tpu(c))
check("DCGM pipeline unaffected when TPU is off",
      DCGM in pipelines(otel_config("tpu_off", NODE_AGENT)))

# --- Receiver -------------------------------------------------------------------
print(f"\n{YELLOW}[receiver]{RESET}")
recv = (cfg.get("receivers") or {}).get(RECEIVER) or {}
scrape = (((recv.get("config") or {}).get("scrape_configs")) or [{}])[0]
sd = (scrape.get("kubernetes_sd_configs") or [{}])[0]
check("node discovery role", sd.get("role") == "node")
check("node discovery limited to this node by a field selector",
      sd.get("selectors") == [{"role": "node", "field": "metadata.name=${env:K8S_NODE_NAME}"}])
relabels = scrape.get("relabel_configs") or []
check("keeps only nodes with the gke-tpu-accelerator label",
      any(r.get("action") == "keep" and
          r.get("source_labels") == ["__meta_kubernetes_node_label_cloud_google_com_gke_tpu_accelerator"]
          for r in relabels))
check("no relabel rule on the node name (the selector does that)",
      not any("__meta_kubernetes_node_name" in (r.get("source_labels") or []) for r in relabels))
check("scrape target is <InternalIP>:2112",
      any(r.get("target_label") == "__tpu_metrics_port" and r.get("replacement") == "2112" for r in relabels) and
      any(r.get("source_labels") == ["__meta_kubernetes_node_address_InternalIP", "__tpu_metrics_port"] and
          r.get("separator") == ":" and r.get("target_label") == "__address__" for r in relabels))
# The agent and the collector each unescape `$$`, so a capture reference such as $1 or ${1} in a relabel
# replacement reaches the collector as an environment variable reference and the agent fails to start
# ("environment variable \"1\" has invalid name"). Seen on a real GKE cluster.
check("no `$` in the receiver's relabel replacements",
      not any("$" in str(r.get("replacement", "")) for r in relabels))
check("job uses the shared metricResolution", bool(scrape.get("scrape_interval")))
check("job sets a scrape timeout", bool(scrape.get("scrape_timeout")))

# --- Filter ---------------------------------------------------------------------
print(f"\n{YELLOW}[metric allowlist]{RESET}")
procs = cfg.get("processors") or {}
stmts = ((procs.get(FILTER) or {}).get("metrics") or {}).get("metric") or []
check("filter has one drop-unless-allowlisted condition", len(stmts) == 1)
rx = stmts[0] if stmts else ""
listed = set(rx.split('"^(')[1].split(")$")[0].split("|")) if '"^(' in rx else set()
check("allowlist is exactly the agreed metric names", listed == METRICS)
if listed != METRICS:
    print(f"        extra={sorted(listed - METRICS)} missing={sorted(METRICS - listed)}")

# --- Processor chain ------------------------------------------------------------
print(f"\n{YELLOW}[processor chain vs DCGM]{RESET}")
chain = pipelines(cfg).get(PIPELINE, {}).get("processors") or []
dcgm = pipelines(cfg).get(DCGM, {}).get("processors") or []
check("every processor in the chain is defined", all(p in procs for p in chain))
for needed in ["transform/cw_k8s_ci_v0_drop_deprecated_semconv", SET_UNIT,
               "transform/cw_k8s_ci_v0_service_identity", "transform/cw_k8s_ci_v0_pod_topology",
               "awsattributelimit/cw_k8s_ci_v0", "batch/cw_k8s_ci_v0_metrics_dest"]:
    check(f"chain has {needed}", needed in chain)
check("batch is last", bool(chain) and chain[-1] == "batch/cw_k8s_ci_v0_metrics_dest")
# The chart-wide processors, in DCGM's order. DCGM-specific ones are dropped from
# its chain and the TPU-specific ones from ours before comparing.
dcgm_common = [p for p in dcgm if "dcgm" not in p and p != "filter/cw_k8s_ci_v0_scrape_metadata"]
tpu_common = [p for p in chain if "tpu" not in p]
check("chart-wide processors match DCGM's, in the same order", tpu_common == dcgm_common)
if tpu_common != dcgm_common:
    print(f"        tpu ={tpu_common}\n        dcgm={dcgm_common}")
for name, setting in OPTIONAL.items():
    check(f"{name} absent when otelFilters.{setting} is not set", name not in chain)
check("TPU promote runs after groupbyattrs",
      GROUPBY in chain and PROMOTE in chain and chain.index(GROUPBY) < chain.index(PROMOTE))

# --- otelFilters applied --------------------------------------------------------
print(f"\n{YELLOW}[otelFilters configured]{RESET}")
fchain = pipelines(otel_config("filters", NODE_AGENT)).get(PIPELINE, {}).get("processors") or []
fdcgm = pipelines(otel_config("filters", NODE_AGENT)).get(DCGM, {}).get("processors") or []
for name, setting in OPTIONAL.items():
    check(f"{name} present when otelFilters.{setting} is set", name in fchain)
check("with filters, chart-wide processors still match DCGM's order",
      [p for p in fchain if "tpu" not in p] ==
      [p for p in fdcgm if "dcgm" not in p and p != "filter/cw_k8s_ci_v0_scrape_metadata"])
ns = fchain.index("transform/cw_k8s_ci_v0_device_namespaces") if "transform/cw_k8s_ci_v0_device_namespaces" in fchain else -1
k8s = next((i for i, p in enumerate(fchain) if p.startswith("k8sattributes/")), -1)
check("namespace filter runs after promote and before k8sattributes",
      fchain.index(PROMOTE) < ns < k8s)

# --- Attribute promotion --------------------------------------------------------
print(f"\n{YELLOW}[attribute promotion]{RESET}")
check("groupbyattrs keys are pod, namespace, container",
      (procs.get(GROUPBY) or {}).get("keys") == ["pod", "namespace", "container"])
groups = (procs.get(PROMOTE) or {}).get("metric_statements") or []
check("promote has resource, datapoint, resource groups in that order",
      [g.get("context") for g in groups] == ["resource", "datapoint", "resource"])
if len(groups) == 3:
    s0, s1, s2 = (g["statements"] for g in groups)
    for raw, dst in [("pod", "k8s.pod.name"), ("namespace", "k8s.namespace.name"),
                     ("container", "k8s.container.name")]:
        check(f"resource sets {dst} from {raw}",
              f'set(attributes["{dst}"], attributes["{raw}"]) where attributes["{raw}"] != nil' in s0)
        check(f"datapoint copies {raw} back from the resource",
              f'set(attributes["{raw}"], resource.attributes["{raw}"]) where resource.attributes["{raw}"] != nil' in s1)
        check(f"resource deletes raw {raw} after the copy-back",
              f'delete_key(attributes, "{raw}") where attributes["{raw}"] != nil' in s2)

# --- Scope ----------------------------------------------------------------------
print(f"\n{YELLOW}[scope]{RESET}")
sg = (procs.get(SCOPE) or {}).get("metric_statements") or []
flat = [s for g in sg for s in g.get("statements") or []]
check("scope context", [g.get("context") for g in sg] == ["scope"])
for want in ['set(scope.name, "tpu-device-plugin")',
             'set(attributes["cloudwatch.source"], "cloudwatch-agent")',
             'set(attributes["cloudwatch.solution"], "k8s-otel-container-insights")',
             'set(attributes["cloudwatch.pipeline"], "tpu")']:
    check(f"scope statement: {want}", want in flat)

# --- Units ----------------------------------------------------------------------
print(f"\n{YELLOW}[units]{RESET}")
unit_stmts = [s for g in (procs.get(SET_UNIT) or {}).get("metric_statements") or []
              for s in g.get("statements") or []]
percent = next((s for s in unit_stmts if s.startswith('set(unit, "%") where IsMatch(name, "^(tensorcore')), "")
byt = next((s for s in unit_stmts if s.startswith('set(unit, "By") where IsMatch(name, "^memory_')), "")
check("percent unit covers tensorcore, memory bandwidth and duty cycle (and _node)",
      all(m in percent for m in ["tensorcore_utilization", "memory_bandwidth_utilization", "duty_cycle", "(_node)?"]))
check("byte unit covers memory_used and memory_total (and _node)",
      "memory_(used|total)(_node)?" in byt)

total = passed + failed
print("\n=== Summary ===")
if failed:
    print(f"{RED}{failed} of {total} checks failed.{RESET}")
    sys.exit(1)
print(f"{GREEN}All {total} checks passed.{RESET}")
PY
