// Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: Apache-2.0

package scenarios

import (
	"context"
	"fmt"
	"regexp"
	"strings"
	"testing"

	"github.com/aws-observability/helm-charts/integration-tests/amazon-cloudwatch-observability/util"
	"github.com/aws-observability/helm-charts/integration-tests/amazon-cloudwatch-observability/validations/minikube"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/client-go/dynamic"
)

// clusterName matches clusterName in the scenario's values.yaml. The AKS cloud.resource_id
// derivation templates it into the replace_pattern regex, so the test asserts against it.
const clusterName = "minikube"

// TestAKSOtelContainerInsights validates that installing with k8sMode=AKS renders the
// AKS-specific OTEL Container Insights configuration onto the AmazonCloudWatchAgent CRs.
//
// This asserts on the rendered CRs rather than on running agents: AKS-mode agent pods do not
// become healthy on minikube (no Azure IMDS / workload identity), but the CRs are applied by the
// helm release regardless, so the AKS-specific config they carry is verifiable here.
func TestAKSOtelContainerInsights(t *testing.T) {
	k8sClient, err := util.NewK8sClient()
	require.NoError(t, err, "failed to create k8s client")

	ns, err := k8sClient.GetNamespace(minikube.Namespace)
	assert.NoError(t, err)
	assert.Equal(t, minikube.Namespace, ns.Name)

	exists, err := k8sClient.ValidateDeploymentExists(minikube.Namespace, "amazon-cloudwatch-observability-controller-manager")
	assert.NoError(t, err)
	assert.True(t, exists, "operator deployment should exist")

	dynamicClient, err := k8sClient.GetDynamicClient()
	require.NoError(t, err, "failed to get dynamic client")

	gvr := schema.GroupVersionResource{
		Group:    "cloudwatch.aws.amazon.com",
		Version:  "v1alpha1",
		Resource: "amazoncloudwatchagents",
	}
	agentList, err := dynamicClient.Resource(gvr).Namespace(minikube.Namespace).List(
		context.Background(), metav1.ListOptions{},
	)
	require.NoError(t, err, "failed to list AmazonCloudWatchAgent CRs")

	agentMap := make(map[string]unstructured.Unstructured)
	for _, agent := range agentList.Items {
		agentMap[agent.GetName()] = agent
	}

	t.Run("NodeAgentAKSConfig", func(t *testing.T) {
		validateAKSOtelConfig(t, agentMap, "cloudwatch-agent")
	})
	t.Run("ClusterScraperAKSConfig", func(t *testing.T) {
		validateAKSOtelConfig(t, agentMap, "cloudwatch-agent-cluster-scraper")
	})
	t.Run("ServiceAttributes", func(t *testing.T) {
		validateAKSServiceAttributes(t, agentMap)
	})
	t.Run("HostAttributes", func(t *testing.T) {
		validateAKSHostAttributes(t, agentMap)
	})
	t.Run("OTELConfigRouting", func(t *testing.T) {
		validateOTELConfigRoutingAKS(t, agentMap)
	})
	t.Run("WebhookEnforcerDisabled", func(t *testing.T) {
		validateAKSWebhookEnforcerDisabled(t, k8sClient)
	})
	t.Run("ApiserverTLSServerName", func(t *testing.T) {
		validateAKSApiserverTLSServerName(t, agentMap)
	})
	t.Run("DcgmExporter", func(t *testing.T) {
		validateAKSDcgmExporter(t, dynamicClient)
	})
	t.Run("DcgmHostProfilingScrape", func(t *testing.T) {
		validateAKSDcgmHostProfilingScrape(t, agentMap)
	})

	t.Log("AKS OTEL Container Insights scenario validation passed")
}

// otelConfigOf returns the CR's spec.otelConfig, failing the test if it is missing.
func otelConfigOf(t *testing.T, agentMap map[string]unstructured.Unstructured, name string) string {
	t.Helper()
	agent, exists := agentMap[name]
	if !assert.True(t, exists, "%s CR should exist", name) {
		return ""
	}
	spec, ok := agent.Object["spec"].(map[string]interface{})
	if !assert.True(t, ok, "%s spec should be a map", name) {
		return ""
	}
	otelConfig, ok := spec["otelConfig"].(string)
	if !assert.True(t, ok, "%s otelConfig should be a string", name) {
		return ""
	}
	assert.NotEmpty(t, otelConfig, "%s otelConfig should not be empty", name)
	return otelConfig
}

