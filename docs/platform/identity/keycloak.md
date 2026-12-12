# Keycloak: IdP central do Hellnet

Keycloak 26.8.2 no namespace `identity`, instalado pelo Keycloak Operator 26.8.2 e entregue por GitOps (ArgoCD). Banco PostgreSQL dedicado (CloudNativePG). Um realm, `hellnet`, para o app Flutter, o painel web, a API Go e a administração.

Este documento separa o que foi **verificado** do que é **orientação ainda não testada**. Cada seção marca o que vale.

## 1. Arquitetura

```
 Flutter / web / admin                Go API
        |  OIDC (code + PKCE)            |  valida JWT (JWKS)
        v                                v
  auth.hellnet.com.br  ---- Cilium Gateway (TLS curinga, cert-manager)
        |   so /realms/hellnet, /resources, /robots.txt
        v
  Service keycloak-service:8080  ->  keycloak-0  --JDBC-->  keycloak-db-rw:5432 (CNPG, 1 instancia)
                                          |                       |
   keycloak.hellnet.com.br  (console)   |                       +-- CronJob pg_dump 02:30 -> PVC keycloak-db-dumps
        |                                 +-- :9000 /metrics, /health (Prometheus, probes)
        +-- PathPrefix / -> mesmo Service
```

- **Hostname publico de login** `auth.hellnet.com.br`: expoe apenas `/realms/hellnet`, `/realms/master`, `/resources` e `/robots.txt`. O `/admin` (console e Admin API) responde 404 nesse host (verificado). O `/realms/master` precisa estar aqui porque o console de administracao, servido em `keycloak.hellnet.com.br`, autentica contra o host de login (`authServerUrl`); sem isso a pagina do console fica em branco.
- **Hostname de administracao** `keycloak.hellnet.com.br`: console e Admin API. Separado de proposito, para que uma futura publicacao de `auth` na internet nao exponha o console.
- Os dois nomes resolvem para o VIP do Gateway, alcancavel so pela LAN e pelo Tailscale. **Nada esta na internet.** Publicar `auth` e uma decisao a tomar antes de uso real (ver secao 11).
- TLS termina no Gateway; o Keycloak fala HTTP interno com `proxy.headers: xforwarded`. O `issuer` dos tokens sai como `https://auth.hellnet.com.br/realms/hellnet` (verificado).

## 2. Componentes e versoes

| Item | Versao / valor | Onde |
| --- | --- | --- |
| Keycloak | 26.8.2 (`quay.io/keycloak/keycloak:26.8.2`) | `identity/keycloak.yml` |
| Keycloak Operator | 26.8.2, manifests upstream `keycloak/keycloak-k8s-resources` tag 26.8.2 | `argocd/applications/identity.yaml` (fonte 1) |
| PostgreSQL | 18, CNPG `Cluster keycloak-db`, 1 instancia, 2Gi Longhorn | `identity/postgres.yml` |
| Realm | `hellnet`, `KeycloakRealmImport` | `identity/realm-hellnet.yml` |
| Rotas | HTTPRoute `keycloak` e `keycloak-admin` | `identity/keycloak.yml` |
| Politicas de rede | CiliumNetworkPolicy `keycloak` e `keycloak-db` (so ingress) | `identity/keycloak.yml` |
| ArgoCD | Application `identity`, 2 fontes, `prune: false`, `selfHeal: true`, `ServerSideApply` | `argocd/applications/identity.yaml` |

A Application **nao e gerenciada pelo Argo**. Aplica-se com `make identity`.

Ordem de sincronizacao (sync-waves): namespace -2, CRDs e operador 0, PostgreSQL e politicas 1, dump 2, Keycloak 3, rotas 4, realm 5.

## 3. Endpoints

| Uso | URL |
| --- | --- |
| Discovery OIDC | `https://auth.hellnet.com.br/realms/hellnet/.well-known/openid-configuration` |
| JWKS | `https://auth.hellnet.com.br/realms/hellnet/protocol/openid-connect/certs` |
| Autorizacao | `.../protocol/openid-connect/auth` |
| Token | `.../protocol/openid-connect/token` |
| Logout | `.../protocol/openid-connect/logout` |
| Console admin | `https://keycloak.hellnet.com.br/admin/` |
| Metricas (interno) | `keycloak-metrics:9000/metrics`, `keycloak-db-metrics:9187/metrics` |

