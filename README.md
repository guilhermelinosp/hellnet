# Homelab hellnet: arquitetura, reprodutibilidade e exceções

Cluster Kubernetes de estudo, single-node, em bare metal (`192.168.1.2`). Não é produtivo: downtime e perda de dados
descartáveis são aceitáveis. Os dados que importam estão em backup (Velero para o R2; Barman para o PostgreSQL).

## Versões (estado verificado em 17/11/2026)

| Componente | Versão | Fonte no repositório |
|---|---|---|
| Talos Linux | v1.14.1 | `talos/README.md` (bootstrap) |
| Kubernetes | v1.37.2 | `talos/README.md` (procedimento de upgrade) |
| Cilium (CNI, kube-proxy replacement) | 1.19.5 | `helm/cilium-values.yaml` (valores Helm) + `make cilium` |
| Gateway API | CRDs e gateway `hellnet` em `kube-system` | `kube-system/gateway.yml` + `cluster-gateway.yml`, `make gateway` |
| Longhorn (storage replicado) | 1.12.2, 1 réplica, padrão | `helm/longhorn-values.yaml`, `make longhorn` |
| Storage dinâmico | **Longhorn** (`longhorn`, padrão e único provisionador) | `make longhorn` |
| Velero | chart 12.2.3 (app 1.18.2), repositório Kopia no R2 | `helm/velero-values.yaml`, `make velero` |
| Kubescape | operador 1.42.0, storage em Longhorn | `helm/kubescape-values.yaml`, `make kubescape` |
| Kyverno | chart 3.9.2 (app v1.19.2) | `helm/kyverno-values.yaml`, `make kyverno` |
| Tetragon | 1.8.0 | `helm/tetragon-values.yaml`, `make tetragon` |
| Trivy Operator | chart 0.38.1 (app 0.36.1) | `helm/trivy-operator-values.yaml`, `make trivy` |
| KEDA | 2.21.0 | `helm/keda-values.yaml`, `make keda` |
| VPA | chart 5.1.0 (app 1.7.1) | `helm/vpa-values.yaml`, `make vpa` |
| Argo Rollouts | chart 2.43.9 (app v1.10.2) | `helm/argo-rollouts-values.yaml`, `make rollouts` |
| Argo CD | `argocd/` | `make argocd` |
| Observabilidade | Prometheus, Loki, Tempo, Grafana, Alloy, Alertmanager, node-exporter | `observability/`, `make observability` |
| Redis, RabbitMQ, Redpanda (+ Console, Schema Registry) | ver `tools/` | `make tools` |
| PostgreSQL (CloudNativePG) + Barman | `tools/postgres.yml`; backup em R2 (`s3://backup/homelab/postgres-barman/`) | `make cnpg`, `make cnpg-barman`, `make postgres-secret` |
| Tailscale, Onion, cloudflared | `tailscale/`, `onion/`, `cloudflared/` | ver exceções |

Imagens usam tags `latest` por decisão do usuário (sem digest). Isso torna a reprodução dependente do registry: um
`make` de hoje pode puxar imagens diferentes amanhã. Aceito neste homelab.

## Estratégia de storage

- **Longhorn** é a StorageClass padrão (`longhorn`, `driver.longhorn.io`). Todo PVC novo sem classe explícita vai para ele.
- **1 réplica**: não há redundância de disco ou nó. A proteção real é o backup (Velero/Kopia no R2) e o backup de schemas.
- **Longhorn é o único provisionador dinâmico.** O local-path-provisioner e a StorageClass `standard` foram removidos
  (migração concluída: PostgreSQL, Tailscale e Onion também estão em Longhorn). Nenhum manifest, Helm value ou alvo do
  Makefile instala ou referencia local-path.
- Migrações de PVC foram feitas com cópia verificada (Grafana) ou recriação de dados descartáveis. O procedimento de
  Redpanda e Schema Registry está em `tools/REDPANDA-SCHEMAS.md`.

