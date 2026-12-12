# Hellnet Cloud (Nextcloud) - https://files.hellnet.com.br

Decisao e arquitetura completas: `docs/adr/0002-hellnet-cloud-nextcloud.md`. O Secret `nextcloud-admin` guarda so a senha inicial do admin (o chart o referencia no Deployment; nao apagar).

Namespace `nextcloud`. Argo CD Application `nextcloud` (chart oficial 9.4.6 / app 35.0.3-apache + `nextcloud/*.yml`). Sem prune.

## Arquitetura (Fase A: so Longhorn, 1 no, 1 replica)
Cliente -> Cloudflare/cloudflared ou LAN -> Gateway Cilium `kube-system/hellnet` (TLS wildcard cert-manager) -> HTTPRoute `nextcloud` -> Service `nextcloud:8080` -> Pod Nextcloud
-> `nextcloud-db-rw` (CNPG, 1 instancia, PG 17.6) e `nextcloud-redis` (efemero, senha). Cron: sidecar crond no pod do Nextcloud, a cada 5 min (o CronJob do chart roda como root e falha no config.php do uid 33).

| PVC | Tamanho | Classe | Conteudo |
|---|---|---|---|
| nextcloud-data | 50Gi | longhorn-retain | /var/www/html/data |
| nextcloud-config | 2Gi | longhorn-retain | /var/www/html (app + config.php) |
| nextcloud-db-1 (CNPG) | 10Gi | longhorn-retain | PostgreSQL |
| nextcloud-db-dumps | 5Gi | longhorn-retain | pg_dump a cada 6 h, retencao 7 dias |

`longhorn-retain` (cluster-scoped, criada aqui) usa `reclaimPolicy: Retain`; a `longhorn` padrao usa Delete.

## Instalacao
1. `make nextcloud-secrets` (gera nextcloud-admin/db/redis; nunca imprime). Senha do admin: `kubectl -n nextcloud get secret nextcloud-admin -o jsonpath='{.data.password}' | base64 -d` (guarde num gerenciador; troque e habilite MFA no primeiro login).
2. Merge no `main`; `kubectl apply -f argocd/applications/nextcloud.yaml` (bootstrap, como as demais).
3. Apos Synced/Healthy: DNS `files` no Cloudflare/cloudflared (mesmo caminho dos demais `*.hellnet.com.br`).
4. Apps: habilitar `twofactor_totp`; em Administracao > Compartilhamento exigir senha e expiracao em links publicos.

## Recursos e limites (2026-12-12)
Regra do cluster: limite de memoria minimo de 512Mi, com folga (node de 64 GB). Limites de memoria: nextcloud 4Gi, cron sidecar 1536Mi, PostgreSQL 2Gi, Redis e exporter 512Mi, pg_dump 512Mi. Requests inalterados (nextcloud 500m/1Gi, PG 250m/512Mi, Redis 100m/128Mi, cron 100m/128Mi). Uso real: nextcloud ~246Mi. Relatorio completo: docs/relatorio-recursos-2026-12-12.md. PRs #29, #30, #31 e #32.