## 4. Realm `hellnet`

Politicas (verificadas no realm importado):

- `sslRequired: all`, auto-registro desligado.
- Access token 300 s; refresh com **rotacao** (`revokeRefreshToken: true`, `refreshTokenMaxReuse: 0`): reusar um refresh token antigo e recusado.
- Sessao: ociosa 30 min, maxima 10 h.
- Senha: 12+ caracteres, diferente do usuario e do e-mail, historico de 3.
- Protecao contra forca bruta ligada (5 falhas, esperas de 60 s a 900 s).
- Eventos e eventos de admin ligados, enviados ao log (`jboss-logging`).
- OTP (TOTP) **preparado, nao obrigatorio**.

Clientes:

| Cliente | Tipo | Fluxo | Observacao |
| --- | --- | --- | --- |
| `hellnet-mobile` | publico | code + PKCE S256 | direct grants desligado |
| `hellnet-web` | publico | code + PKCE S256 | direct grants desligado |
| `hellnet-admin` | confidencial | code + PKCE S256 | o segredo e gerado pelo Keycloak; nao esta no Git |
| `hellnet-api` | bearer-only | valida tokens | e a audiencia (`aud`) dos tokens dos outros clientes |

Os tres clientes de usuario carregam um mapper de audiencia que inclui `hellnet-api` no access token.

> **Redirect URIs sao suposicoes, a confirmar:** mobile `br.com.hellnet.app:/oauth2redirect`; web `https://app.hellnet.com.br/*`; admin `https://admin.hellnet.com.br/*`. Corrija no console (secao 8) quando os dominios e o esquema do app forem definidos.

## 5. Fluxos

**App Flutter e web (clientes publicos):** Authorization Code com PKCE S256. O app guarda tokens no armazenamento seguro do SO, usa o refresh token para renovar o access token e descarta o refresh antigo a cada rotacao.

**Painel admin:** Authorization Code + PKCE com cliente confidencial; o segredo fica so no backend do painel.

**API Go:** recebe `Authorization: Bearer <access token>` e valida localmente, sem chamar o Keycloak a cada requisicao.

Claims do access token (verificadas): `iss`, `aud` (inclui `hellnet-api`), `sub` (UUID estavel, nao e e-mail), `exp`, `iat`, `azp`, `scope`, `realm_access`, `resource_access`, `preferred_username`, `email`. Nenhum dado comercial (plano, assinatura) vai no token: isso fica no banco da aplicacao, indexado por `sub`.

## 6. Integracao Go (verificada com go-oidc contra o realm real; falta testar dentro de uma API)

Valide **assinatura (JWKS em cache), `iss`, `aud`, `exp`**. Exemplo com `github.com/coreos/go-oidc/v3`, que busca e armazena em cache o JWKS e confere esses campos:

```go
provider, err := oidc.NewProvider(ctx, "https://auth.hellnet.com.br/realms/hellnet")
if err != nil { /* falha de inicializacao */ }
verifier := provider.Verifier(&oidc.Config{ClientID: "hellnet-api"}) // confere iss, aud, exp e assinatura

idt, err := verifier.Verify(ctx, rawBearerToken)
if err != nil { /* 401 */ }
var claims struct {
    Sub string `json:"sub"`
}
_ = idt.Claims(&claims) // use claims.Sub como identidade do usuario
```

**Verificado em 2026-12-12** (programa Go com `go-oidc/v3` v3.22.0 rodando no Mac, na LAN, contra `auth.hellnet.com.br`): o token de acesso emitido pelo fluxo code+PKCE foi aceito (`iss`, `aud=hellnet-api`, assinatura via JWKS, `exp` em 300 s), um verificador com outra audiencia recusou o mesmo token, e um token com a assinatura adulterada foi recusado. Nao foi testado dentro de uma API real nem a partir de um pod.

Pontos a validar na primeira integracao: o pod da API precisa **resolver e alcancar** `auth.hellnet.com.br` de dentro do cluster (o nome so existe na LAN/Tailscale; essa resolucao a partir de pods nao foi testada); e a autorizacao por papel deve ler `realm_access.roles`/`resource_access`, nunca confiar em claims enviados pelo cliente.