## Ordem de bootstrap (cluster novo)

1. Talos e Kubernetes: `talos/README.md` (gen config, apply, bootstrap, kubeconfig).
2. `make up`: `net` (CRDs Gateway API e Cilium), **`longhorn`**, `certmgr`,
   `metrics`, `kube-state-metrics`, `addons` (Argo CD, `tools`, observabilidade), `cloudflare`, `dev-tls`, `gateway`, `verify`.
3. Segurança e autoscaling, conforme necessário: `make security` (Kyverno, Tetragon, Trivy, Velero), `make kubescape`,
   `make keda`, `make vpa`, `make rollouts`.
4. Velero: `make velero-init` (credenciais do R2 a partir do remote rclone `r2`), depois `make velero`
   (cria `velero-repo-credentials` a partir de `secrets/kopia-repo-password`).
5. Redpanda: `make tools` cria o Secret `redpanda-admin` antes de aplicar o StatefulSet (`make redpanda-secret`).
   Depois `make redpanda-acl` (modo enxuto por padrão), restauração dos schemas e `make redpanda-topics`.
   Procedimento completo: `tools/REDPANDA-SCHEMAS.md`.

Ordem obrigatória: `longhorn` antes de qualquer PVC que o use; `redpanda-acl` antes de `redpanda-topics`
(os scripts usam as credenciais do `admin`); `redpanda-schemas-restore` antes de `redpanda-topics` (os tópicos
são derivados dos subjects).

## Secrets e credenciais (sem valores aqui)

| Secret | Namespace | Origem reproduzível | Observação |
|---|---|---|---|
| `velero-credentials` | velero | `make velero-init` (remote rclone `r2`) | credencial do bucket `backup` |
| `velero-repo-credentials` | velero | `make velero-repo-secret`, a partir de `secrets/kopia-repo-password` | senha do repositório Kopia |
| `redpanda-admin` | tools | `make redpanda-secret` (gerado; nunca impresso) | superuser SASL |
| `fast-kafka-listeners`, `fast-kafka-sockets` | fast | `tools/redpanda-acl.sh` | usuários SASL dos serviços fast |
| `postgres-credentials` | tools | `make postgres-credentials` (gerado só se faltar; nunca sobrescreve o valor vivo) | fonte do superusuário; `make postgres-secret` gera `postgres-superuser` a partir dele |
| `postgres-superuser`, `hellnet-db`, `r2-backup` | tools | criados fora do Git (`make postgres-secret`; `hellnet-db` por `make hellnet-db-secret`; `r2-backup` a partir do rclone `r2`) | CloudNativePG e Barman |
| `cloudflared-token` | cloudflared | `cloudflared/set-token.sh` | token do túnel |
| `tailscale-auth` | tailscale | **manual**: `kubectl -n tailscale create secret generic tailscale-auth --from-literal=TS_AUTHKEY=...` (comentado em `tailscale/tailscale.yaml`) | auth key do Tailscale; não há alvo no Makefile |

`secrets/` está no `.gitignore`. Para a segunda cópia da senha, siga o procedimento de "Cópia fora do Mac" em `talos/README.md` (cópia criptografada fora deste Mac). **O arquivo `secrets/kopia-repo-password` é a única cópia da senha do repositório
Kopia no disco.** Sem ele, os backups do Velero no R2 não podem ser lidos. Mantenha uma cópia fora deste Mac.

## Backup e restore

