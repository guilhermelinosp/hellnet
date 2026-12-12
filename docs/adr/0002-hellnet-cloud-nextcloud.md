# ADR-0002: Hellnet Cloud (Nextcloud) no cluster Talos hellnet

- Status: aceito e em producao (2026-12-12)
- Repo: guilhermelinosp/hellnet (privado), diretorio `nextcloud/`, operacao em `docs/nextcloud.md`
- Dominio: files.hellnet.com.br (apenas LAN/Tailscale; sem exposicao publica)

## Contexto
Plataforma privada de arquivos estilo Dropbox no cluster homelab (1 no Talos, Cilium Gateway, Longhorn com 1 replica, Argo CD, Prometheus/Loki/Grafana). Requisitos: sync desktop/mobile, links com senha e expiracao, GitOps, sem expor o homelab na internet, dados preservados e migracao futura para o TerraMaster D4-320.

## Arquitetura
```
iPhone/Mac/Fedora --(Tailscale, rotas 192.168.1.x/32)--> Gateway Cilium kube-system/hellnet :443 (TLS wildcard cert-manager)
      LAN direta ---------------------------------------------^
                                   | HTTPRoute files.hellnet.com.br (request timeout 3600s)
                                   v
                     Service nextcloud:8080 --> Pod nextcloud (apache) + sidecar crond (*/5)
                                   |                    |
                       nextcloud-redis:6379      nextcloud-db-rw:5432 (CNPG, 1 instancia)
                       (efemero, senha)          PVC nextcloud-db-1 (Retain)
PVCs Retain: nextcloud-data 50Gi | nextcloud-config 2Gi | nextcloud-db-1 10Gi | nextcloud-db-dumps 5Gi
CronJob nextcloud-db-dump (pg_dump -Fc a cada 6h, retencao 7d) -> nextcloud-db-dumps
```
DNS: `*.hellnet.com.br` -> 192.168.1.254 (IP do Gateway na LAN). Tailscale: o no `cluster-lan` anuncia 192.168.1.2/32, .3/32 e .254/32; clientes com `--accept-routes` (iOS: "Use Tailscale subnets").

## Componentes e versoes
| Componente | Versao | Observacao |
|---|---|---|
| Nextcloud | 35.0.3 (`nextcloud:35.0.3-apache`) | chart oficial nextcloud/helm 9.4.6 |
| PostgreSQL | 17.6 (`ghcr.io/cloudnative-pg/postgresql:17.6`) | operador CNPG ja existente (ns tools), cluster `nextcloud-db` |
| Redis | 8.0-alpine + redis_exporter v1.67.0 | cache e file locking, sem persistencia |
| Argo CD | Application `nextcloud` (3 fontes: chart + values + manifests) | prune=false, selfHeal |
| Storage | Longhorn, StorageClass nova `longhorn-retain` (reclaim Retain) | 1 replica (no unico) |
| Rede | Cilium Gateway + HTTPRoute, NetworkPolicy (Redis/PG so do Nextcloud) | cert wildcard existente |
| Observabilidade | regras `prometheus-rules-nextcloud`, dashboard `hellnet-cloud`, logs Alloy -> Loki | scrape por anotacoes |

## Decisoes
1. Monorepo `hellnet` (um diretorio por stack) em vez de repo novo `hellnet-cloud`: segue o padrao existente de Applications por diretorio.
2. CNPG existente em vez de StatefulSet proprio: operador ja mantido, menos pecas.
3. StorageClass `longhorn-retain`: a `longhorn` padrao usa Delete e os dados do usuario nao podem sumir com o PVC. Prune=false e Delete=false nos PVCs.
4. Cron em sidecar: o CronJob do chart roda como root e falha (o `config.php` pertence ao uid 33).
5. Uma replica de tudo: cluster de um no, sem HA ficticia.
6. Segredos fora do Git (`make nextcloud-secrets`); admin padrao `hellnet`.
7. Acesso remoto somente por Tailscale (nao expor o homelab). Foi preciso remover o Split DNS `hellnet.com.br` do Tailscale que apontava para um servidor sem DNS.
8. Links publicos: senha obrigatoria e expiracao de 30 dias (occ, fica no banco); app twofactor_totp habilitado.
9. TRUSTED_PROXIES restrito aos CIDRs de pod e servico (10.244.0.0/16, 10.96.0.0/12).

## Verificacoes (2026-12-12)
Argo Synced/Healthy; PVCs Bound; HTTPS pelo Gateway com certificado valido; WebDAV PUT/GET de 200 MB com hash igual, MOVE e DELETE; dado intacto apos recriar o pod; cron ativo; logs no Loki; metricas de Redis, PVC e CNPG; dashboard e regras de alerta carregados; sincronizacao completa com nextcloudcmd no Mac fora da LAN via Tailscale (upload, download, renomear, excluir, conflito); 50 MB em 84 s via relay DERP; iPhone fora da rede funcionando (confirmado pelo usuario); restauracao do dump em banco temporario: 139 tabelas, usuario presente, banco temporario removido.

## Recursos e limites (2026-12-12)
Regra do cluster: limite de memoria minimo de 512Mi, com folga (node de 64 GB). Limites de memoria: nextcloud 4Gi, cron sidecar 1536Mi, PostgreSQL 2Gi, Redis e exporter 512Mi, pg_dump 512Mi. Requests inalterados (nextcloud 500m/1Gi, PG 250m/512Mi, Redis 100m/128Mi, cron 100m/128Mi). Uso real: nextcloud ~246Mi. Relatorio completo: docs/relatorio-recursos-2026-12-12.md. PRs #29, #30, #31 e #32.

## Riscos e pendencias
- No unico e Longhorn com 1 replica: reinicio do no derruba o servico e o mesmo disco guarda tudo. O dump nao e backup fora do no (Kopia e TerraMaster sao futuros).
- Preferencia anterior "sem backup de pg": existe apenas o CronJob de dump; manter ou remover e decisao do usuario.
- `GRANT CONNECT ON DATABASE nextcloud TO cnpg_metrics_exporter` e estado do banco (repetir se recriar).
- O Secret `nextcloud-admin` guarda a senha inicial e e referenciado pelo chart (nao apagar); a senha atual foi trocada pelo usuario.
- Falta: MFA do usuario, teste no Fedora e upload mobile. Banda remota baixa (~0,6 MB/s, relay DERP).
- Migracao para o TerraMaster D4-320: planejada em docs/nextcloud.md, nao implementada.

## PRs
#13 implantacao, #14 cron sidecar, #16 scrape CNPG, #17 alertas exported_namespace, #18 e #20 dashboard, #21 #23 #24 docs, #22 admin hellnet, #29 limite do sidecar cron (OOMKilled), #30 piso de 512Mi no nextcloud, #31 piso de 512Mi no cluster, #32 relatorio de recursos.
