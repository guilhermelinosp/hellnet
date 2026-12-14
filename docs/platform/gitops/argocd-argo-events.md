# Argo CD e Argo Events: integracao no ns `argocd`

Estado verificado em 2026-12-12. Contexto `admin@hellnet`.

## 1. Visao geral

Tudo vive no namespace `argocd`: o Argo CD, o Argo Rollouts e o Argo Events. O Argo CD instala e mantem o Argo Events (Application `argo-events`); o Argo Events observa o proprio Argo CD e avisa o Alertmanager quando algo falha; o Prometheus mede todos eles.

```
                 Git (hellnet, main)
                        |  webhook push (so /api/webhook, WAF so GitHub) + poll ~3 min de reserva
                        v
 argocd-repo-server --> argocd-application-controller --> cluster (Applications: identity, nextcloud,
        ^                     |  ^                            observability, tools, kube-state-metrics, argo-events)
        |                     |  +-- argocd-redis (cache)
 argocd-server (UI/API)       |
                              | Application (status: sync, health, operationState)
                              v
              EventSource "argocd-applications" (resource, watch ADD/UPDATE)
                              | publica no EventBus "default" (NATS, 3 pods)
                              v
              Sensor "argocd-applications"  --HTTP POST-->  Alertmanager (observability)
                  filtros: operationState.phase Failed|Error   -> ArgoCDAppSyncFailedEvent
                           health.status Degraded              -> ArgoCDAppDegradedEvent

 Prometheus --raspa--> argocd-metrics, server, repo-server, applicationset, notifications, rollouts,
                       argo-events-controller  --> regras observability/alerts/argocd.yml --> Alertmanager
 argocd-notifications-controller --> status de commit no GitHub (GitHub App)
 argocd-image-updater-controller --> acompanha imagens fast-* (CR "fast")
```

## 2. O que esta integrado

| De | Para | Como | Para que |
|---|---|---|---|
| Argo CD | Argo Events | Application `argo-events` (chart `argo-events` 2.4.28 + `argocd/events/` do Git) | Controller, EventBus e recursos de evento versionados no Git |
| Argo Events | Argo CD | EventSource `resource` observa as Applications (ServiceAccount `argo-events-argocd-watcher`, so get/list/watch) | Reagir na hora a falha de sync e a Degraded |
| Argo Events | Alertmanager | Sensor com gatilho HTTP para `alertmanager.observability.svc:9093/api/v2/alerts` | Alerta imediato, sem esperar o `for` do Prometheus |
| Prometheus | Argo CD e Argo Events | job `argocd` (porta `metrics` dos Services; o dex nao expoe metricas e fica de fora) e anotacoes `prometheus.io/*` no pod do controller do Argo Events | Estado persistente e saude dos componentes |

Divisao de papeis para nao duplicar alertas:
- **Prometheus** (estado que persiste): `ArgoCDAppOutOfSync` (30 min), `ArgoCDAppDegraded` (10 min), `ArgoCDSyncFailed`, `ArgoCDComponentDown`, `ArgoEventsControllerDown`.
- **Argo Events** (evento pontual): `ArgoCDAppSyncFailedEvent` e `ArgoCDAppDegradedEvent`, no momento em que a Application muda.

## 3. Por que sem webhook do GitHub

O caminho classico (GitHub chama um EventSource `github`/`webhook`, o Sensor dispara o refresh do Argo CD) exige uma porta alcancavel pela internet. O homelab nao expoe nada (decisao do dono), entao o Argo CD segue em polling (cerca de 3 min). A integracao acima e 100% interna: nenhum Service, Route ou tunel novo. Se um dia um servico for publicado de proposito (por exemplo, so um webhook), o ponto de entrada seria um EventSource `github` e um Sensor que faz `argocd.argoproj.io/refresh=normal` na Application; ate la nao ha motivo para abrir nada.

## 4. Arquivos

