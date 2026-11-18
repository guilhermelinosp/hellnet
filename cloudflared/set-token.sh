#!/usr/bin/env bash
# Grava o token do tunel `webhook` no Secret cloudflared-token, lendo da area de transferencia.
#   1) No painel: Zero Trust > Networks > Tunnels > webhook > Configure > conector: copie o comando
#      de instalacao (ou so o token).
#   2) Rode: ~/.talos/cluster/cloudflared/set-token.sh
#
# O script extrai o token (eyJ...) mesmo que voce copie o comando inteiro, VALIDA que ele pertence a sua
# conta (e ao tunel, se EXPECT_TUNEL_ID estiver definido) e so entao grava. O token nunca e impresso.
# Teste/automacao: TOKEN_SOURCE='cat arquivo' ./set-token.sh
set -euo pipefail

# Tunel `webhook` ATUAL (recriado em 2026-10-01; o anterior foi apagado). O script recusa tokens de
# outro tunel. Para outro ID: EXPECT_TUNEL_ID=<id> ./set-token.sh (ou EXPECT_TUNEL_ID= para so validar a conta).
TUNEL_ID="${EXPECT_TUNEL_ID-ba05ac93-8feb-4687-baba-b652868c0641}"
CONTA_ID="72847a4eb0bf8d96a999fa423fe96768"
NS="cloudflared"
SOURCE="${TOKEN_SOURCE:-pbpaste}"

TOKEN="$(eval "$SOURCE" | grep -oE 'eyJ[A-Za-z0-9+/_=-]{40,}' | head -1 | tr -d '\n' || true)"
if [ -z "$TOKEN" ]; then
  echo "ERRO: nao achei um token (eyJ...) na area de transferencia. Copie o comando de instalacao do conector no painel e rode de novo." >&2
  exit 1
fi

TOKEN="$TOKEN" TUNEL_ID="$TUNEL_ID" CONTA_ID="$CONTA_ID" python3 - <<'EOF'
import base64, json, os, sys
t = os.environ["TOKEN"]
try:
    d = json.loads(base64.b64decode(t + "=" * (-len(t) % 4)))
except Exception:
    sys.exit("ERRO: o texto parece um token mas nao decodifica como JSON.")
faltam = [k for k in ("a", "t", "s") if not d.get(k)]
if faltam:
    sys.exit(f"ERRO: token sem os campos {faltam}.")
if os.environ["TUNEL_ID"] and d["t"] != os.environ["TUNEL_ID"]:
    sys.exit("ERRO: este token e de OUTRO tunel (nao o esperado).")
if d["a"] != os.environ["CONTA_ID"]:
    sys.exit("ERRO: este token e de OUTRA conta Cloudflare.")
print("token valido: conta guilhermelinosp; id do tunel no token =", d["t"])
EOF

kubectl create secret generic cloudflared-token -n "$NS" --from-file=token=<(printf '%s' "$TOKEN") \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
echo "Secret cloudflared-token gravado em $NS."
kubectl rollout restart deploy/cloudflared -n "$NS"
kubectl rollout status deploy/cloudflared -n "$NS" --timeout=120s
