#!/usr/bin/env bash
# Teste de fumaca do fast no cluster: prova o fluxo completo
#   API -> Postgres (outbox) -> listeners -> Redpanda -> sockets
# e o cache (Redis) na leitura de pedidos.
#   deploy/smoke-test.sh
# Os fasts nao tem HTTPRoute (nao ficam expostos no Gateway): o teste usa kubectl port-forward. Se
# API_URL nao responder, o proprio script abre o port-forward do fast-platform e o encerra ao sair.
# Variaveis: API_URL (padrao http://127.0.0.1:18080), API_PORT (padrao 18080), NS (padrao fast),
# WAIT (padrao 20, segundos de espera por evento).
set -uo pipefail

NS="${NS:-fast}"
API_PORT="${API_PORT:-18080}"
API_URL="${API_URL:-http://127.0.0.1:${API_PORT}}"
WAIT="${WAIT:-20}"
TOPIC_REQ="br.com.hellnet.fast.order.requested.v1"
TOPIC_ACC="br.com.hellnet.fast.order.accepted.v1"

FALHAS=0
ok()   { printf 'ok    %s\n' "$1"; }
falha(){ printf 'FALHA %s\n' "$1"; FALHAS=$((FALHAS+1)); }
check(){ # descricao esperado obtido
  if [ "$2" = "$3" ]; then ok "$1 -> $3"; else falha "$1 -> $3 (esperado $2)"; fi
}
http()  { curl -s -m 15 "$@"; }
PF_PID=""
trap '[ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null' EXIT
ensure_forward() { # abre o port-forward do fast-platform quando nada responde em API_URL
  [ "$(curl -s -o /dev/null -m 3 -w '%{http_code}' "${API_URL}/live")" = 200 ] && return 0
  kubectl -n "$NS" port-forward svc/fast-platform "${API_PORT}:80" >/dev/null 2>&1 &
  PF_PID=$!
  for _ in $(seq 1 15); do
    [ "$(curl -s -o /dev/null -m 2 -w '%{http_code}' "${API_URL}/live")" = 200 ] && return 0; sleep 1
  done
  return 1
}
code()  { http -o /dev/null -w '%{http_code}' "$@"; }
hwm()   { kubectl exec -n tools redpanda-0 -c redpanda -- rpk topic describe "$1" -p 2>/dev/null | awk 'NR==2{print $NF}'; }
espera_hwm() { # topico minimo
  local i; for i in $(seq 1 "$WAIT"); do
    [ "$(hwm "$1")" -ge "$2" ] 2>/dev/null && return 0; sleep 1
  done; return 1
}

echo "== 1. Deployments"
for d in fast-platform fast-listeners fast-sockets; do
  if kubectl rollout status "deploy/$d" -n "$NS" --timeout=120s >/dev/null 2>&1; then ok "$d disponivel"; else falha "$d nao ficou disponivel"; fi
done

echo "== 2. Probes pelo port-forward (${API_URL})"
ensure_forward || falha "sem acesso ao fast-platform em ${API_URL}"
check "GET /live"  200 "$(code "${API_URL}/live")"
check "GET /ready" 200 "$(code "${API_URL}/ready")"

echo "== 3. Fluxo do pedido"
RIDER="$(python3 -c 'import uuid;print(uuid.uuid4())')"
DRIVER="$(python3 -c 'import uuid;print(uuid.uuid4())')"
ORDER="$(python3 -c 'import uuid;print(uuid.uuid4())')"
REQ0="$(hwm "$TOPIC_REQ")"; ACC0="$(hwm "$TOPIC_ACC")"
BODY="{\"id\":\"${ORDER}\",\"pickup_latitude\":-23.55,\"pickup_longitude\":-46.63,\"destination_latitude\":-23.56,\"destination_longitude\":-46.65}"

check "POST /orders" 201 "$(code -X POST -H 'Content-Type: application/json' -H "rider_id: ${RIDER}" -d "$BODY" "${API_URL}/api/v1/orders")"
check "POST /orders (mesmo id) e conflito" 409 "$(code -X POST -H 'Content-Type: application/json' -H "rider_id: ${RIDER}" -d "$BODY" "${API_URL}/api/v1/orders")"
STATUS="$(http -H "rider_id: ${RIDER}" "${API_URL}/api/v1/orders/${ORDER}" | python3 -c 'import sys,json; print(json.load(sys.stdin).get("status",""))' 2>/dev/null)"
check "GET /orders/:id (status, 1a leitura = miss)" requested "$STATUS"
check "GET /orders/:id (2a leitura = hit do cache)" 200 "$(code -H "rider_id: ${RIDER}" "${API_URL}/api/v1/orders/${ORDER}")"
check "GET /orders/:id de OUTRO passageiro" 404 "$(code -H "rider_id: $(python3 -c 'import uuid;print(uuid.uuid4())')" "${API_URL}/api/v1/orders/${ORDER}")"
if espera_hwm "$TOPIC_REQ" $((REQ0+1)); then ok "evento order.requested chegou ao Redpanda (listeners publicou)"; else falha "order.requested nao chegou ao Redpanda em ${WAIT}s"; fi

check "POST /accept" 201 "$(code -X POST -H "driver_id: ${DRIVER}" "${API_URL}/api/v1/orders/${ORDER}/accept")"
check "POST /accept de novo e conflito" 409 "$(code -X POST -H "driver_id: ${DRIVER}" "${API_URL}/api/v1/orders/${ORDER}/accept")"
if espera_hwm "$TOPIC_ACC" $((ACC0+1)); then ok "evento order.accepted chegou ao Redpanda"; else falha "order.accepted nao chegou ao Redpanda em ${WAIT}s"; fi

echo "== 4. Consumers (sockets)"
for t in "$TOPIC_REQ" "$TOPIC_ACC"; do
  LAG=""
  for i in $(seq 1 "$WAIT"); do
    LAG="$(kubectl exec -n tools redpanda-0 -c redpanda -- rpk group describe "$t" 2>/dev/null | awk '/TOTAL-LAG/{print $2}')"
    [ "$LAG" = "0" ] && break; sleep 1
  done
  check "lag do grupo ${t##*.fast.}" 0 "${LAG:-?}"
done

echo "== 5. Sem erros nos logs dos pods"
for d in fast-platform fast-listeners fast-sockets; do
  N="$(kubectl logs -n "$NS" "deploy/$d" --tail=300 2>/dev/null | grep -ciE '"level":"(error|fatal)"|panic')"
  check "erros em $d" 0 "$N"
done

echo
if [ "$FALHAS" -eq 0 ]; then echo "TUDO OK: o fast esta no ar no cluster e o fluxo completo funciona."; else echo "$FALHAS verificacao(oes) falharam."; fi
exit "$FALHAS"
