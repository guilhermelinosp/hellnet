# Autoscaling no cluster (HPA + VPA + KEDA)

| Peca | O que faz | Onde |
|---|---|---|
| **HPA** (nativo) | muda o numero de replicas por CPU/memoria (Metrics API) | metrics-server em `kube-system` |
| **VPA** 1.7.1 | muda `requests`/`limits` do pod (recommender, updater, admission controller) | ns `vpa`, `make vpa` |
| **KEDA** 2.21.0 | escala por eventos (cron, Prometheus, Kafka...) e ate **zero**; cria e gere um HPA por ScaledObject | ns `keda`, `make keda` |

`make autoscaling` instala KEDA + VPA e aplica as recomendacoes do VPA dos `fast-*` (modo `Off`: so recomenda, nao mexe em pods).

## Servicos reais (fast)

`kubectl -n fast describe vpa fast-platform` mostra a recomendacao baseada no uso real. Esses VPAs ficam em `updateMode: Off`
de proposito: com 1 replica, `Recreate` evicta o pod (o modo `Auto` esta obsoleto no VPA 1.7) e ha indisponibilidade. Nao combine HPA e VPA no **mesmo** recurso
(CPU/memoria): disputam a mesma metrica.

## Para estudar a seguir

- HPA `behavior` (janelas de estabilizacao, politicas de subida e descida) e metricas customizadas.
- KEDA com Prometheus (`type: prometheus`) e com Kafka/Redpanda: o Redpanda exige SASL, entao use `TriggerAuthentication` apontando
  para um Secret (ver `tools/redpanda-acl.sh`; crie um usuario so de leitura para o KEDA).
- `ScaledJob` (um Job por evento) e `minReplicaCount: 0` com `idleReplicaCount`.
- VPA `resourcePolicy` (`minAllowed`/`maxAllowed`, `controlledResources`) e modos `Initial`/`Recreate`/`InPlaceOrRecreate`.