## 7. Integracao Flutter (orientacao, nao testada)

Use um cliente OIDC com PKCE (por exemplo `flutter_appauth`): `issuer` `https://auth.hellnet.com.br/realms/hellnet`, `clientId` `hellnet-mobile`, escopos `openid profile email`, redirect `br.com.hellnet.app:/oauth2redirect`. Guarde os tokens em armazenamento seguro (Keychain no iOS). Nunca embuta segredo no app: o cliente e publico.

## 8. Operacao

**Administrador.** O operador gerou o Secret `keycloak-initial-admin` (usuario `temp-admin`) so para o bootstrap. Em 2026-12-12 foi criado o administrador pessoal `hellnet` no realm `master` (papel `admin`, senha trocada e TOTP cadastrado) e o `temp-admin` foi removido. O Secret continua existindo, mas a credencial dele ja nao vale. Nenhuma senha esta no repositorio nem nesta documentacao.

**Recuperar o acesso de administrador** (TOTP perdido, senha esquecida). O `bootstrap-admin` cria um admin direto no banco, sem precisar de login:

1. Dentro de `keycloak-0`, rode `kc.sh bootstrap-admin user --no-prompt --username <nome> --password:env <VAR>`, com a senha em uma variavel de ambiente (nunca na linha de comando). O comando sobe uma segunda JVM no mesmo container; a porta de gerenciamento padrao (9000) ja esta em uso, entao defina tambem `KC_HTTP_MANAGEMENT_PORT=9011`, `KC_HTTP_PORT=8091` e `KC_HTTPS_PORT=8491`. Sem isso falha com `Address already in use`.
2. Entre com esse admin e redefina as credenciais do `hellnet` (console ou Admin API `PUT /users/{id}/reset-password` com `temporary: true`).
3. **Remova o admin de bootstrap** e confirme que o login dele passou a falhar.

Guarde os codigos de recuperacao do app autenticador: eles evitam esse caminho.

**O import do realm roda uma vez.** `KeycloakRealmImport` so importa se o realm nao existe; alterar `identity/realm-hellnet.yml` depois **nao** muda o realm vivo. Mudancas passam a ser feitas no console (`keycloak`) ou na Admin API. Para refletir no Git, exporte o realm (Admin API, `partial-export`, sem segredos) e atualize o arquivo.

**Mudar um cliente / redirect URI:** console -> Clients -> cliente -> Valid redirect URIs / Web origins.

**Ativar MFA:** console -> Authentication -> Required actions / politica OTP, depois escolha quais usuarios ou papeis exigem.

## 9. Observabilidade

- **Metricas** (Prometheus, job `kubernetes-services`, por anotacao): `keycloak_user_events_total{event,realm,error}`, `http_server_requests_seconds_*`, `jvm_*`, `agroal_*` (pool), `process_cpu_*`, e `cnpg_*` do banco.
- **Logs** (Alloy -> Loki): `{namespace="identity", service_name="keycloak"}`, em JSON. Os eventos de autenticacao saem no logger `org.keycloak.events` (`type="LOGIN"`, `LOGIN_ERROR`, `CODE_TO_TOKEN`...), com `userId` e `ipAddress`, sem senha nem token.
- **Dashboard Grafana** "Keycloak (identity)", uid `keycloak-identity` (`observability/dashboards/keycloak.json`): disponibilidade, autenticacao, erros HTTP e latencia, logs WARN/ERROR, JVM e pool, PostgreSQL. O ConfigMap `grafana-dashboards` **nao e do Argo**: depois de mudar um dashboard, rode `make observability-dashboards`.
- Nao ha regras de alerta para o Keycloak.

## 10. Backup e recuperacao

1. **Dump logico diario:** CronJob `keycloak-db-dump`, 02:30, `pg_dump --format=custom` para o PVC `keycloak-db-dumps`, retencao de 7 dias.
2. **Velero:** o schedule diario do cluster (03:00, todos os namespaces, TTL 168 h, snapshot com data movement) cobre `identity`.

Os dois ficam no mesmo cluster/armazenamento de backup do homelab: nao sao copia fora do ambiente.