// validateAKSOtelConfig checks that a CR's otelConfig uses the AKS resource detectors and the
// Azure cloud.resource_id derivation, and that no EKS/EC2-specific constructs remain.
func validateAKSOtelConfig(t *testing.T, agentMap map[string]unstructured.Unstructured, name string) {
	otelConfig := otelConfigOf(t, agentMap, name)
	if otelConfig == "" {
		return
	}

	// AKS resource detectors, not EKS/EC2. Match the list entries ("- aks") so an unrelated
	// "azure"-prefixed attribute cannot satisfy the check.
	assert.True(t, strings.Contains(otelConfig, "- aks"),
		"%s otelConfig should use the aks resource detector", name)
	assert.True(t, strings.Contains(otelConfig, "- azure"),
		"%s otelConfig should use the azure resource detector", name)
	assert.False(t, strings.Contains(otelConfig, "- eks"),
		"%s otelConfig should NOT use the eks resource detector on AKS", name)
	assert.False(t, strings.Contains(otelConfig, "- ec2"),
		"%s otelConfig should NOT use the ec2 resource detector on AKS", name)

	assert.True(t, strings.Contains(otelConfig, "Microsoft.ContainerService/managedClusters"),
		"%s cloud.resource_id should be an Azure managedClusters id", name)
	assert.False(t, strings.Contains(otelConfig, "arn:aws:eks:"),
		"%s cloud.resource_id should NOT be an EKS ARN on AKS", name)

	assert.True(t, strings.Contains(otelConfig, "_tmp.azure.resourcegroup.name"),
		"%s should derive the cluster resource group via a scratch attribute", name)
	assert.True(t, strings.Contains(otelConfig, `"^MC_(.+)_`+clusterName+`_[^_]+$"`),
		"%s replace_pattern regex should anchor on the cluster name", name)
	// $$$1 survives Helm ($ passthrough) then confmap ($$->$) to reach OTTL as $1; a bare $1 is eaten
	// as an env-var reference and crashes the agent. Asserted apart from the regex: Helm wraps the
	// long line between the two replace_pattern args.
	assert.True(t, strings.Contains(otelConfig, `"$$$1"`),
		"%s replace_pattern should use the $$$1 backreference", name)
	assert.True(t, strings.Contains(otelConfig, `delete_key`) &&
		strings.Contains(otelConfig, `_tmp.azure.resourcegroup.name`),
		"%s should delete_key the scratch attribute so it does not leak", name)
}

// validateOTELConfigRoutingAKS verifies the AKS overlay did not disturb the node/cluster pipeline split.
func validateOTELConfigRoutingAKS(t *testing.T, agentMap map[string]unstructured.Unstructured) {
	node := otelConfigOf(t, agentMap, "cloudwatch-agent")
	if node != "" {
		assert.True(t, strings.Contains(node, "kubeletstats"),
			"node agent otelConfig should contain the kubeletstats receiver (node-level)")
		assert.False(t, strings.Contains(node, "cw_k8s_ci_v0_apiserver"),
			"node agent otelConfig should NOT contain the apiserver receiver (cluster-level)")
	}
	scraper := otelConfigOf(t, agentMap, "cloudwatch-agent-cluster-scraper")
	if scraper != "" {
		assert.True(t, strings.Contains(scraper, "cw_k8s_ci_v0_apiserver"),
			"cluster-scraper otelConfig should contain the apiserver receiver (cluster-level)")
		assert.False(t, strings.Contains(scraper, "kubeletstats"),
			"cluster-scraper otelConfig should NOT contain the kubeletstats receiver (node-level)")
	}
}