| Dado | Destino | Como | Restore |
|---|---|---|---|
| Volumes Longhorn e PVCs | R2 (`homelab/velero-v2/`) via Velero + Kopia (data mover CSI) | `make velero` (schedules do chart) | `velero restore` com `namespaceMapping` (validado em `canario-restore-1`) |
| Schemas do Schema Registry | `~/talos-backup/redpanda-schemas-*` e R2 (`homelab/schema-registry/`) | `make redpanda-schemas-backup` | `make redpanda-schemas-restore DIR=...` (`tools/REDPANDA-SCHEMAS.md`) |
| etcd e configuração do Talos | `~/.talos/backups` | `make backup` | `talosctl etcd snapshot` / restore (manual) |
| PostgreSQL | Barman no R2 (`homelab/postgres-barman/`) | `make cnpg-barman` | recovery do CNPG (testado em 2026-10-08, com origem anterior) |
| Prefixo antigo do Velero | R2 `homelab/velero/` | intocado | repositório Kopia antigo, senha antiga (ver nota abaixo) |

Nota sobre o prefixo antigo `homelab/velero/`: o Velero usa uma única senha por instalação. Os repositórios antigos
abrem com a senha antiga, que está no Secret `velero-legacy-kopia` (criado durante a investigação, fora do repositório).
Restaurá-los exige o Kopia CLI em um Job isolado, não o Velero.

## Migração para Longhorn (17/11/2026)

Todos os PVCs passaram para Longhorn, e o local-path-provisioner foi removido. Resultados verificados:

| Workload | PVC novo (Longhorn) | Método | Validação |
|---|---|---|---|
| PostgreSQL | cluster `postgres-lh` (PVC `postgres-lh-1`) | restauração do backup Barman no R2 (`bootstrap.recovery`, `serverName postgres`); cluster antigo removido só depois da validação | contagens de linhas idênticas em todas as tabelas de `fast` (13) e `hellnet` (13); backup on-demand do novo cluster concluído em `postgres-lh/` no R2; Service `postgres` aponta para o primário novo |
| Tailscale | `tailscale-state-lh` | cópia com `cp -a` e SHA-256 por arquivo | hashes de `tailscaled.state` e `derpmap` idênticos; log mostra login existente (sem novo cadastro) e estado `Running` |
| Onion | `hs-lh-onion-0` (template `hs-lh`) | cópia com `cp -a` e SHA-256 por arquivo | 3 arquivos (chave privada, pública e `hostname`) idênticos; Tor em `Bootstrapped 100%`; ConfigMap `onion.site` intocado |
| Redpanda | `data-lh-redpanda-0` (10 GiB) | recriação com restauração dos schemas | ver `tools/REDPANDA-SCHEMAS.md` |
| Redis, RabbitMQ, Prometheus, Loki, Tempo, Grafana, Kubescape | PVCs `*-lh` | ver seções anteriores | ver seções anteriores |

Notas operacionais:
- O cluster CNPG mudou de nome (`postgres` → `postgres-lh`), porque dois clusters com o mesmo nome não podem coexistir.
  Os consumidores continuam usando o Service `postgres`. O arquivamento novo fica em `s3://backup/homelab/postgres-barman/postgres-lh/`;
  o caminho antigo `postgres/` foi preservado no R2.
- O `tools/postgres.yml` agora descreve a reconstrução a partir do R2. Um cluster novo **sem** backup precisa de `initdb`
  (o arquivo não serve para esse caso).
- O PVC da chave do Onion foi copiado, não recriado. Se a chave for perdida, o endereço `.onion` muda.

## Recuperação de credenciais (Kopia e PostgreSQL)

**Kopia (repositório dos backups Velero no R2).** A senha vem exclusivamente da chave `repository-password` do Secret
`velero-repo-credentials`, criado por `make velero-repo-secret` a partir de `secrets/kopia-repo-password`. Essa é a
**única cópia local**. Sem ela, os backups do Velero no R2 não podem ser lidos. Procedimento para uma segunda cópia
independente (você executa; nada disso foi feito automaticamente):

1. Guardar o conteúdo do arquivo em um gerenciador de senhas pessoal, como entrada de nota segura. Não colar em chat,
   e-mail ou arquivo do repositório.