| Arquivo | Conteudo |
|---|---|
| `argocd/applications/argo-events.yaml` | Application (chart + pasta `argocd/events/`), valuesObject com as anotacoes de metricas. Aplicada a mao: `make argo-events` |
| `argocd/events/eventbus.yml` | EventBus `default` (NATS nativo, 3 replicas) |
| `argocd/events/rbac.yml` | ServiceAccount + Role + RoleBinding do EventSource |
| `argocd/events/eventsource.yml` | EventSource `argocd-applications` |
| `argocd/events/sensor.yml` | Sensor `argocd-applications` (2 gatilhos) |
| `observability/prometheus.yml` | job `argocd` e montagem do ConfigMap de regras |
| `observability/alerts/argocd.yml` | Regras de alerta |
| `observability/tests/alerts_test.yml` | Teste unitario das regras (promtool) |

A pasta `argocd/events/` e sincronizada pelo Argo (apps de pasta). O manifesto da Application em `argocd/applications/` agora tambem e sincronizado (Application `apps`, app-of-apps): basta mesclar em `main`.

## 5. Operacao

- **Ver o fluxo:** `kubectl -n argocd get eventsource,sensor`; logs: `kubectl -n argocd logs -l eventsource-name=argocd-applications` e `-l sensor-name=argocd-applications`.
- **Ver os alertas:** Alertmanager (`alertmanager.observability.svc:9093`) e a lista de alertas do Grafana. O Alertmanager envia **e-mail** (SMTP da Hostinger, `contato@hellnet.com.br` -> o dono), agrupado por alerta, repetindo a cada 12 h; a configuracao esta no Git (`observability/alertmanager.yml`) e a senha no Secret `smtp-contato`. Isso inclui os alertas do Argo Events.
- **Novo EventSource/Sensor:** colocar o YAML em `argocd/events/`, merge em `main`; o Argo aplica. Gatilhos que mexem no cluster precisam de ServiceAccount propria com permissao minima.
- **Ordem de upgrade do Argo Events:** mudar `targetRevision` na Application e reaplicar. Os CRDs ficam no cluster mesmo se o chart sair.
- **Recuperar o EventBus:** se os pods do NATS cairem (por exemplo, apos queda do no), o controller os recria; eventos publicados durante a queda podem ser perdidos (uso aqui: alertas, aceitavel).

## 6. Verificacoes executadas em 2026-12-12

- **Validacao antes de aplicar:** `kubectl apply --dry-run=server` dos manifestos; `promtool check rules` (5 regras) e `promtool test rules` SUCCESS (ArgoCDAppDegraded e ArgoCDComponentDown).
- **Prometheus:** 7 alvos do job `argocd` com `up=1` (argocd-metrics, server, repo-server, applicationset, notifications, rollouts) e o controller do Argo Events (job `kubernetes-pods`); as 5 regras carregadas.
- **Sensor:** `DependenciesProvided=True`, `Deployed=True`. A primeira versao falhou: o Sensor nao aceita o mesmo evento em duas dependencias; o EventSource passou a publicar dois eventos nomeados (`applications-sync` e `applications-health`).
- **Teste de ponta a ponta:** uma Application descartavel com destino em um namespace inexistente falhou o sync (`operationState.phase=Failed`); o EventSource publicou o evento, o Sensor disparou `alert-sync-failed` e o Alertmanager passou a listar `ArgoCDAppSyncFailedEvent` com `application=<nome>` e a mensagem do erro, cerca de 7 s depois da falha. A Application de teste foi removida (nenhum recurso restante).
- **Gatilho `degraded`:** uma Application descartavel apontando para um Job que falha (`exit 1`, branch temporario do repositorio, depois removido) ficou `Degraded`; o Sensor disparou `alert-degraded` e o Alertmanager listou `ArgoCDAppDegradedEvent` (`Caused by batch/Job:...`). Application, namespace e branch de teste removidos.
- **Nao verificado:** o e-mail especifico dos alertas `ArgoCD*Event` (a entrega do e-mail do Alertmanager foi testada com um alerta de teste: o contador `alertmanager_notifications_total{integration="email"}` subiu sem falhas).
- **Dex:** a porta de metricas dele recusa conexao (telemetria desligada); por isso saiu do job, para nao gerar `ArgoCDComponentDown` falso.

## 7. Limites e riscos