// validateAKSApiserverTLSServerName checks the apiserver scrape verifies TLS against a DNS SAN. On
// AKS, endpoints SD dials the managed control-plane IP, which is absent from the serving cert's SANs,
// so without server_name every scrape fails TLS and no apiserver metrics reach CloudWatch.
func validateAKSApiserverTLSServerName(t *testing.T, agentMap map[string]unstructured.Unstructured) {
	scraper := otelConfigOf(t, agentMap, "cloudwatch-agent-cluster-scraper")
	if scraper == "" {
		return
	}
	assert.True(t, strings.Contains(scraper, "server_name: kubernetes.default.svc"),
		"cluster-scraper otelConfig should set server_name for the apiserver TLS scrape on AKS")
}

// validateAKSServiceAttributes checks the service.*/deployment.environment.name attributes on both
// agents. The node agent sets them on its own metrics. The cluster-scraper sets them only on
// kube-state-metrics series, from the pod or workload each series describes (never from the
// scraper itself), through transform/cw_k8s_ci_v0_service_identity. Its control-plane pipelines
// keep the receiver's identity and only drop the extracted service identity inputs.
func validateAKSServiceAttributes(t *testing.T, agentMap map[string]unstructured.Unstructured) {
	serviceAttrs := []string{"service.name", "service.namespace", "deployment.environment.name"}

	node := otelConfigOf(t, agentMap, "cloudwatch-agent")
	if node != "" {
		for _, a := range serviceAttrs {
			assert.True(t, strings.Contains(node, a),
				"node agent otelConfig should set %s on AKS", a)
		}
	}

	const (
		identity    = "transform/cw_k8s_ci_v0_service_identity"
		dropInputs  = "transform/cw_k8s_ci_v0_drop_service_identity_inputs"
		ksmPipeline = "metrics/cw_k8s_ci_v0_kube_state_metrics"
	)
	controlPlane := []string{
		"metrics/cw_k8s_ci_v0_karpenter",
		"metrics/cw_k8s_ci_v0_keda",
		"metrics/cw_k8s_ci_v0_kserve_controlplane",
		"metrics/cw_k8s_ci_v0_knative_controlplane",
	}

	scraper := otelConfigMapOf(t, agentMap, "cloudwatch-agent-cluster-scraper")
	if scraper == nil {
		return
	}
	processors, _, _ := unstructured.NestedMap(scraper, "processors")
	pipelines, _, _ := unstructured.NestedMap(scraper, "service", "pipelines")

	// Only the service identity processor writes the attributes.
	_, hasIdentity := processors[identity]
	assert.True(t, hasIdentity, "cluster-scraper otelConfig should define %s", identity)
	for name, processor := range processors {
		if name == identity {
			continue
		}
		text := fmt.Sprint(processor)
		for _, a := range serviceAttrs {
			assert.False(t, strings.Contains(text, `"`+a+`"]`),
				"cluster-scraper processor %s should not set %s; only %s does", name, a, identity)
		}
	}

	processorsOf := func(pipeline string) ([]string, bool) {
		raw, found, _ := unstructured.NestedSlice(pipelines, pipeline, "processors")
		if !found {
			return nil, false
		}
		names := make([]string, 0, len(raw))
		for _, p := range raw {
			if s, ok := p.(string); ok {
				names = append(names, s)
			}
		}
		return names, true
	}
	contains := func(list []string, want string) bool {
		for _, s := range list {
			if s == want {
				return true
			}
		}
		return false
	}

	// The identity processor runs in the kube-state-metrics pipeline and nowhere else.
	for name := range pipelines {
		procs, _ := processorsOf(name)
		assert.Equal(t, name == ksmPipeline, contains(procs, identity),
			"cluster-scraper pipeline %s: %s should be used only in %s", name, identity, ksmPipeline)
	}
	ksm, found := processorsOf(ksmPipeline)
	if assert.True(t, found, "cluster-scraper otelConfig should have %s", ksmPipeline) {
		assert.True(t, contains(ksm, identity), "%s should use %s", ksmPipeline, identity)
	}

	// The control-plane pipelines describe the chart's own scrape targets: they drop the inputs.
	for _, name := range controlPlane {
		procs, found := processorsOf(name)
		if !found {
			continue
		}
		assert.True(t, contains(procs, dropInputs), "%s should use %s", name, dropInputs)
		assert.False(t, contains(procs, identity), "%s should not use %s", name, identity)
	}
}

