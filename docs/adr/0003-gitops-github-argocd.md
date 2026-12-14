# ADR-0003: Integracao GitHub, Argo CD e cluster (hellnet)

Status: aceito (2026-12-12). Contexto: `admin@hellnet`, repo privado `guilhermelinosp/hellnet`, branch `main`.

## Arquitetura
GitHub `main` -> poll ~3 min -> `argocd-repo-server` -> `argocd-application-controller` -> cluster (Applications: identity, nextcloud, observability, tools, kube-state-metrics, argo-events). Argo Events observa as Applications e avisa o Alertmanager (sync-failed, degraded). O Notifications publica commit status `argocd/<app>` via GitHub App. Detalhes: `docs/platform/gitops/argocd-argo-events.md`.

## Decisoes
1. CI `validate` (PR #48): kubeconform `-strict` e gitleaks 8.30.1, jobs `manifests` e `secrets`. Versao do gitleaks fixada igual a local: a 8.21.2 reportava um leak a mais.
2. `main` protegida: PR obrigatorio (0 aprovacoes), checks `manifests` e `secrets`, sem force-push nem delecao, `enforce_admins=false`.
3. RBAC: `policy.default` = `role:readonly`, aplicado no cluster e no alvo `make argocd` (o Makefile aplica o patch sobre o manifesto upstream). Achado: `users.anonymous.enabled=true` continua ligado, entao acesso anonimo e somente leitura (lista apps; sync anonimo da 403). Antes era admin para qualquer um na LAN. Sem Dex/SSO; a conta local `admin` segue admin. Desligar o acesso anonimo exige login na UI: decisao pendente.
4. Webhook: `argocd.hellnet.com.br` e so LAN (ping 502 testado), entao o hook usa um hostname proprio so para `/api/webhook`: ver ADR-0004.
5. Image Updater: o CR `fast` (so no cluster) referencia `fast-platform`, `fast-sockets` e `fast-listeners`, que nao existem; fica ocioso (`0 application(s)`).

## Decisoes finais (2026-12-12, delegadas pelo usuario: "tome a melhor decisao")
- Acesso anonimo: MANTIDO, somente leitura. Desligar quebraria o uso sem login na UI; o risco restante (listar apps na LAN) e baixo. Reavaliar se o Argo sair da LAN ou ganhar SSO.
- Webhook GitHub: CRIADO em 2026-12-14 (o usuario escolheu a opcao 2). Detalhes e controles no ADR-0004 (decisao 4). Substitui a decisao anterior de nao criar.
- CR `fast` do Image Updater: MANTIDO ocioso ate as Applications `fast-*` existirem; remover se o plano mudar.

Ver tambem o ADR-0004 (Argo CD no cluster) e as correcoes do Notifications (commit status verificado em 2026-12-13).