## Backup e recuperacao
- Banco: CronJob `nextcloud-db-dump` (pg_dump -Fc, consistente) -> PVC `nextcloud-db-dumps`.
- Arquivos/config: Kopia (futuro) deve copiar `nextcloud-data`, `nextcloud-config` e `nextcloud-db-dumps`. **Longhorn sozinho nao e backup** (1 replica, 1 no, mesmo disco).
- Politica alvo (Kopia): incremental 6 h, diario; retencao 7 diarios + 4 semanais; `kopia snapshot verify` periodico.
- Restauracao: (1) `occ maintenance:mode --on`; (2) restaurar data+config do mesmo instante do dump; (3) `pg_restore --clean -d nextcloud <dump>` no `nextcloud-db-rw`; (4) `occ maintenance:data-fingerprint`, `occ files:scan --all`; (5) modo manutencao off. Banco e arquivos devem ser do mesmo ponto no tempo.
- **Backups no Nextcloud (2026-12-12):** usuario `backup` (quota 30 GB, senha so no Secret `nextcloud-backup` do ns `identity`, fora do Git), pastas `Backups/keycloak` e `Backups/etcd`. CronJob `keycloak-db-dump` (02:30) faz o dump e o container `upload` (curlimages/curl 8.24.0) envia por WebDAV ao Service interno `nextcloud.nextcloud.svc:8080` (Host files.hellnet.com.br). `make backup-nextcloud` (no Mac, manual) gera snapshot do etcd + config do Talos, criptografa com age (`~/.talos/backups/age-recipient.txt`) e envia a `Backups/etcd`; o upload de ~150 MB leva alguns minutos pelo relay DERP. O dump do proprio banco do Nextcloud NAO vai para o Nextcloud (circular: sem o banco ele nao sobe); fica no PVC `nextcloud-db-dumps` e no Velero/R2. Velero continua no R2 (Nextcloud nao fala S3). Para restaurar um arquivo `.age` e preciso a chave privada age (guardada fora do cluster).
- Testado em 2026-12-12: apenas o dump (`pg_dump` manual gerou 656 KB). Restauracao completa e Kopia: NAO testados.

## Migracao futura para o TerraMaster D4-320 (nao implementada)
1. Validar o hardware no Talos (serial dos discos, nao `/dev/sdX`); formatacao ext4 so com autorizacao.
2. Criar PV `local` (node affinity no no, `Retain`) apontando para o ext4 do HDD 1 + PVC novo `nextcloud-data-local`.
3. Manutencao on, parar o Deployment, copiar `data` (rsync -aHAX), trocar `persistence.nextcloudData.existingClaim` em `helm/values.yaml`, subir, `occ files:scan --all`, manutencao off. PVC antigo fica ate validar.
4. HDD 2: repositorio Kopia. Testar reboot do no antes de confiar.

## Verificado em 2026-12-12
Argo `nextcloud` Synced/Healthy; PVCs Bound (Retain); HTTPS pelo Gateway (cert Let's Encrypt valido); WebDAV: PUT/GET de 200 MB com hash identico, MOVE, DELETE; arquivo intacto apos recriar o pod; cron rodando (lastcron atualizado); logs no Loki; metricas (Redis, PVCs, kube-state, CNPG); dashboard `hellnet-cloud`; regras `nextcloud` carregadas no Prometheus.
## Pendente
- Acesso remoto (feito, 2026-12-12): via Tailscale. O no `cluster-lan` (100.102.150.14) anuncia 192.168.1.2/32, .3/32 e .254/32 (aprovadas); em cada cliente: `tailscale set --accept-routes=true`. O DNS publico `files.hellnet.com.br` -> 192.168.1.254 passa a ser alcancavel pelo tunel; sem Tailscale so na LAN. Medido do Mac fora de casa: HTTPS 200, upload de 50 MB em 84 s (~0,6 MB/s, via relay DERP `sao`, sem caminho direto). Nao ha exposicao publica.
- (historico) Acesso pela internet: o DNS `*.hellnet.com.br` aponta para o IP da LAN (192.168.1.254), como os demais servicos. Publicar fora da LAN exige hostname no tunel cloudflared (token remoto) ou Tailscale; decidir antes (superficie de ataque).
- Sincronizacao testada no Mac (`nextcloudcmd` via Tailscale: upload, download, renomear, excluir, conflito). Falta Fedora e mobile; restauracao de backup; Kopia; exporter de metricas do Nextcloud; MFA/links publicos com senha e expiracao (configuracao na UI).

## Configuracao aplicada via occ (fica no banco, nao no Git) - 2026-12-12
- Links publicos: senha obrigatoria, expiracao padrao e obrigatoria de 30 dias (`shareapi_enforce_links_password`, `shareapi_default_expire_date`, `shareapi_enforce_expire_date`, `shareapi_expire_after_n_days`). App `twofactor_totp` habilitado (cada usuario ativa o seu em Seguranca).
- Postgres: `GRANT CONNECT ON DATABASE nextcloud TO cnpg_metrics_exporter;` (sem isso o exportador do CNPG falha com permission denied e so `cnpg_collector_up` aparece). Se recriar o banco do zero, repetir.