**Teste de restauracao executado em 2026-12-12 (o primeiro restore Velero do cluster):**

1. `Backup` do namespace `identity` (152/152 itens, 2 DataUploads concluidos).
2. `Restore` com `namespaceMapping: identity -> identity-restore-test`, so PVCs; 2 DataDownloads concluidos.
3. Pod descartavel montando o PVC restaurado do banco (precisou `chmod 700` no `pgdata` e `logging_collector=off`): o Postgres subiu e devolveu 237 changesets, realms `hellnet` e `master` e os 4 clientes `hellnet-*`.
4. O dump restaurado listou 532 entradas, incluindo as tabelas `realm`, `client` e `user_entity`.
5. Namespace de teste removido.

Nao foi testado: restaurar sobre o namespace real, nem o `pg_restore` do dump em um banco novo.

**Para restaurar de verdade** (resumo): pare o Keycloak (`instances: 0`), restaure o PVC do banco ou o dump, suba o CNPG, depois o Keycloak. Como a copia do volume e consistente so em nivel de snapshot, prefira o dump logico quando houver duvida.

## 11. Riscos e limites conhecidos

- **No unico, sem HA.** Keycloak e banco tem 1 replica. O no reiniciou sem desligamento limpo e sem causa conhecida 3 vezes entre 11 e 12/12/2026; apos cada reinicio o cluster fica indisponivel por cerca de 15 min, e o Keycloak leva mais alguns minutos para voltar.
- **Primeira partida lenta.** Sem imagem otimizada, cada partida do Keycloak (e do Job de import) faz um `build` e leva de 3 a 8 min com 2 CPUs. Nao reinicie por impaciencia: acompanhe `kubectl -n identity logs keycloak-0`.
- **Operador e probe de partida.** A probe upstream do operador tolera so cerca de 35 s e matava a JVM com CPU limitada. O Git sobrescreve isso com limite de 2 CPUs e `failureThreshold: 30`.
- **Argo e o import do realm.** Enquanto o Job de import roda, o Argo mostra `OutOfSync/Progressing` no `KeycloakRealmImport`; some quando o Job termina.
- **Operacao antiga travada no Argo.** Se uma operacao ficar "Running" esperando um Deployment saudavel, ela nao reaplica correcoes novas: aplique o mesmo patch direto no Deployment e deixe o Argo avancar.
- **Publicacao na internet nao feita.** Hoje so LAN/Tailscale. Se `auth.hellnet.com.br` for publicado, e uma decisao propria (tunel, exposicao do Gateway) e deve manter o `keycloak` fora.
- **Redirect URIs assumidas** (secao 4) ainda precisam ser confirmadas.

## 12. Verificacoes executadas em 2026-12-12

Tudo abaixo foi rodado contra o cluster real; nada e suposicao.

- Fluxo OIDC (script de teste com usuario descartavel, apagado ao fim): **20 de 20** verificacoes. Login por Authorization Code + PKCE, PKCE obrigatorio, verifier errado recusado, troca de code, assinatura RS256 pelo JWKS, `iss`, `aud` com `hellnet-api`, `exp` de 300 s, `sub` UUID, refresh com rotacao, **reuso do refresh antigo recusado**, password grant desligado, redirect_uri nao registrada recusada, `/admin` com 404 no host publico (o `/realms/master` passou a ter rota ali, ver a secao 1).
- Discovery e JWKS respondem 200; `issuer` correto; metodos PKCE `plain` e `S256` anunciados.
- Prometheus: `keycloak-metrics` e `keycloak-db-metrics` em `up`; metricas de eventos, JVM, pool e CNPG com dados.
- Loki: eventos `LOGIN`, `LOGIN_ERROR` (com `invalid_redirect_uri`, `not_allowed` e `Missing parameter: code_challenge_method`) chegam com `namespace="identity"`.
- `pg_dump` manual via Job criado a partir do CronJob: 262 KB gravados.
- Backup e restore Velero: secao 10.

**Nao verificado:** persistencia do Keycloak apos reiniciar o pod, comportamento sob falha do no, resolucao de `auth.hellnet.com.br` por pods, integracao real com Flutter e com uma API Go.
