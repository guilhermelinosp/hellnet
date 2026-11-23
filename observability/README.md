# Observabilidade (Hellnet)

Prometheus standalone (`prom/prometheus`) com descoberta automática por annotations do Kubernetes.
Sem Prometheus Operator: não há ServiceMonitor, PodMonitor nem PrometheusRule.

## Arquitetura

- `observability/prometheus.yml`: ConfigMap `prometheus` (config + regras), Deployment, Service, RBAC e PVC.
- Imagem fixa: `prom/prometheus:v3.16.0`. Para atualizar, troque a tag no Deployment e valide com o passo de validação.
- Jobs de scrape: `kube-state-metrics`, `prometheus`, `redpanda`, `node`, `loki`, `alloy`,
  `kubernetes-cadvisor`, `kubernetes-pods` e `kubernetes-services`.
- Gerenciado pelo ArgoCD (app `observability`, sync automático com self-heal).

## Descoberta automática (convenção para aplicações)

Não é preciso editar o `prometheus.yml` para uma aplicação começar a ser coletada. Basta anotar o Service:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: minha-app
  namespace: minha-namespace
  annotations:
    prometheus.io/scrape: "true"
    prometheus.io/port: "8080"      # porta do endpoint de métricas
    prometheus.io/path: "/metrics"  # opcional, padrão /metrics
spec:
  selector:
    app: minha-app
  ports:
    - name: metrics
      port: 8080
      targetPort: 8080
```

Requisitos da aplicação:
- Expor `/metrics` no formato texto do Prometheus.
- **Enviar o header `Content-Type: text/plain; version=0.0.4`.** O Prometheus 3 recusa o alvo sem ele (`non-compliant scrape target sending blank Content-Type`).
- Não expor o endpoint publicamente (ele fica acessível só dentro do cluster, sem rota no Gateway).

### Aplicações Go

Use a biblioteca oficial `github.com/prometheus/client_golang`. Ela já envia o `Content-Type` correto:

```go
import (
    "net/http"
    "github.com/prometheus/client_golang/prometheus/promhttp"
)

mux := http.NewServeMux()
mux.Handle("/metrics", promhttp.Handler())
// porta 8080 deve ser a mesma do prometheus.io/port
```

Evite labels de alta cardinalidade (IDs, e-mails, URLs completas).

## Regras de alerta

As regras ficam no próprio ConfigMap `prometheus`, uma chave por domínio. O `rule_files` carrega `/etc/prometheus/*.rules.yml`:

- `kubernetes.rules.yml`: `PodCrashLooping`, `PodNotReady`, `DeploymentReplicasDown`, `PodOOMKilled`.
- `nodes.rules.yml`: `NodeCPUHigh`, `NodeMemoryHigh`, `NodeFilesystemLow`.
- `prometheus.rules.yml`: `TargetDown`.

Para adicionar uma regra: edite a chave do domínio correspondente (ou crie uma nova chave `<dominio>.rules.yml`), faça commit e aguarde o sync do ArgoCD. Depois reinicie o Prometheus (ver validação).

Ainda **não cobertas**, porque as métricas não são coletadas: Longhorn (volume degradado), Cilium, API Server indisponível e espaço em PVC (`kubelet_volume_stats_*`). Só criar essas regras depois de adicionar o scrape correspondente.

## Validação

```sh
# Pods e versão da imagem
kubectl -n observability get pods -l app=prometheus
kubectl -n observability get deploy prometheus -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'

# Regras carregadas (sem lastError)
P=$(kubectl -n observability get pod -l app=prometheus -o name | cut -d/ -f2)
kubectl -n observability exec $P -- wget -qO- 'http://localhost:9090/api/v1/rules' | grep -oE '"name":"[a-z]+","file":"[^"]+"'

# Targets: contar os que estão down
kubectl -n observability exec $P -- wget -qO- 'http://localhost:9090/api/v1/query?query=count(up==0)'

# Sincronização do ArgoCD
kubectl -n argocd get application observability -o custom-columns=SYNC:.status.sync.status,HEALTH:.status.health.status
```

Critérios de aceite:
- `kubectl get deploy prometheus` mostra `v3.16.0` e pod `1/1`.
- Os três grupos de regra aparecem em `/api/v1/rules`, sem erro de carregamento.
- Uma aplicação nova com as annotations aparece em `kubernetes-services` com `up == 1`, sem target duplicado.
- O app `observability` do ArgoCD está `Synced` e `Healthy`.

## Rollback

- **Versão do Prometheus:** reverter o commit que alterou a tag da imagem e aguardar o sync, ou alterar a tag manualmente para a anterior e fazer `kubectl -n observability rollout restart deploy/prometheus`.
- **Regras:** reverter o commit do domínio afetado. Depois, `rollout restart` no Prometheus.
- **Descoberta:** remover a annotation `prometheus.io/scrape` do Service da aplicação. O target sai na próxima descoberta.
- **Config inteira:** `git revert` do commit em `observability/prometheus.yml`, sync do ArgoCD e `rollout restart`.

Para reiniciar após qualquer mudança no ConfigMap (o Prometheus não recarrega sozinho):
`kubectl -n observability rollout restart deploy/prometheus`.

## Testes de regras

`observability/tests/alerts_test.yml` testa a lógica dos alertas com séries sintéticas, sem alterar o cluster.
Como o pod do Prometheus já tem o `promtool`, rode:

```sh
P=$(kubectl -n observability get pod -l app=prometheus -o name | cut -d/ -f2)
kubectl -n observability cp observability/tests/alerts_test.yml $P:/tmp/alerts_test.yml
kubectl -n observability exec $P -- promtool test rules /tmp/alerts_test.yml
kubectl -n observability exec $P -- rm -f /tmp/alerts_test.yml
```

Resultado esperado: `SUCCESS`. Esse teste valida a regra, não a métrica real de um volume degradado.
