# Project 8 — Event-Driven Autoscaling (KEDA): 80/20 Summary

The 20% of this project that delivers 80% of the interview value.

---

## 1. What I built (one sentence)
**KEDA** autoscaling for a vLLM engine driven by **real inference signals** (router request rate +
queue depth) from Prometheus — scaling **0 → 2 → 0** with **scale-to-zero**, no manual `kubectl scale`.

## 2. How it fits (know this picture)
```
load → vLLM/router emit metrics → Prometheus → KEDA polls → sets replicas on the Deployment (0↔2)
```
- **KEDA = HPA + scale-to-zero + real metrics.** Vanilla HPA scales on CPU/mem (useless for GPU
  serving) and can't go below 1. KEDA scales on any metric and to zero.
- A `ScaledObject` (KEDA CRD) points at the Deployment + triggers; KEDA **creates a standard HPA
  under the hood** for 1↔N and handles 0↔1 itself.
- KEDA is **runtime autoscaling**, *not* a deploy tool — orthogonal to ArgoCD/GitOps (that's #5/#7).

## 3. THE headline — why two triggers (the design insight)
| Trigger | Metric | Role |
|---|---|---|
| Router incoming **rate** | `vllm:num_incoming_requests_total{model="…1.5B…"}` | scraped from the **router** → **persists at 0 replicas** → wakes the engine **0→1** |
| Engine **queue depth** | `vllm:num_requests_waiting{model_name="…1.5B…"}` | classic backpressure → scale-**out** 1→2; only exists at ≥1 replica |

> "A queue-depth-only autoscaler can never wake from zero — the engine's metrics disappear with
> its pod. So I trigger reactivation off a **router** metric that survives at 0 replicas, and use
> queue depth for scale-out. KEDA scales on whichever asks for more."

## 4. Test result / impression
Full hands-off loop **0 → 2 → 0**. Activation fired off the **router rate** trigger (`s0-prometheus`).
Scale-out to 2 was driven by **request rate** (HPA `3867m/2` → 3.87 req/s vs 2/replica); **queue depth
stayed 0** — two replicas absorbed the load with no backlog (healthy). At 0 replicas the HPA shows
`<unknown>` targets — expected, because engine metrics vanish at 0 (the reason reactivation keys off
the router). The brief `0/2` is the **cold-start** window.

## 5. Key concepts (new in this project)
- **ScaledObject** (KEDA CRD) → spawns a managed **HPA**; `minReplicaCount: 0` = scale-to-zero.
- **`threshold`** = target metric value **per replica** (HPA divides total by it); **`activationThreshold`**
  = the 0→1 wake level (only usable on a trigger whose metric exists at 0).
- **`cooldownPeriod`** = idle time before scaling to 0; **`pollingInterval`** = metric check frequency.
- **Cold-start tradeoff:** first request after idle may 5xx while the pod boots → keep `min=1` for
  latency-critical models, or use the **KEDA HTTP add-on** (request-holding proxy) for seamless 0→1.
- **Node autoscaling:** scaling past on-hand GPUs needs Cluster Autoscaler/Karpenter; here `max=2`
  is capped to free GPUs (I parked the 7b engine to free one).

## 6. Important commands used
```bash
# KEDA install (one-time)
helm repo add kedacore https://kedacore.github.io/charts && helm repo update
helm install keda kedacore/keda --namespace keda --create-namespace

# deploy
kubectl scale deploy/vllm-qwen-7b-awq-deployment-vllm --replicas=0   # park 7b -> free a GPU
kubectl apply -f keda-scaledobject.yaml                              # create the autoscaler

# inspect / verify
kubectl get scaledobject,hpa                                        # KEDA object + generated HPA
kubectl get deploy vllm-qwen-1p5b-deployment-vllm                   # live replica count (0/0 ↔ 2/2)
kubectl describe scaledobject vllm-qwen-1p5b | sed -n '/Events/,$p' # scale up/down events
kubectl get hpa keda-hpa-vllm-qwen-1p5b -o wide                    # metric value vs target

# drive load (local script — repo is self-contained)
DURATION=180 RPS=8 MODEL="Qwen/Qwen2.5-1.5B-Instruct" bash scripts/generate-load.sh

# teardown
kubectl delete -f keda-scaledobject.yaml
kubectl scale deploy/vllm-qwen-7b-awq-deployment-vllm --replicas=1   # restore 7b
```

## 7. If asked "what would you do for production?"
`min=1` for latency-critical models (or KEDA HTTP add-on for seamless 0→1) · pair with Cluster
Autoscaler/Karpenter for GPU-node elasticity · scale on a blended signal (rate + queue + GPU util)
· alert on sustained `maxReplicas` saturation · drive the manifests via GitOps (ArgoCD) once #5/#7 land.
