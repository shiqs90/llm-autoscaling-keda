# KEDA — the autoscaler this project is about.
#
# Platform component, so it lives in Terraform alongside the GPU Operator rather than as a
# README step. The ScaledObject itself does NOT belong here: it targets one specific
# Deployment and is application config, so it stays in keda-scaledobject.yaml and is applied
# with kubectl.
#
# The chart installs the operator (watches ScaledObjects), the metrics API server (serves
# external metrics to the HPA), and the admission webhooks. It also installs the
# ScaledObject CRD — without this release, `kubectl apply -f keda-scaledobject.yaml` fails
# with `no matches for kind "ScaledObject"`.
#
# KEDA does not replace the HPA. It creates one HPA per ScaledObject and feeds it Prometheus
# values, which is why `kubectl get hpa keda-hpa-vllm-qwen-1p5b` shows a live HPA afterwards.
resource "helm_release" "keda" {
  name             = "keda"
  repository       = "https://kedacore.github.io/charts"
  chart            = "keda"
  version          = "2.20.1"
  namespace        = "keda"
  create_namespace = true

  # No nodeSelector or tolerations needed: the GPU nodes carry the
  # nvidia.com/gpu=present:NoSchedule taint and KEDA tolerates nothing, so its pods land on
  # the system node by default — which is what we want. An autoscaler that can only run on
  # the nodes it scales to zero cannot bring them back.

  depends_on = [module.eks]
}