2. Ou cifrar com uma chave que você controla e guardar fora deste Mac:
   `age -r <sua-chave-publica> -o kopia-repo-password.age secrets/kopia-repo-password` (depois copiar o `.age` para
   armazenamento fora do Mac; a chave privada `age` também precisa de cópia separada).
3. Verificar a cópia sem exibi-la: decifrar para um arquivo temporário e comparar o hash com o local
   (`shasum -a 256`), depois apagar o temporário.
4. Recuperação em instalação nova: colocar o arquivo em `secrets/kopia-repo-password` (permissão `600`) e rodar
   `make velero-repo-secret`. O alvo não sobrescreve um Secret existente.

**PostgreSQL.** O superusuário fica em `postgres-credentials` (`make postgres-credentials` gera apenas se faltar).
`make postgres-secret` deriva `postgres-superuser` dele. A recuperação de um cluster novo vem do backup Barman no R2
(`tools/postgres.yml`, `bootstrap.recovery`). O valor literal que estava versionado no commit `014f077` ainda autentica:
ver a seção "Plano de rotação da senha do PostgreSQL" abaixo.

**Tailscale.** A auth key vem de `TS_AUTHKEY_FILE` (arquivo fora do git) via `make tailscale-secret`. Sem o alvo, o pod
não tem como se autenticar num nó novo. Com o estado já existente em `tailscale-state-lh`, a chave não é usada.

## Teste de restore do Velero (17/11/2026)

Backup usado: `velero-daily-20261117030001` (Completed, 1856 itens, 0 erros, 22 avisos, todos os namespaces).
Backup Location `default` (bucket `backup`, prefixo `homelab/velero-v2`) em `Available`. Velero 1.18.2, plugin AWS 1.14.4,
Kopia com repositório por namespace (`*-default-kopia`, todos `Ready`).

Procedimento (reproduzível, isolado, sem tocar em produção):
1. Registrar os UIDs dos PVCs de produção.
2. Restore com `includedNamespaces: [observability]`, `includedResources: [persistentvolumeclaims, persistentvolumes]`,
   `namespaceMapping: observability -> restore-test-obs`, `restorePVs: true`. Só PVCs; sem Deployments, para não
   criar um segundo nó Tailscale com a mesma identidade.
3. Conferir DataDownloads (bytes transferidos = totais do backup), PVs novos (não os de produção) e UIDs de produção.
4. Verificar conteúdo: pod read-only com SHA-256 de cada arquivo no volume restaurado e no volume vivo; comparar
   arquivos cuja data de modificação é anterior ao backup.

Resultado: DataDownloads Completed (Tempo 142601/142601 bytes; Loki 27107320/27107320; Prometheus 104789207/104789207).
Tempo: 8 arquivos, 5 de 7 anteriores ao backup idênticos; as 2 diferenças são índices reescritos depois (data de
modificação da versão viva posterior ao backup). Loki: 53 arquivos, 48 de 51 anteriores ao backup idênticos; as 3
diferenças são arquivos removidos depois na compactação. Nenhum arquivo com conteúdo diferente e data anterior ao backup.
Limitação: o Prometheus restaurado teve bytes conferidos, mas não teve hash por arquivo.
Um primeiro restore sem `restorePVs` foi feito e descartado: os volumes saíram **vazios** (sem DataDownload), o que
mostra que `Completed` sozinho não basta.

## Plano de rotação da senha do PostgreSQL (não executado)

O valor de `POSTGRES_PASSWORD` versionado no commit `014f077` é **idêntico** ao atual (verificado por hash, e confirmado
que autentica no primário). Tratar como exposto. Passos, sem execução automática:
1. Gerar a nova senha e atualizar `postgres-credentials` (chave `POSTGRES_PASSWORD`), preservando usuário e banco.
2. Atualizar `postgres-superuser` (tipo `basic-auth`) com a mesma senha; o CNPG reconcilia o superusuário.
3. Confirmar: a senha antiga falha, a nova autentica, `hellnet` e o role de métricas continuam funcionando.
4. Não há `fast-database` no cluster (o alvo `make fast-secrets` cria quando necessário, a partir de `postgres-credentials`).
5. Limpeza do histórico: como o repositório não tem remoto, não há force push. `git filter-repo` reescreve os commits
   locais e invalida os hashes. Só com autorização explícita, e fazer depois da rotação (a senha velha fica inútil).
