# ADR-0004: Argo CD no cluster hellnet

Status: aceito. Verificado em 2026-12-13, contexto `admin@hellnet` (Talos single-node, Cilium, Gateway API), repo privado `guilhermelinosp/hellnet`, branch `main`. Complementa o ADR-0003 (integracao GitHub) e `docs/platform/gitops/argocd-argo-events.md` (operacao).

## Contexto
Um cluster de um no, sem HA, e um unico operador. O Git (`main`) deve ser a fonte de verdade do que roda, com o menor numero de pecas e sem expor o cluster a internet.

## Arquitetura
```
 GitHub (hellnet, main protegida: PR + checks manifests/secrets)
   |  SSH (deploy key no Secret hellnet-repo), poll ~3 min   ^ commit status argocd/<app>
   v                                                         | (GitHub App hellnet-actions)
 argocd-repo-server --> argocd-application-controller ----> argocd-notifications-controller
   |  (helm/kustomize/dir)        |  sync automatico + selfHeal
   v                              v
 cluster: 7 Applications  <--- Argo Rollouts (CRDs, v1.10.2)
   ^                              |
   |   Application CRs            v
 argocd-server (UI/API, HTTPRoute argocd.hellnet.com.br via Gateway cilium, so LAN/Tailscale)

 Argo Events: EventSource "argocd-applications" -> EventBus NATS (3 pods) -> Sensor -> Alertmanager
 Prometheus (job argocd + anotacoes) -> 5 regras ArgoCD*  |  Image Updater (CR "fast", ocioso)
```

## Componentes (ns `argocd`, tudo no mesmo namespace)
| Componente | Versao | Funcao |
|---|---|---|
| Argo CD (server, repo-server, application-controller, applicationset, notifications, dex, redis) | v3.6.1 | GitOps; instalado por `make argocd` a partir de `argocd/argocd.yml` (manifesto upstream) |
| Argo Rollouts | v1.10.2 | CRDs/controller para entrega progressiva (helm, chart 2.43.9) |
| Argo Events | v1.9.11 (chart 2.4.28) | Reage a eventos do proprio Argo; gerido pela Application `argo-events` |
| EventBus NATS | nats-streaming 0.22.1 | 3 pods; transporte do Argo Events |
| Image Updater | v1.3.0 | CR `fast` aponta para `fast-*` (nao existem): ocioso |
| Dex | v2.46.0 | Presente, sem conectores (sem SSO) |

## Applications (8; projeto `default`; existe tambem o AppProject `fast`)
| App | Pasta no Git | Namespace destino | Opcoes |
|---|---|---|---|
| apps | `argocd/applications` | argocd | app-of-apps |
| argo-events | `argocd/events` (+ chart oficial) | argocd | ServerSideApply |
| iam | `iam` | iam-system | CreateNamespace |
| identity | `identity` | identity | ServerSideApply |
| kube-state-metrics | `kube-system` | kube-system | |
| nextcloud | `nextcloud` | nextcloud | ServerSideApply |
| observability | `observability` | observability | |
| tools | `tools` | tools | |

Todas com `automated` + `selfHeal=true` e `prune=false`: o Argo corrige deriva, mas nunca apaga recurso removido do Git (protege PVCs e dados). Remocao e feita a mao.

