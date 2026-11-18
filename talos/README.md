# Talos hellnet (bare metal 192.168.1.2)

Cluster single-node control plane, disco `/dev/nvme0n1`, Talos v1.14.1, Kubernetes v1.37.2, Cilium 1.19.5.

## Bootstrap de um cluster novo

```sh
talosctl gen config hellnet https://192.168.1.2:6443 --install-disk /dev/nvme0n1 --output ~/.talos/hellnet
talosctl apply-config --insecure --nodes 192.168.1.2 --file ~/.talos/hellnet/controlplane.yaml
cp ~/.talos/hellnet/talosconfig ~/.talos/talosconfig && talosctl config endpoint 192.168.1.2
talosctl -n 192.168.1.2 bootstrap
talosctl -n 192.168.1.2 kubeconfig ~/.kube/hellnet --force
cd .. && make up          # CNI, storage, addons, TLS, gateway
make cloudflare CF_API_TOKEN=cfut_xxx   # Zone:Read + DNS:Edit em hellnet.com.br
cloudflared/set-token.sh  # token do tunel `webhook`
make cloudflared registry dns
```

## Arquivos

| Arquivo | Para que serve |
|---|---|
| `machine-patch.yaml` | remove os documentos `KubeProxyConfig` e `KubeFlannelCNIConfig` (CNI externo, sem kube-proxy) |
| `registry-patch.yaml` | nome DNS interno `registry.hellnet.com.br` no `/etc/hosts` do nó (`extraHostEntries`) + mirror http no containerd |
| `../helm/cilium-values.yaml` | valores do Cilium: NIC `enp129s0`, KubePrism `localhost:7445`, sem `SYS_MODULE` |

## Atualização do Kubernetes (validada em 1.37.0 -> 1.37.2)

1. Verificar a versão atual e a compatibilidade do Talos: `talosctl version` e `talosctl upgrade-k8s --to <versao> --dry-run`
   (o dry-run pode pré-baixar imagens no nó; isso não altera o cluster).
2. Ponto de retorno: `make backup` (snapshot do etcd em `~/.talos/backups`, 0600). Não copiar esse diretório para lugar nenhum.
3. Atualizar: `talosctl upgrade-k8s --to <versao>` (control plane; no nó único a API fica indisponível por alguns minutos).
4. Validar:
   - `kubectl get --raw /version` mostra a versão nova e `goVersion`;
   - `kubectl get --raw /readyz` retorna `ok`;
   - GET de cada APIService (`kubectl get apiservice <nome> -o name`) e `kubectl get --raw /apis/apiregistration.k8s.io/v1/apiservices`;
   - `kubectl -n kube-system logs kube-apiserver-<no> --since=10m | grep -c "apiserver panic"` deve dar 0;
   - releases Helm com APIService (KEDA, Kyverno, Kubescape) devem atualizar sem erro.
5. Reversão: `talosctl upgrade-k8s --to <versao-anterior>`. Se o etcd for afetado, restaurar pelo snapshot.

Histórico: o apiserver v1.37.0 entrava em panic (`reflect: Field index out of range`) ao servir qualquer APIService.
A versão 1.37.2 eliminou o panic; a causa exata não foi identificada no binário.

## Diferenças que importam no Talos

- O containerd do nó **não usa o CoreDNS**: nomes de registry precisam resolver pelo `/etc/hosts` do próprio nó (`extraHostEntries`). Por isso os manifests usam `registry.hellnet.com.br:5000`, e não um IP.
- PodSecurity `baseline` por padrão: `kube-system`, `observability` e `longhorn-system` ficam `privileged`.
- `SYS_MODULE` não é permitida: o Cilium roda sem ela.
- O nó é amd64; o Mac (Finch) é arm64. Imagens locais precisam de build `linux/amd64` (`make fast`).
- O dnsmasq local resolve `*.hellnet.com.br` para o nó. Para testar o caminho público do tunel use `dig @1.1.1.1` + `curl --resolve`.
- O Cilium mantém uma cópia do certificado (`kube-system/kube-system-hellnet`); se ela não atualizar após a renovação: `kubectl -n kube-system rollout restart deploy/cilium-operator`.
- O Gateway aparece com `Programmed False` e sem endereço (`waiting for address`); o tráfego funciona mesmo assim.

## Backup

`make backup` grava o snapshot do etcd e `~/.talos/hellnet` + `talosconfig` em `~/.talos/backups` (0600).
Sem o `talosconfig` não há como administrar o nó: guarde uma cópia fora desta máquina.

## Acesso a postgres, redis e kafka

Os serviços do namespace `tools` não são expostos na LAN; o acesso é por port-forward em `localhost`:

```sh
make forward       # postgres 5432, redis 6379, kafka 9092, schema-registry 8081
make forward-stop
```

- Rode no terminal. Não persiste após reiniciar o Mac.
- Não use LaunchAgents: o `kubectl` rodando pelo launchd falha com `no route to host 192.168.1.2:6443`.
- Kafka só funciona em `localhost:9092` (o broker anuncia `127.0.0.1:9092` no listener externo).
- Senha do Postgres: secret `tools/postgres-credentials`.

## Cópia fora do Mac (iCloud Drive, criptografada)

Arquivo: `~/Library/Mobile Documents/com~apple~CloudDocs/hellnet-backup/hellnet-backup-<data>.tar.gz.age`
(etcd + `~/.talos/hellnet` + `talosconfig`). Criptografado com `age`; o recipient público fica em
`~/.talos/backups/age-recipient.txt`. A **chave privada não está no disco**: guarde-a no gerenciador de senhas.

Restaurar: salve a chave em `id.txt` e rode `age -d -i id.txt hellnet-backup-<data>.tar.gz.age | tar xz`.
Para gerar uma nova cópia: `make backup`, depois repetir `age -r $(cat ~/.talos/backups/age-recipient.txt) -o <saida>.age <tar.gz>`
(neste Mac `ls` é alias do `eza`: use `/bin/ls` em scripts).

## fast (Argo CD)

Os 3 repositórios (`fast-platform`, `fast-listeners`, `fast-sockets`) são Applications do Argo CD em `argocd/fast.yaml`,
sem manifests nos repositórios: o chart genérico `hellnet-service` (repositório `hellnet-charts`) recebe os valores de cada um
e as imagens vêm do GHCR (as publicadas pelo pipeline de cada repositório). A sincronização é **manual**.

```bash
make fast-secrets   # secret fast-database (ns fast)
make fast-apps      # cria as 3 Applications (exige o chart publicado)
make fast-test      # smoke test pelo DNS interno
```

## argocd CLI

O `argocd` roda em modo `--core` (sem login, direto pela API do Kubernetes) por um invólucro em `~/.local/bin/argocd`, que passa
`--kube-context hellnet-argocd` (contexto do `kubectl` já no namespace `argocd`, para não mudar o namespace padrão).

```bash
argocd app list
argocd app diff fast-platform      # o que seria implantado
argocd app sync fast-platform      # implanta (a sincronização é manual)
```

O modo servidor (`--server argocd.hellnet.com.br --grpc-web`) não funciona: o `argocd-server` em modo `insecure`, atrás do
Gateway HTTP/1.1, responde `404`/`grpc-status 12` ao gRPC-web (a API REST responde normal). Alternativa sem Gateway:
`/opt/homebrew/bin/argocd --port-forward --port-forward-namespace argocd --plaintext app list`.