- Argo CD e Argo Events sao instalacoes separadas que compartilham o namespace; o Argo CD nao "depende" do Argo Events. Se o Argo Events cair, o GitOps segue; so os alertas por evento param (os do Prometheus continuam).
- O EventBus e NATS Streaming (`stan`) com 3 pods num unico no: sem HA real.
- O e-mail depende do SMTP da Hostinger (limite de envios por hora): por isso o agrupamento por alerta e o `repeat_interval` de 12 h. Se o SMTP cair, o alerta continua visivel no Alertmanager e no Grafana.
- Ate 2026-12-12 a configuracao de e-mail existia so no cluster (aplicada por patch manual) e o Git tinha um receiver sem destino; agora o Git e a fonte e o estado vivo coincide.
- O filtro `Degraded` dispara em toda atualizacao de Application Degraded (limitado a 1 alerta/min pelo `rateLimit`).

## Integracao com o GitHub (2026-12-12)

- **Webhook**: ativo desde 2026-12-14, hook `push` -> `https://webhook.hellnet.com.br/api/webhook` (tunel `hellnet`, WAF so IPs do GitHub, HMAC). Se o sync voltar a demorar ~3 min, ver Deliveries do hook (403 = lista de IPs do GitHub mudou). Controles em `docs/adr/0004-argocd-no-cluster.md`.
- **CI** `.github/workflows/validate.yml`: `manifests` (kubeconform -strict) e `secrets` (gitleaks sobre o historico, com `.gitleaks.toml`). Rodam em PR e em `main`.
- **Protecao de `main`**: PR obrigatorio e checks `manifests` e `secrets` verdes. O dono do repo (admin) pode contornar; sem force-push nem delecao.
- **RBAC**: `argocd-rbac-cm` `policy.default` passou de `role:admin` para `role:readonly` (patch vivo, nao esta no Git: `argocd/argocd.yml` e o manifesto upstream). Nao ha SSO/Dex configurado; a conta local `admin` mantem `role:admin` pela politica embutida.
- **Image Updater**: o CR `fast` (so no cluster) referencia as Applications `fast-platform`, `fast-sockets` e `fast-listeners`, que ainda nao existem; por isso o log mostra `0 application(s)`. Fica ocioso ate elas serem criadas.

## Notificacoes para o GitHub (verificado em 2026-12-13)

`argocd/notifications.yaml` (ConfigMap `argocd-notifications-cm`, aplicado com `make argocd-notifications` ou `kubectl apply`):
- **Servico** `github`: GitHub App `hellnet-actions` (`statuses: write`); `appID` 4932742, `installationID` 192246454; chave no Secret `argocd-notifications-secret` (`github-privateKey`), fora do Git.
- **Assinatura global** (`subscriptions`): todas as Applications, gatilhos `on-sync-running`, `on-deployed`, `on-sync-failed`, `on-health-degraded`. Nao ha annotation `subscribe` nas Applications.
- **Templates** `gh-pending|success|failure`: o repo e lido de `spec.source` ou, em apps multi-source, da ultima fonte; a revisao vem de `syncResult.revision(s)` (`status.sync.revision(s)` no `pending`, pois `syncResult` ainda nao existe durante o sync). Contexto do status: `argocd/<app>`.
- **Verificado:** a API do GitHub mostra `argocd/<app>=success` no commit sincronizado das 7 apps.
- **Cuidados:** (1) o Notifications grava `notified.notifications.argoproj.io` mesmo se o envio falhar; para reenviar, `kubectl -n argocd annotate application <app> notified.notifications.argoproj.io-`. (2) Se der 404 em `/app/installations/<id>/access_tokens`, a instalacao do App foi removida: reinstalar e atualizar o `installationID`.

Decisao e historico completos: `docs/adr/0004-argocd-no-cluster.md`.

## Licao: rateLimit do Sensor (2026-12-14)
O `rateLimit` de um gatilho do Argo Events nao descarta o excesso: ele o **enfileira** e despeja 1 por minuto. Depois de uma rajada de atualizacoes de Application (por exemplo, durante testes ou uma queda do no), os alertas continuavam chegando ao Alertmanager por varios minutos apos a recuperacao. O `rateLimit` foi removido do Sensor; quem deduplica e agrupa e o Alertmanager.