// validateAKSHostAttributes checks host/VM identity attributes are enabled on the node agent but
// disabled on the cluster-scraper (a Deployment whose own host is not the node it scrapes).
func validateAKSHostAttributes(t *testing.T, agentMap map[string]unstructured.Unstructured) {
	hostAttrs := []string{"host.id", "host.name", "azure.vm.name", "azure.vm.scaleset.name", "azure.vm.size"}

	assertEnabled := func(who, otelConfig string, want bool) {
		if otelConfig == "" {
			return
		}
		for _, a := range hostAttrs {
			re := regexp.MustCompile(regexp.QuoteMeta(a) + `:\s*enabled: (true|false)`)
			m := re.FindStringSubmatch(otelConfig)
			if !assert.NotNil(t, m, "%s otelConfig should set enabled for %s", who, a) {
				continue
			}
			assert.Equal(t, want, m[1] == "true",
				"%s otelConfig should have %s enabled=%t", who, a, want)
		}
	}

	assertEnabled("node agent", otelConfigOf(t, agentMap, "cloudwatch-agent"), true)
	assertEnabled("cluster-scraper", otelConfigOf(t, agentMap, "cloudwatch-agent-cluster-scraper"), false)
}

// validateAKSWebhookEnforcerDisabled checks the webhook configurations carry the
// admissions.enforcer/disabled annotation on AKS. Without it, the AKS admissionsenforcer rewrites each
// webhook's namespaceSelector and takes server-side-apply ownership of the field, which makes the next
// helm upgrade fail with an apply conflict.
func validateAKSWebhookEnforcerDisabled(t *testing.T, k8sClient *util.K8sClient) {
	const enforcerDisabled = "admissions.enforcer/disabled"

	mwc, err := k8sClient.ListMutatingWebhookConfigurations()
	require.NoError(t, err, "failed to list MutatingWebhookConfigurations")
	assertEnforcerDisabled := func(name string, annotations map[string]string) {
		assert.Equal(t, "true", annotations[enforcerDisabled],
			"%s should set %s on AKS", name, enforcerDisabled)
	}

	foundMutating := false
	for _, wh := range mwc.Items {
		if wh.Name == minikube.WebhookName {
			foundMutating = true
			assertEnforcerDisabled(wh.Name, wh.Annotations)
		}
	}
	assert.True(t, foundMutating, "mutating webhook configuration %s should exist", minikube.WebhookName)

	vwc, err := k8sClient.ListValidatingWebhookConfigurations()
	require.NoError(t, err, "failed to list ValidatingWebhookConfigurations")
	validatingName := "amazon-cloudwatch-observability-validating-webhook-configuration"
	foundValidating := false
	for _, wh := range vwc.Items {
		if wh.Name == validatingName {
			foundValidating = true
			assertEnforcerDisabled(wh.Name, wh.Annotations)
		}
	}
	assert.True(t, foundValidating, "validating webhook configuration %s should exist", validatingName)
}

// dcgmExporterGVR is the DcgmExporter custom resource the chart renders for the NVIDIA DCGM exporter.
var dcgmExporterGVR = schema.GroupVersionResource{
	Group:    "cloudwatch.aws.amazon.com",
	Version:  "v1alpha1",
	Resource: "dcgmexporters",
}

// validateAKSDcgmExporter checks the DcgmExporter resource on AKS. It must select NVIDIA GPU nodes by
// the AKS accelerator label: the chart's EC2 instance-type allowlist matches no AKS node, so with it the
// exporter never schedules on any AKS GPU pool. The scenario sets dcgmExporter.profiling to true, so it must
// also not ask for the DCGM_FI_PROF_* fields, which make the exporter fail to start next to AKS's own
// exporter on a managed GPU pool.
func validateAKSDcgmExporter(t *testing.T, client dynamic.Interface) {
	exporter, err := client.Resource(dcgmExporterGVR).Namespace(minikube.Namespace).Get(
		context.Background(), "dcgm-exporter", metav1.GetOptions{},
	)
	require.NoError(t, err, "the DcgmExporter resource should exist on AKS")
	assertAKSDcgmExporterSpec(t, exporter)
}