## Decisoes
1. **Tudo no ns `argocd`**: Argo CD, Rollouts e Argo Events juntos (pedido do usuario). Manifestos do Argo Events em `argocd/events/` (PR #59).
2. **`prune=false` e `selfHeal=true`** em todas as apps: seguranca de dados acima de limpeza automatica.
3. **App-of-apps** (2026-12-14): a Application `apps` sincroniza `argocd/applications/` (prune=false, selfHeal), entao mudancas nos manifestos das Applications entram pelo Git. Antes eram aplicadas a mao com `kubectl apply` (armadilha recorrente). Bootstrap so na primeira vez: `kubectl apply -f argocd/applications/apps.yaml`. Remover um arquivo da pasta NAO apaga a Application. O `argocd/notifications.yaml` continua manual (`make argocd-notifications`).
3b. **Retry com backoff** em todas as Applications (5 tentativas, 10 s dobrando ate 3 min): apos queda do no, bancos e jobs ainda nao prontos nao deixam o sync falhado ate o proximo commit.
4. **Webhook do GitHub, so `/api/webhook`** (2026-12-14): hostname `webhook.hellnet.com.br` (antes `argocd-hook`, renomeado em 2026-12-14; CNAME proxied para o tunel `hellnet`, id 2ea9a0c8-635c-4939-94aa-29d1b1c606c2, o que roda no cluster). Controles em camadas: (a) regra de ingress do tunel com `path: ^/api/webhook$` para `argocd-server.argocd.svc:80` e fallback `http_status:404`; (b) regra de WAF (ruleset custom da zona) que bloqueia tudo nesse host que nao venha dos CIDRs de webhook do GitHub (`gh api meta`, 7 IPv4 e 2 IPv6; revisar se o GitHub mudar a lista); (c) HMAC com `webhook.github.secret` do `argocd-secret`, validado pelo Argo; (d) NetworkPolicy do cloudflared com UMA excecao: `argocd-server:8080` (antes o cloudflared nao alcancava o Argo). O hostname normal `argocd.hellnet.com.br` continua so LAN. O poll de ~3 min segue como reserva.
5. **RBAC**: `policy.default=role:readonly` e `users.anonymous.enabled=true`: anonimo so le (sync da 403). Antes era admin para qualquer um na LAN (PR #53; `make argocd` aplica o valor novo). Conta local `admin` segue admin; sem SSO.
6. **Notificacoes ao GitHub**: GitHub App `hellnet-actions` (app 4932742, `statuses: write`, instalacao 192246454, chave so no Secret `argocd-notifications-secret`). Assinatura GLOBAL (`subscriptions` no `argocd-notifications-cm`, PR #60) para on-sync-running, on-deployed, on-sync-failed e on-health-degraded; templates usam a ultima fonte para apps multi-source (#61) e `status.sync.revision` no `pending` (#64). Resultado: statuses `argocd/<app>` no commit sincronizado.
7. **Alertas imediatos**: Argo Events observa as Applications e envia `ArgoCDAppSyncFailedEvent` / `ArgoCDAppDegradedEvent` ao Alertmanager; Prometheus cobre o que o evento nao cobre (OutOfSync, componentes fora do ar).
8. **CI antes do Argo**: `main` so recebe PR com `manifests` (kubeconform -strict) e `secrets` (gitleaks 8.30.1) verdes (PR #48), porque o Argo aplica o que chegar em `main`.
9. **Sem limites de memoria** nos pods do Argo (upstream): sem OOMKill por limite, node de 64 GB. Unica excecao: Image Updater (req 512Mi, lim 1Gi).

## Verificacoes (2026-12-13)
- 7 Applications `Synced/Healthy`; 15 pods `Running`. Restarts (26 a 80) vieram do reboot do node, nao de crash loop.
- Commit status verificado pela API do GitHub: `argocd/<app>=success` no commit sincronizado de todas as 7 apps (`pending` e `success` em iam e identity).
- Argo Events validado de ponta a ponta com falha de sync e com `Degraded` reais (ver `docs/platform/gitops/argocd-argo-events.md`).
- Instalacao do GitHub App conferida por JWT assinado com a chave do cluster (`GET /app/installations`), sem imprimir a chave.
- RBAC: `GET /api/v1/applications` anonimo 200; sync anonimo 403.
- Webhook: fora do GitHub, qualquer caminho de `webhook` devolve 403 (WAF); ping do GitHub entregue com 200 e registrado pelo `argocd-server`.

## Riscos e limites
- **Instalacao do App com escopo `all`**: vale para todos os repos da conta; reduzir para so `hellnet` se quiser (o ID nao muda).
- **Notifications marca "notificado" mesmo quando o envio falha** (annotation `notified.notifications.argoproj.io`): apos corrigir um erro, remover essa annotation das Applications para reenviar.
- **Webhook publico**: depende de a lista de IPs do GitHub continuar valida; se o GitHub mudar, o hook falha com 403 do WAF e o Argo volta ao poll. A configuracao do tunel, do DNS e do WAF vive na Cloudflare (nao no Git): conferir la.
- **Argo e no unico**: reboot do no derruba tudo; Longhorn com 1 replica. O Argo nao e backup do cluster.
- **`argocd/argocd.yml` e upstream**: a config viva do Argo vem de patches no Makefile (`make argocd`), nao do Git; conferir o objeto vivo antes de afirmar.
- Image Updater ocioso ate existirem as Applications `fast-*`.

## Rede privada (WARP) do tunel `hellnet`
O tunel `hellnet` tambem carrega rotas privadas do no (Cloudflare Zero Trust, rede virtual `default`): `192.168.1.2/32` (IP atual) e `192.168.1.3/32` (segunda interface/anterior). O no tem duas NICs e o IP ja mudou; se mudar de novo, adicionar a rota nova (Zero Trust > Networks > Routes, ou API `teamnet/routes`). Config vive na Cloudflare, nao no Git.

## Pendencias (decisoes do usuario)
Desligar o acesso anonimo e remover ou manter o CR `fast`: ver ADR-0003.

## PRs
#48 CI e protecao de `main`; #50 dependabot; #51 e #52 e #56 docs e ADR-0003; #53 RBAC readonly; #59 argocd/events; #60 #61 #62 #64 Notifications e novo installationID.
