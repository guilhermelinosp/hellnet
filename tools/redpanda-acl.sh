#!/usr/bin/env bash
# Usuarios SASL (SCRAM-SHA-256) e ACLs do Redpanda (idempotente). Nenhuma senha e impressa nem vai para o git:
# cada senha e gerada na criacao do usuario e gravada direto num Secret; usuario que ja existe nao e alterado.
#   tools/redpanda-acl.sh
#
# Usuarios e Secrets:
#   admin           superuser (cluster config `superusers`)  -> Secret redpanda-admin (ns tools): username, password
#   fast-listeners  produz requested/accepted, le requested (grupo fast-matching) -> Secret fast-kafka-listeners (ns fast)
#   fast-sockets    le requested/accepted                                           -> Secret fast-kafka-sockets (ns fast)
# Os Secrets dos servicos tem KAFKA_SASL_USERNAME e KAFKA_SASL_PASSWORD (consumidos por envFrom/secretKeyRef).
# Os consumidores publicam mensagens com falha em <topico>.dlq (hellnet-lib-kafka): ACL literal so nesses topicos.
set -euo pipefail
CTX="${KUBE_CONTEXT:-admin@hellnet}"
K="kubectl --context $CTX"
P=br.com.hellnet.fast.order
RP() { $K -n tools exec -i redpanda-0 -c redpanda -- "$@"; }

user_exists() { RP rpk security user list 2>/dev/null | awk 'NR>1{print $1}' | grep -qx "$1"; }

# ensure_user <usuario> <namespace-do-secret> <secret> <chave-usuario> <chave-senha>
ensure_user() {
  local user=$1 ns=$2 secret=$3 kuser=$4 kpass=$5
  if user_exists "$user"; then
    echo "usuario ja existe: $user"
    # Senha nao e recuperavel de um usuario existente: sem o Secret, o servico nao consegue autenticar.
    $K -n "$ns" get secret "$secret" >/dev/null 2>&1 || echo "ATENCAO: $user existe mas o Secret $ns/$secret nao existe (rotacionar a senha de $user)"
    return 0
  fi
  # Reaproveita a senha ja gravada no Secret: o pod do Redpanda le RPK_USER/RPK_PASS dele no start,
  # e gerar outra senha aqui quebra a autenticacao do passo de ACL num cluster recem-criado.
  local pass; pass="$($K -n "$ns" get secret "$secret" -o jsonpath="{.data.$kpass}" 2>/dev/null | base64 -d 2>/dev/null || true)"
  if [ -z "$pass" ]; then pass="$(python3 -c 'import secrets,string;print("".join(secrets.choice(string.ascii_letters+string.digits) for _ in range(32)))')"; fi
  printf '%s' "$pass" | RP sh -c 'rpk security user create "$0" -p "$(cat)" --mechanism SCRAM-SHA-256 >/dev/null' "$user"
  $K get namespace "$ns" >/dev/null 2>&1 || $K create namespace "$ns" >/dev/null
  $K -n "$ns" create secret generic "$secret" --from-literal="$kuser=$user" --from-literal="$kpass=$pass" \
    --dry-run=client -o yaml | $K apply -f - >/dev/null
  echo "usuario criado: $user (Secret $ns/$secret)"
}

ensure_user admin          tools redpanda-admin        username          password
ensure_user fast-listeners fast  fast-kafka-listeners  KAFKA_SASL_USERNAME KAFKA_SASL_PASSWORD
ensure_user fast-sockets   fast  fast-kafka-sockets    KAFKA_SASL_USERNAME KAFKA_SASL_PASSWORD

RP rpk cluster config set superusers '["admin"]' >/dev/null && echo "superusers = [admin]"
# Mesmo valor da producao (idempotente la). Com volume de 10 GiB, o padrao de 5 GiB degrada o broker a partir de 50% de uso.
RP rpk cluster config set storage_min_free_bytes 10485760 >/dev/null && echo "storage_min_free_bytes = 10485760"

acl() { RP rpk security acl create "$@" >/dev/null; }   # idempotente: ACL igual ja existente e aceita
# fast-listeners: produtor dos dois eventos + consumidor do requested (matching) + DLQ do que consome
acl --allow-principal User:fast-listeners --operation write,read,describe --topic "$P.requested.v1" --topic "$P.accepted.v1"
acl --allow-principal User:fast-listeners --operation write,describe,create --topic "$P.requested.v1.dlq"
acl --allow-principal User:fast-listeners --operation read,describe --group fast-matching
# fast-sockets: consumidor dos dois eventos (grupos com o nome do topico) + DLQ
acl --allow-principal User:fast-sockets --operation read,describe --topic "$P.requested.v1" --topic "$P.accepted.v1"
acl --allow-principal User:fast-sockets --operation read,describe --group "$P.requested.v1" --group "$P.accepted.v1"
acl --allow-principal User:fast-sockets --operation write,describe,create --topic "$P.requested.v1.dlq" --topic "$P.accepted.v1.dlq"
# Ativar a autorizacao so depois das ACLs: antes disso os usuarios fast-* ficariam sem permissao.
# Sem isto as ACLs nao sao aplicadas (qualquer usuario autenticado acessa tudo). Producao: true.
RP rpk cluster config set kafka_enable_authorization true >/dev/null && echo "kafka_enable_authorization = true"
# Modo enxuto (homelab de estudos): desliga o balanceamento contínuo (Enterprise), sem efeito num no so.
# A validacao de schema (enable_schema_id_validation) FICA ligada: os topicos br.com.hellnet.fast.* dependem dela.
# Opt-in: so roda com REDPANDA_LEAN=1, para nao mudar configuracao de producao por acidente.
if [ "${REDPANDA_LEAN:-0}" = 1 ]; then
  RP rpk cluster config set partition_autobalancing_mode node_add >/dev/null && echo "partition_autobalancing_mode = node_add (lean)"
  RP rpk cluster config set core_balancing_continuous false >/dev/null && echo "core_balancing_continuous = false (lean)"
fi
echo "ACLs aplicadas:"; RP rpk security acl list 2>/dev/null | awk 'NR>1{print "  "$1, $4, $6, $8}' | sort -u | head -30
