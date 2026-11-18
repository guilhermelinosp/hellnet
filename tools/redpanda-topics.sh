#!/usr/bin/env bash
# Topicos e validacao de schema do Redpanda (idempotente; so cria/ajusta o que falta).
#   tools/redpanda-topics.sh
#
# Topico = br.com.hellnet.<subject>, para cada subject `fast.*` VIVO do Schema Registry. Os schemas (subjects, namespace
# Avro) se chamam fast.<dominio>.<evento>.v1, sem br.com.hellnet. e sem -value. Os schemas sao restaurados antes deste
# script (tools/redpanda-schemas-restore.sh) ou registrados pelo CI do hellnet-schemas; este script nao cria schemas.
#
# Validacao no broker: RecordNameStrategy. Topicos .dlq ficam FORA da validacao: guardam justamente as mensagens que falharam.
#
# Falhas sao fatais e nao silenciosas:
#   - exige o usuario admin autenticado (rpk usa RPK_USER/RPK_PASS do pod): roda DEPOIS de tools/redpanda-acl.sh;
#   - exige ao menos um subject fast.* vivo: lista vazia significa problema, nao sucesso;
#   - no fim, confere que cada topico de schema tem redpanda.value.schema.id.validation=true.
set -euo pipefail
POD="${POD:-redpanda-0}"
CTX="${KUBE_CONTEXT:-admin@hellnet}"
NS="${NS:-tools}"
die() { echo "ERRO: $*" >&2; exit 1; }
rp() { kubectl --context "$CTX" -n "$NS" exec "$POD" -c redpanda -- "$@"; }

subjects=$(rp curl -sf -m 10 http://localhost:8081/subjects) || die "registry inacessivel (curl falhou)"
schema_topics=$(printf '%s' "$subjects" | python3 -c '
import json, sys
subs = json.load(sys.stdin)
fast = [s for s in subs if s.startswith("fast.")]
if not fast: sys.exit("nenhum subject fast.* vivo no registry")
print("\n".join("br.com.hellnet." + s for s in fast))') || die "nenhum subject fast.* vivo: rode tools/redpanda-schemas-restore.sh antes"

existing=$(rp rpk topic list) || die "rpk topic list falhou (admin autenticado? rode tools/redpanda-acl.sh antes)"
existing_names=$(printf '%s\n' "$existing" | awk 'NR>1{print $1}')

while IFS= read -r topic; do
  [ -n "$topic" ] || continue
  if printf '%s\n' "$existing_names" | grep -qxF "$topic"; then echo "ja existe: $topic"; continue; fi
  rp rpk topic create "$topic" -p 1 -r 1 >/dev/null || die "falha ao criar $topic"
  echo "criado: $topic"
done <<< "$schema_topics"

# DLQ dos topicos com consumidor: a ACL de escrita e literal no .dlq; sem validacao de schema.
for topic in br.com.hellnet.fast.order.requested.v1 br.com.hellnet.fast.order.accepted.v1; do
  if ! printf '%s\n' "$existing_names" | grep -qxF "$topic.dlq"; then
    rp rpk topic create "$topic.dlq" -p 1 -r 1 >/dev/null || die "falha ao criar $topic.dlq"
    echo "criado: $topic.dlq"
  fi
done

rp rpk cluster config set enable_schema_id_validation redpanda >/dev/null || die "falha ao ligar enable_schema_id_validation"
while IFS= read -r topic; do
  [ -n "$topic" ] || continue
  rp rpk topic alter-config "$topic" --set redpanda.value.schema.id.validation=true \
    --set redpanda.value.subject.name.strategy=RecordNameStrategy >/dev/null || die "falha ao ligar validacao em $topic"
  echo "validacao ligada: $topic"
done <<< "$schema_topics"

# Verificacao final: todos os topicos de schema com validacao ligada; nenhum dlq com validacao
while IFS= read -r topic; do
  [ -n "$topic" ] || continue
  v=$(rp rpk topic describe "$topic" -c | awk '$1=="redpanda.value.schema.id.validation"{print $2}') || die "describe falhou em $topic"
  [ "$v" = true ] || die "$topic sem validacao ligada (valor: ${v:-ausente})"
done <<< "$schema_topics"
echo "verificacao OK: $(printf '%s\n' "$schema_topics" | grep -c .) topicos com validacao ligada"