// assertAKSDcgmExporterSpec holds the checks of validateAKSDcgmExporter that read the resource itself.
func assertAKSDcgmExporterSpec(t *testing.T, exporter *unstructured.Unstructured) {
	terms, found, err := unstructured.NestedSlice(exporter.Object,
		"spec", "affinity", "nodeAffinity", "requiredDuringSchedulingIgnoredDuringExecution", "nodeSelectorTerms")
	require.NoError(t, err)
	require.True(t, found, "the DcgmExporter should have required node affinity terms")

	// Flatten every match expression to "operator [values]", keyed by label.
	expressions := map[string]string{}
	for _, term := range terms {
		termMap, _ := term.(map[string]interface{})
		matches, _ := termMap["matchExpressions"].([]interface{})
		for _, m := range matches {
			expr, _ := m.(map[string]interface{})
			key, _ := expr["key"].(string)
			expressions[key] = fmt.Sprintf("%v %v", expr["operator"], expr["values"])
		}
	}
	assert.Equal(t, "In [nvidia]", expressions["kubernetes.azure.com/accelerator"],
		"the DcgmExporter should select GPU nodes by kubernetes.azure.com/accelerator on AKS")
	assert.Equal(t, "In [nvidia]", expressions["accelerator"],
		"the DcgmExporter should keep the deprecated accelerator label as a fallback for older AKS nodes")
	assert.NotContains(t, expressions, "node.kubernetes.io/instance-type",
		"the EC2 instance-type allowlist matches no AKS node and should not be used on AKS")

	metricsConfig, _, _ := unstructured.NestedString(exporter.Object, "spec", "metricsConfig")
	require.NotEmpty(t, metricsConfig, "the DcgmExporter should have a metricsConfig")
	assert.Contains(t, metricsConfig, "DCGM_FI_DEV_GPU_UTIL", "the field list should keep the ordinary GPU fields")
	hasExporterField := false
	for _, line := range strings.Split(metricsConfig, "\n") {
		assert.False(t, strings.HasPrefix(line, "DCGM_FI_PROF_"),
			"dcgmExporter.profiling is true, but the field list requests: %s", line)
		if strings.HasPrefix(line, "DCGM_EXP_") {
			hasExporterField = true
		}
	}
	assert.True(t, hasExporterField,
		"the DCGM_EXP_* fields are computed by the exporter itself and should stay on AKS")
}

