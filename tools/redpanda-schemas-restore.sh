#!/usr/bin/env bash
# Restaura o Schema Registry do Redpanda a partir de um backup de tools/redpanda-schemas-backup.sh.
#
# Garantias:
#   - integridade: SHA-256 de todos os arquivos do backup (MANIFEST.sha256) e confere antes de qualquer escrita;
#   - so comeca com registry vazio (sem subjects); recusa caso contrario;
#   - modo IMPORT: cada versao e registrada com o ID e a versao originais, sem checagem de compatibilidade;
#   - qualquer resposta HTTP inesperada ou divergencia aborta. O registry FICA em IMPORT nesse caso (nunca
#     volta a aceitar escrita com restauracao parcial);
#   - o modo volta ao do backup (READWRITE) SO depois que a verificacao completa passou;
#   - verificacao: subjects vivos, versoes, configuracao global e por subject, e schema de cada ID vivo.
#
#   tools/redpanda-schemas-restore.sh <diretorio-do-backup>
set -euo pipefail
DIR="${1:?uso: $0 <diretorio-do-backup>}"
CTX="${KUBE_CONTEXT:-admin@hellnet}"
NS="${NS:-tools}"
POD="${POD:-redpanda-0}"
K="kubectl --context $CTX -n $NS"
REG="http://localhost:8081"
JSON='Content-Type: application/vnd.schemaregistry.v1+json'

IMPORT_ON=0
die() {
  echo "ERRO: $*" >&2
  if [ "$IMPORT_ON" = 1 ]; then
    echo "registry FICOU em modo IMPORT (restauracao parcial): NAO volte para READWRITE sem corrigir a causa" >&2
  fi
  exit 1
}

[ -f "$DIR/MANIFEST.sha256" ] || die "MANIFEST.sha256 ausente em $DIR (backup incompleto ou de versao antiga)"
(cd "$DIR" && shasum -a 256 -c MANIFEST.sha256 >/dev/null) || die "integridade do backup falhou (SHA-256 divergente)"
echo "integridade do backup OK"

# reg <metodo> <caminho> [corpo]  -> imprime o corpo; aborta se o HTTP nao for 2xx
reg() {
  local m=$1 p=$2 raw body code
  if [ $# -ge 3 ]; then
    raw=$(printf '%s' "$3" | $K exec -i "$POD" -c redpanda -- sh -c \
      "curl -s -m 15 -w '\n%{http_code}' -X $m -H '$JSON' --data-binary @- '$REG$p'") || die "exec falhou em $m $p"
  else
    raw=$($K exec "$POD" -c redpanda -- sh -c "curl -s -m 15 -w '\n%{http_code}' -X $m '$REG$p'") || die "exec falhou em $m $p"
  fi
  code=${raw##*$'\n'}; body=${raw%$'\n'*}
  case "$code" in 2*) printf '%s' "$body" ;; *) die "HTTP $code em $m $p: $(printf '%s' "$body" | head -c 200)" ;; esac
}

# 1) registry precisa estar vazio
existing=$(reg GET /subjects)
[ "$(python3 -c 'import json,sys; print(len(json.loads(sys.argv[1])))' "$existing")" = 0 ] \
  || die "registry nao esta vazio (subjects existentes): restauracao recusada para nao misturar estados"

# 2) IMPORT, so depois das checagens
reg PUT "/mode?force=true" '{"mode":"IMPORT"}' >/dev/null
IMPORT_ON=1

live=$(python3 -c 'import json,sys; print("\n".join(json.load(open(sys.argv[1]))))' "$DIR/subjects-live.json")

# 3) versoes em ordem, com ID e numero originais; cada resposta e conferida
for s in $live; do
  for f in $(ls "$DIR/subjects/$s"/v[0-9]*.json | grep -vE 'referencedby' | sort -t v -k2 -n); do
    payload=$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
out = {"schema": d["schema"], "id": d["id"], "version": d["version"]}
if d.get("schemaType") not in (None, "AVRO"):
    out["schemaType"] = d["schemaType"]
print(json.dumps(out))' "$f")
    want_id=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["id"])' "$f")
    want_v=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$f")
    resp=$(reg POST "/subjects/$s/versions" "$payload")
    got=$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(d.get("id"), d.get("version"))' "$resp") \
      || die "resposta invalida ao registrar $s"
    [ "$got" = "$want_id $want_v" ] || die "$s: esperado id/versao $want_id/$want_v, veio $got"
    echo "ok: $s v$want_v id=$want_id"
  done
  level=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("compatibilityLevel",""))' "$DIR/subjects/$s/config.json")
  if [ -n "$level" ]; then reg PUT "/config/$s" "{\"compatibility\":\"$level\"}" >/dev/null; fi
done

glob=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["compatibilityLevel"])' "$DIR/config-global.json")
reg PUT "/config" "{\"compatibility\":\"$glob\"}" >/dev/null
mode=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["mode"])' "$DIR/mode.json")

# 4) verificacao completa (ainda em IMPORT)
want_list=$(python3 -c 'import json,sys; print(sorted(json.load(open(sys.argv[1]))))' "$DIR/subjects-live.json")
got_list=$(reg GET /subjects | python3 -c 'import json,sys; print(sorted(json.load(sys.stdin)))')
[ "$want_list" = "$got_list" ] || die "lista de subjects vivos diverge do backup"
for s in $live; do
  want=$(python3 -c 'import json,sys; print(sorted(json.load(open(sys.argv[1]))))' "$DIR/subjects/$s/versions.json")
  got=$(reg GET "/subjects/$s/versions" | python3 -c 'import json,sys; print(sorted(json.load(sys.stdin)))')
  [ "$want" = "$got" ] || die "versoes de $s divergem: backup=$want restaurado=$got"
  level=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("compatibilityLevel",""))' "$DIR/subjects/$s/config.json")
  if [ -n "$level" ]; then
    gl=$(reg GET "/config/$s?defaultToGlobal=false" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("compatibilityLevel",""))')
    [ "$gl" = "$level" ] || die "config de $s diverge: backup=$level restaurado=$gl"
  fi
done
gl=$(reg GET /config | python3 -c 'import json,sys; print(json.load(sys.stdin)["compatibilityLevel"])')
[ "$gl" = "$glob" ] || die "config global diverge: backup=$glob restaurado=$gl"
for f in "$DIR"/ids/*.json; do
  case "$f" in *.subjects.json) continue;; esac
  i=$(basename "$f" .json)
  # so IDs de subjects vivos (IDs de soft-deleted nao sao restaurados)
  python3 -c '
import json,sys
live=set(sys.argv[2].split())
sys.exit(0 if any(s in live for s in json.load(open(sys.argv[1]))) else 1)' "$DIR/ids/$i.subjects.json" "$live" || continue
  want=$(python3 -c 'import json,sys; print(json.dumps(json.loads(json.load(open(sys.argv[1]))["schema"]), sort_keys=True))' "$f")
  got=$(reg GET "/schemas/ids/$i" | python3 -c 'import json,sys; print(json.dumps(json.loads(json.load(sys.stdin)["schema"]), sort_keys=True))')
  [ "$want" = "$got" ] || die "schema do ID $i diverge do backup"
done

# 5) so agora volta ao modo original
reg PUT "/mode?force=true" "{\"mode\":\"$mode\"}" >/dev/null
IMPORT_ON=0
final=$(reg GET /mode | python3 -c 'import json,sys; print(json.load(sys.stdin)["mode"])')
[ "$final" = "$mode" ] || die "modo final $final, esperado $mode"
echo "restauracao concluida e verificada: subjects vivos, versoes, IDs, configs e modo=$mode"
