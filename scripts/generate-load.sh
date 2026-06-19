#!/usr/bin/env bash
# Generate inference traffic through the router so the Grafana panels populate.
#
# Populates EVERY panel on the bundled vLLM dashboard + the custom GPU/cost dashboard:
#   - rate panels (QPS, Avg ITL, TTFT)            -> need *sustained* traffic across scrapes
#   - latency distribution / histogram buckets    -> need *varied* request sizes
#   - queue panels (num_requests running/waiting,  -> need *enough concurrency* to make the
#     swapped) + KV-cache usage %                     engine batch & queue
#   - token + cost panels (prompt/generation       -> need *some* recent traffic
#     tokens, cost/1M, prefix cache hit rate)
# So the default mode sends sustained, concurrent, mixed-size requests across both models.
# (Prometheus scrapes ~30s; dashboards default to a "last 15m" window, so a single quick
#  burst leaves the rate/queue panels blank — run this for >= ~90s.)
#
# Modes:
#   DURATION mode (default) — fire continuously for N seconds. Best for QPS/ITL/TTFT.
#   REQUESTS mode           — send a fixed count once. Best for a quick cost/KV-cache bump.
#
# Usage:
#   ./generate-load.sh                                  # sustained 120s across both models (default)
#   DURATION=180 ./generate-load.sh                     # sustained 180s
#   MODE=requests REQUESTS=40 CONCURRENT=true ./generate-load.sh   # one 40-request burst
#   MODEL="Qwen/Qwen2.5-1.5B-Instruct" ./generate-load.sh          # pin a single model
#
# Env vars: MODE(duration|requests) DURATION(s) REQUESTS MAX_TOKENS CONCURRENT(true|false)
#           MODEL("" = round-robin both) RPS(requests/sec target in duration mode) PORT
set -uo pipefail

MODE="${MODE:-duration}"
DURATION="${DURATION:-120}"
REQUESTS="${REQUESTS:-30}"
MAX_TOKENS="${MAX_TOKENS:-128}"
CONCURRENT="${CONCURRENT:-false}"
RPS="${RPS:-4}"                 # duration mode: requests launched per second (enough to queue)
MODEL="${MODEL:-}"             # empty => round-robin across MODELS below
PORT="${PORT:-30080}"
MODELS=("Qwen/Qwen2.5-7B-Instruct-AWQ" "Qwen/Qwen2.5-1.5B-Instruct")
# Mixed prompt lengths + output sizes so latency-distribution buckets and ITL spread out.
PROMPTS=("Hi" "Explain GPU scheduling in one paragraph" \
         "Write a detailed technical explanation of GPU memory management, KV-cache, and batching")
TOKEN_SIZES=(32 128 384)

PF_PID=""
cleanup() { [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null || true; }
trap cleanup EXIT

# --- open (or reuse) the router tunnel -------------------------------------------------
echo "==> Port-forward localhost:${PORT} -> router service (auto-cleaned on exit)"
echo "\$ kubectl port-forward svc/vllm-router-service ${PORT}:80"
kubectl port-forward svc/vllm-router-service "${PORT}:80" >/tmp/loadgen-pf.log 2>&1 &
PF_PID=$!
for i in $(seq 1 15); do
  curl -sf "http://localhost:${PORT}/v1/models" >/dev/null 2>&1 && break
  sleep 1
  [ "$i" = "15" ] && { echo "FAIL: router tunnel never came up. See /tmp/loadgen-pf.log"; exit 1; }
done

# fire one request in the background, with a varied prompt + output size so the
# histogram/distribution and token panels get a spread (not a single bucket).
fire() {
  local m="$1" idx="$2"
  local p="${PROMPTS[$(( idx % ${#PROMPTS[@]} ))]}"
  local t="${TOKEN_SIZES[$(( idx % ${#TOKEN_SIZES[@]} ))]}"
  [ "$MAX_TOKENS" != "128" ] && t="$MAX_TOKENS"   # honor explicit MAX_TOKENS override
  curl -s "http://localhost:${PORT}/v1/completions" -H "Content-Type: application/json" \
    -d "{\"model\":\"${m}\",\"prompt\":\"${p}\",\"max_tokens\":${t}}" >/dev/null &
}
# pick model: pinned MODEL, else round-robin
pick() { if [ -n "$MODEL" ]; then echo "$MODEL"; else echo "${MODELS[$(( $1 % ${#MODELS[@]} ))]}"; fi; }

if [ "$MODE" = "duration" ]; then
  echo "==> DURATION mode: ~${RPS} req/s for ${DURATION}s (keeps QPS/ITL/TTFT non-zero). max_tokens=${MAX_TOKENS}"
  echo "    Watch Grafana on a 'Last 15 minutes' window; rate panels fill in within ~1 scrape (30s)."
  END=$(( $(date +%s) + DURATION )); N=0
  while [ "$(date +%s)" -lt "$END" ]; do
    for r in $(seq 1 "$RPS"); do fire "$(pick "$N")" "$N"; N=$((N+1)); done
    sleep 1
  done
  wait
  echo "==> Done: launched ~${N} requests over ${DURATION}s."
else
  echo "==> REQUESTS mode: ${REQUESTS} requests, concurrent=${CONCURRENT}, max_tokens=${MAX_TOKENS}"
  for i in $(seq 1 "$REQUESTS"); do
    if [ "$CONCURRENT" = "true" ]; then fire "$(pick "$i")" "$i"; else
      curl -s "http://localhost:${PORT}/v1/completions" -H "Content-Type: application/json" \
        -d "{\"model\":\"$(pick "$i")\",\"prompt\":\"${PROMPT}\",\"max_tokens\":${MAX_TOKENS}}" >/dev/null
      echo "  req $i/${REQUESTS}"
    fi
  done
  wait
  echo "==> Done: ${REQUESTS} requests sent."
fi