// validateAKSDcgmHostProfilingScrape checks the profiling-only scrape of AKS's own DCGM exporter. It
// exists only on the Linux node agent, in its own pipeline next to the unchanged DCGM pipeline, and it
// reaches the exporter through node discovery narrowed to the agent's own managed-GPU node.
func validateAKSDcgmHostProfilingScrape(t *testing.T, agentMap map[string]unstructured.Unstructured) {
	const (
		hostReceiver = "prometheus/cw_k8s_ci_v0_dcgm_host"
		hostFilter   = "filter/cw_k8s_ci_v0_dcgm_host"
		hostScope    = "transform/cw_k8s_ci_v0_set_scope_dcgm_host"
		hostPipeline = "metrics/cw_k8s_ci_v0_dcgm_host"
		dcgmPipeline = "metrics/cw_k8s_ci_v0_dcgm"
	)

	node := otelConfigMapOf(t, agentMap, "cloudwatch-agent")
	if node != nil {
		receivers, _, _ := unstructured.NestedMap(node, "receivers")
		processors, _, _ := unstructured.NestedMap(node, "processors")
		pipelines, _, _ := unstructured.NestedMap(node, "service", "pipelines")

		assert.Contains(t, receivers, hostReceiver, "node agent should define the AKS host receiver")
		assert.Contains(t, processors, hostFilter, "node agent should define the profiling-only filter")
		assert.Contains(t, processors, hostScope, "node agent should define the scope transform for AKS's exporter")
		assert.Contains(t, pipelines, hostPipeline, "node agent should have its own pipeline for the host scrape")
		assert.Contains(t, pipelines, dcgmPipeline, "the existing DCGM pipeline should still be present")

		hostReceivers, _, _ := unstructured.NestedStringSlice(pipelines, hostPipeline, "receivers")
		assert.Equal(t, []string{hostReceiver}, hostReceivers, "%s should read only from the host receiver", hostPipeline)
		hostProcessors, _, _ := unstructured.NestedStringSlice(pipelines, hostPipeline, "processors")
		assert.Contains(t, hostProcessors, hostFilter, "%s should use the profiling-only filter", hostPipeline)
		assert.Contains(t, hostProcessors, hostScope, "%s should use the host scope transform", hostPipeline)
		dcgmReceivers, _, _ := unstructured.NestedStringSlice(pipelines, dcgmPipeline, "receivers")
		assert.NotContains(t, dcgmReceivers, hostReceiver,
			"the existing DCGM pipeline should not read from the host receiver")

		assert.Contains(t, fmt.Sprint(processors[hostFilter]), `not IsMatch(name, "^DCGM_FI_PROF_")`,
			"the host scrape should keep only the DCGM_FI_PROF_* fields")
		scope := fmt.Sprint(processors[hostScope])
		assert.Contains(t, scope, "github.com/NVIDIA/dcgm-exporter", "the host series should carry the DCGM exporter scope name")
		assert.Contains(t, scope, `set(scope.version, "")`,
			"the host series should not be stamped with this chart's exporter image tag")

		jobs, _, _ := unstructured.NestedSlice(receivers, hostReceiver, "config", "scrape_configs")
		if assert.Len(t, jobs, 1, "the host receiver should have exactly one scrape job") {
			job, _ := jobs[0].(map[string]interface{})
			assert.Equal(t, "dcgm-host", job["job_name"])
			assert.NotContains(t, job, "static_configs", "the target comes from node discovery, not a fixed list")

			discovery, _ := job["kubernetes_sd_configs"].([]interface{})
			if assert.Len(t, discovery, 1, "the job should use one service discovery config") {
				discoveryConfig, _ := discovery[0].(map[string]interface{})
				assert.Equal(t, "node", discoveryConfig["role"], "AKS's exporter is a host service, so discovery is by node, not pod")
			}

			relabels, _ := job["relabel_configs"].([]interface{})
			hasRule := func(match func(rule map[string]interface{}) bool) bool {
				for _, r := range relabels {
					if rule, ok := r.(map[string]interface{}); ok && match(rule) {
						return true
					}
				}
				return false
			}
			keepsLabel := func(sourceLabel, regex string) func(map[string]interface{}) bool {
				return func(rule map[string]interface{}) bool {
					sources, _ := rule["source_labels"].([]interface{})
					return rule["action"] == "keep" && rule["regex"] == regex &&
						len(sources) == 1 && sources[0] == sourceLabel
				}
			}
			assert.True(t, hasRule(keepsLabel("__meta_kubernetes_node_name", "${env:K8S_NODE_NAME}")),
				"the job should keep only the agent's own node")
			assert.True(t, hasRule(keepsLabel("__meta_kubernetes_node_label_kubernetes_azure_com_dcgm_exporter", "enabled")),
				"the job should keep only nodes labelled kubernetes.azure.com/dcgm-exporter=enabled")
			assert.True(t, hasRule(func(rule map[string]interface{}) bool {
				return rule["target_label"] == "__address__" && rule["replacement"] == "${env:HOST_IP}:19400"
			}), "the job should scrape the node's host address on port 19400")
		}
	}

	// Only the Linux node agent scrapes the host exporter: not the cluster scraper, not the Windows agents.
	for name, agent := range agentMap {
		if name == "cloudwatch-agent" {
			continue
		}
		otelConfig, _, _ := unstructured.NestedString(agent.Object, "spec", "otelConfig")
		assert.NotContains(t, otelConfig, "dcgm_host", "%s should not carry the AKS host scrape", name)
		assert.NotContains(t, otelConfig, "19400", "%s should not scrape AKS's DCGM exporter port", name)
	}
}
