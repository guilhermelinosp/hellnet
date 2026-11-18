#!/bin/sh
# Bootstrap idempotente da autenticacao do Cassandra (executado dentro do pod cassandra-0).
# - Cria o superusuario $CQL_USER (Secret cassandra-auth) com a senha do Secret.
# - Troca a senha do role padrao `cassandra` por uma aleatoria que nao e guardada em lugar nenhum.
# Nenhum valor de senha e impresso.
set -eu

# Espera o CQL aceitar conexoes (a porta abre antes do bootstrap terminar).
i=0
until cqlsh -u cassandra -p cassandra -e "SELECT now() FROM system.local;" >/dev/null 2>&1 \
   || cqlsh -u "$CQL_USER" -p "$CQL_PASSWORD" -e "SELECT now() FROM system.local;" >/dev/null 2>&1; do
  i=$((i + 1))
  if [ "$i" -gt 60 ]; then
    echo "bootstrap: CQL nao respondeu em 5 min" >&2
    exit 1
  fi
  sleep 5
done

# Garante que a autenticacao esta de fato ativa: credencial invalida nao pode entrar.
if cqlsh -u bogus_user_check -p bogus_pass_check -e "SELECT now() FROM system.local;" >/dev/null 2>&1; then
  echo "bootstrap: FALHA - login com credencial invalida foi aceito; autenticacao NAO esta ativa" >&2
  exit 1
fi

if cqlsh -u "$CQL_USER" -p "$CQL_PASSWORD" -e "SELECT now() FROM system.local;" >/dev/null 2>&1; then
  echo "bootstrap: superusuario $CQL_USER ja funciona; nada a fazer"
  exit 0
fi

ROTATED=$(head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 32)
cqlsh -u cassandra -p cassandra -e "CREATE ROLE IF NOT EXISTS \"$CQL_USER\" WITH PASSWORD = '$CQL_PASSWORD' AND SUPERUSER = true AND LOGIN = true; ALTER ROLE cassandra WITH PASSWORD = '$ROTATED';"
cqlsh -u "$CQL_USER" -p "$CQL_PASSWORD" -e "SELECT role FROM system_auth.roles LIMIT 1;" >/dev/null
echo "bootstrap: superusuario $CQL_USER criado e validado; senha do role cassandra rotacionada"