6. Verificar o arquivo cifrado `.tar.gz.age` do iCloud (`hellnet-backup-20261001-1705`): pode conter o manifest antigo.
   Decifrar só com a sua chave e checar a presença da linha, sem exibir valores.

## Atualização do Kubernetes e do Talos

Procedimento validado no upgrade de 1.37.0 para 1.37.2 (ver `talos/README.md`, seção de upgrade).

## Exceções intencionais e divergências conhecidas

- **PostgreSQL (CNPG), Barman, Tailscale e Onion** estão em Longhorn desde a migração de 17/11/2026 (ver seção
  "Migração para Longhorn"). São identidade e dados que não
  se migram sem procedimento próprio. Não alterar sem uma tarefa específica.
- **Onion** não tem alvo no `Makefile`: os manifests em `onion/` são aplicados manualmente. O ConfigMap vivo
  `onion.site` tem fontes em `binaryData` que o repositório não versiona. `make onion` não existe; não aplicar
  `onion/onion.yml` sem revisar esse ConfigMap.
- **cloudflared**: o NetworkPolicy vivo tem uma regra de egress para `webhook-relay` no namespace `webhook`, que não
  existe mais. O repositório não tem essa regra; `make cloudflared` a removeria. Aceito: a regra não tem destino.
- **Namespace `fast`**: criado pelo script de ACL do Redpanda para os Secrets `fast-kafka-*`. Não há workloads fast no
  cluster. Escopo ignorado nesta fase.
- **Longhorn com 1 réplica**: sem redundância. Aceito.
- **Imagens com tag `latest`**: sem digest, por preferência do usuário.
- **Helm**: os valores versionados batem com os valores aplicados (verificado com `helm get values`) para Cilium,
  Longhorn, Kubescape, Kyverno, Tetragon, Trivy, KEDA, VPA e Argo Rollouts. O Velero tem diferenças só de normalização
  do chart (lista de initContainers e campos padrão do bucket), sem mudança real.
- **Garage**: removido. As rotas HTTP `garage-s3` e `garage-ui` foram apagadas do cluster por não terem backend.
  O comentário de log em `observability/alloy.yml` ainda cita o Garage como exemplo; é só texto.

## Documentos detalhados

- `talos/README.md`: bootstrap e upgrade do Talos e do Kubernetes.
- `tools/REDPANDA-SCHEMAS.md`: Redpanda, Schema Registry, backup, restore e cópia no R2.
- `autoscaling/README.md`: HPA, VPA e KEDA.

## CRDs, APIServices e webhooks (responsáveis)

| Tipo | Quantidade | Responsável |
|---|---|---|
| CRDs | 142 | Helm (Cilium, Longhorn, Kyverno, KEDA, Velero, Kubescape, Trivy, Tetragon, Argo Rollouts, VPA), CNPG e Gateway API via `make crd`, snapshot CRDs via `make longhorn` |
| APIServices agregadas | 3 (`metrics.k8s.io`, `external.metrics.k8s.io`, `spdx.softwarecomposition.kubescape.io`) | metrics-server (`make metrics`), KEDA (Helm), Kubescape (Helm) |
| APIServices locais | 55 | gerenciadas pelo kube-apiserver e pelos CRDs |
| Webhooks | Kyverno, Longhorn, CNPG, cert-manager, KEDA, VPA | os respectivos charts/operadores |

Versões das APIServices: o apiserver precisa estar em `v1.37.2` (ver seção de upgrade). Na versão `v1.37.0`, qualquer leitura de APIService entrava em panic.
