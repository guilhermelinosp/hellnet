# Relatorio de recursos do cluster (2026-12-12)

Node `talos-rrj-bis`: 20 CPUs, 64 GB RAM (65551208Ki). Medido com `kubectl top` e `kubectl get pods -o json`.

## Regra
Limite de memoria minimo de 512Mi em todo container que tenha limite; folga proposital (node com 64 GB). Aplicado nos PRs #29, #30 e #31.

## Resultado da auditoria
- Containers com limite de memoria explicito abaixo de 512Mi: **0** (CoreDNS ajustado via `kubectl patch`; o Talos pode reverter).
- Pods fora de `Running`: **0**. Containers com ultimo estado `OOMKilled`: **0**.
- 64 containers sem limite de memoria (Argo CD, cert-manager, Cilium, Hubble, Longhorn, Velero, control plane, Alertmanager, node-exporter, Redis de `tools`). Decisao: manter.
- 57 de 99 containers sem limite de CPU (evita throttling); 42 com limite.

## Node
| | Uso real | Requests | Limits |
|---|---|---|---|
| CPU | 5660m (28%) | 9104m (45%) | 43500m (218%) |
| Memoria | 16150Mi (25%) | 14152Mi (22%) | 52700Mi (83%) |

Limits de memoria somam 83% da RAM (overcommit moderado); se todos os containers chegassem ao limite ao mesmo tempo, haveria pressao no node, o que nao ocorre (uso real 25%).

## Maiores consumidores de memoria
| Container | Uso | Limite | Request |
|---|---|---|---|
| kube-apiserver | 2077Mi | sem limite | 512Mi |
| cassandra | 1333Mi | 2048Mi (65%) | 1024Mi |
| longhorn instance-manager | 891Mi | sem limite | - |
| prometheus | 750Mi | 2048Mi | 512Mi |
| cilium-agent | 746Mi | sem limite | - |
| keycloak | 564Mi | 1536Mi | 1024Mi |
| argocd-application-controller | 423Mi | sem limite | - |
| alloy | 310Mi | 1024Mi | 256Mi |
| keycloak-operator | 303Mi | 512Mi (59%) | 256Mi |
| nextcloud | 246Mi | 4096Mi | 1024Mi |

Nenhum container passa de 70% do limite de memoria; o mais alto e o cassandra (65%). Nenhum passa de 70% do limite de CPU.

## Por namespace (uso)
kube-system 3844Mi/1536m; tools 2057Mi/237m; observability 1793Mi/454m; longhorn-system 1249Mi/936m; identity 963Mi/59m; argocd 926Mi/71m; autoscaling 326Mi/27m; nextcloud 315Mi/244m; cert-manager 259Mi; kyverno 200Mi; argo-events 184Mi; tailscale 179Mi/93m.

## Requests abaixo do uso real
- kube-apiserver: 2077Mi / 1042m contra request 512Mi / 200m (sem limite).
- tailscale: 179Mi / 93m contra request 48Mi / 20m (limite 512Mi / 300m). Sugestao: request 128Mi / 50m.

## Restarts
Quase todos os containers mostram ~26 restarts com motivo `Unknown`: sao os reinicios do node (problema conhecido de reboots), nao OOM. Contadores maiores (hubble-relay 131, csi-provisioner 120, kube-state-metrics 91, argo-rollouts/keda-operator 80) acompanham dependencia do API server durante esses reboots. keycloak tem 4 restarts por `Error`.

## Pendencias
- CoreDNS: 512Mi aplicado so por patch; tornar permanente exige patch na machine config do Talos.
- Containers sem limite: decisao do usuario.
