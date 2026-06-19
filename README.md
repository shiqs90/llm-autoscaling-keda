# Project — Event-Driven Autoscaling (KEDA) with Scale-to-Zero

Autoscale a vLLM engine on **inference demand** — scale **out** under load and scale in **to zero** when idle —
using **KEDA** reading the Prometheus metrics from the observability project. Built on the same
`vllm-serving-eks` cluster.

**Checkpoint:** the `qwen-1p5b` engine scales **0 → 1 → 2 → … → 0** driven by request rate +
queue depth, with no manual `kubectl scale`.

## Hardware
Reuses the 2× **g6.xlarge** (NVIDIA L4) GPU nodes. Scale-to-zero needs no extra GPU; scale-out to
2 replicas uses the GPU freed by parking the 7b engine.

## Why two triggers
| Trigger | Metric | Role |
|---|---|---|
| Router incoming rate | `vllm:num_incoming_requests_total{model="…1.5B…"}` | scraped from the **router** → **persists at 0 replicas**, so it wakes the engine **0→1** and tracks demand |
| Engine queue depth | `vllm:num_requests_waiting{model_name="…1.5B…"}` | the classic backpressure signal; drives **scale-out 1→2**. Only exists at ≥1 replica |

The engine's own metrics vanish when its pod is gone, so a queue-depth-only scaler could never
reactivate from 0 — the router rate solves that. KEDA scales on the **max** the two ask for.

## Deploy
```bash
# 1. Install KEDA (one-time)
helm repo add kedacore https://kedacore.github.io/charts && helm repo update
helm install keda kedacore/keda --namespace keda --create-namespace

# 2. Free a GPU for the 2nd replica: park the 7b engine (captured already in Project 2)
kubectl scale deploy/vllm-qwen-7b-awq-deployment-vllm --replicas=0

# 3. Apply the autoscaler
kubectl apply -f keda-scaledobject.yaml

# 4. KEDA creates an HPA under the hood — confirm both exist
kubectl get scaledobject,hpa
```

## Demo / verify (watch it scale)
```bash
# terminal 1 — watch replicas + the HPA's view of the metrics live
kubectl get pods -l app.kubernetes.io/name=vllm-qwen-1p5b -w     # or: watch kubectl get deploy vllm-qwen-1p5b-deployment-vllm

# Idle ~2 min: replicas should drop to 0 (scale-to-zero). Then drive load (script is local to this repo):
DURATION=180 RPS=8 MODEL="Qwen/Qwen2.5-1.5B-Instruct" \
  bash scripts/generate-load.sh
# Expect: 0 -> 1 (router rate wakes it) -> 2 (queue depth builds) ; then back to 0 after cooldown.

# See KEDA's scaling decisions:
kubectl describe scaledobject vllm-qwen-1p5b | sed -n '/Events/,$p'
kubectl get hpa keda-hpa-vllm-qwen-1p5b -o wide
```

## Testing

**Under load** — engine activated from 0 and scaled out to 2:
```
$ kubectl get deploy
vllm-qwen-1p5b-deployment-vllm   0/2   2   0    # 2 desired (pods still booting = cold start)
vllm-qwen-7b-awq-deployment-vllm 0/0   0   0    # parked to free a GPU

$ kubectl describe scaledobject vllm-qwen-1p5b | sed -n '/Events/,$p'
Normal  KEDAScaleTargetActivated  72s  keda-operator  Scaled ... from 0 to 1, triggered by s0-prometheus

$ kubectl get hpa keda-hpa-vllm-qwen-1p5b -o wide
TARGETS                    MINPODS  MAXPODS  REPLICAS
3867m/2 (avg), 0/3 (avg)   1        2        2
#  ^ router rate 3.87 req/s vs 2/replica target -> 2 pods;  queue depth 0/3 (no backlog)
```

**After load subsided** — scaled back to zero:
```
$ kubectl describe scaledobject vllm-qwen-1p5b | sed -n '/Events/,$p'
Normal  KEDAScaleTargetActivated    6m59s  keda-operator  Scaled ... from 0 to 1, triggered by s0-prometheus
Normal  KEDAScaleTargetDeactivated  104s   keda-operator  Deactivated ... from 1 to 0

$ kubectl get hpa keda-hpa-vllm-qwen-1p5b -o wide
TARGETS                                MINPODS  MAXPODS  REPLICAS
<unknown>/2 (avg), <unknown>/3 (avg)   1        2        0
#  ^ <unknown> is expected: engine metrics vanish at 0 replicas (why reactivation uses the router metric)

$ kubectl get deploy
vllm-qwen-1p5b-deployment-vllm   0/0   0   0    # scaled to zero — GPU freed
```

**Impression:** full hands-off loop (**0 → 2 → 0**, no manual scaling). Activation fired off the
**router rate** trigger (`s0-prometheus`) — the metric that survives at 0 replicas. Scale-out to 2
was driven by request rate (3.87 vs 2/replica); **queue depth stayed 0**, i.e. two replicas absorbed
the load with no backlog. The `<unknown>` targets and `0/2` cold-start window are both expected,
not faults.

## Summary of Important commands used
```bash
# --- KEDA install (one-time) ---
helm repo add kedacore https://kedacore.github.io/charts && helm repo update
helm install keda kedacore/keda --namespace keda --create-namespace

# --- deploy / free a GPU ---
kubectl scale deploy/vllm-qwen-7b-awq-deployment-vllm --replicas=0   # park 7b -> free a GPU
kubectl apply -f keda-scaledobject.yaml                              # create the autoscaler

# --- inspect ---
kubectl get scaledobject,hpa                                        # KEDA object + the HPA it created
kubectl get deploy vllm-qwen-1p5b-deployment-vllm                   # live replica count
kubectl describe scaledobject vllm-qwen-1p5b | sed -n '/Events/,$p' # KEDA's scale up/down events
kubectl get hpa keda-hpa-vllm-qwen-1p5b -o wide                     # current metric value vs target

# --- drive load (local script) ---
DURATION=180 RPS=8 MODEL="Qwen/Qwen2.5-1.5B-Instruct" bash scripts/generate-load.sh

# --- teardown ---
kubectl delete -f keda-scaledobject.yaml
kubectl scale deploy/vllm-qwen-7b-awq-deployment-vllm --replicas=1   # restore 7b
```

## Tuning notes
- `threshold` = target metric value **per replica** (HPA divides total by it). Lower = scales out
  sooner. `activationThreshold` = the 0→1 wake level (only on triggers that work at 0).
- `cooldownPeriod` = idle time before scaling to 0. `pollingInterval` = how often KEDA checks.
- **Scale-to-zero cold-start:** the first request(s) after idle hit the router while the engine is
  still starting and may 5xx/retry. Production options: keep `minReplicaCount: 1` for latency-
  critical models, or use the **KEDA HTTP add-on** (request-holding proxy) for seamless 0→1.
- **Node autoscaling:** scaling past the free GPUs needs Cluster Autoscaler/Karpenter to add a GPU
  node. Here `maxReplicaCount` is capped to on-hand GPUs.

## Teardown
```bash
kubectl delete -f keda-scaledobject.yaml
kubectl scale deploy/vllm-qwen-7b-awq-deployment-vllm --replicas=1   # restore the 7b engine
# helm uninstall keda -n keda   # if removing KEDA entirely
```
