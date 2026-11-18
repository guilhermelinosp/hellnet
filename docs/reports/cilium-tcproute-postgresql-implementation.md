# Relatório técnico: PostgreSQL via Cilium Gateway API TCPRoute

Data da auditoria: 2026-11-17
Escopo: reconstrução da operação, estado real comprovado e pendências.
Natureza: documentação. Nenhuma configuração de infraestrutura foi alterada para produzir este relatório.

Legenda de classificação:

- **CONFIRMADO**: evidência direta disponível (saída de comando, teste executado).
- **PROVÁVEL**: inferência a partir das evidências.
- **PENDENTE**: ação ainda necessária.
- **NÃO TESTADO**: não há comprovação.
- **FALHOU**: teste executado sem sucesso.

---

## Sumário

1. [Resumo executivo](#1-resumo-executivo)
2. [Objetivo e arquitetura pretendida](#2-objetivo-e-arquitetura-pretendida)
3. [Linha do tempo](#3-linha-do-tempo)
4. [Investigação técnica do Cilium 1.20.5](#4-investigação-técnica-do-cilium-1205)
5. [Decisão arquitetural](#5-decisão-arquitetural)
6. [Implementação e arquivos](#6-implementação-e-arquivos)
7. [Validação e testes](#7-validação-e-testes)
8. [DNS](#8-dns)
9. [Tailscale](#9-tailscale)
10. [TLS e certificados do PostgreSQL](#10-tls-e-certificados-do-postgresql)
11. [Estado final da infraestrutura](#11-estado-final-da-infraestrutura)
12. [Rollback](#12-rollback)
13. [Pendências e recomendações](#13-pendências-e-recomendações)
14. [Diagrama da arquitetura](#14-diagrama-da-arquitetura)
15. [Divergências entre fontes](#15-divergências-entre-fontes)
16. [Comandos de diagnóstico](#16-comandos-de-diagnóstico)

---

## 1. Resumo executivo

- O PostgreSQL (`tools/postgres-lh-rw:5432`, CloudNativePG) está **acessível em `192.168.1.254:5432`** por um TCPRoute nativo do Cilium Gateway API. **CONFIRMADO** pelo `psql` com TLS a partir do Mac.
- O encaminhamento TCP é feito pelo datapath L4/eBPF do Cilium, sem Envoy. **CONFIRMADO** por `cilium-dbg service list`.
- Não há NodePort alocado para a porta 5432. **CONFIRMADO**.
- Os listeners HTTP (80) e HTTPS (443) do mesmo Gateway continuam respondendo nos dois endereços, `192.168.1.2` e `192.168.1.254`, com os mesmos códigos de resposta da linha de base. **CONFIRMADO** no teste da migração.
- O nome `postgres.hellnet.com.br` resolve para `192.168.1.254` **na rede local** (dnsmasq do Mac) e **na tailnet** (dnsmasq do `oci-arm-1`). **CONFIRMADO** para o Mac na LAN. **Na tailnet, NÃO TESTADO** neste relatório, porque o Tailscale está parado no Mac.
- A validação `verify-full` **falha**: o certificado do PostgreSQL não tem `postgres.hellnet.com.br` no SAN. **FALHOU**. Use `sslmode=require` ou `verify-ca`.
- A aprovação da rota `192.168.1.254/32` no painel do Tailscale **não foi comprovada**. **PENDENTE**.
- As alterações **não estão commitadas**. **PENDENTE** (decisão do usuário).

---

## 2. Objetivo e arquitetura pretendida

Objetivo original: disponibilizar PostgreSQL em `postgres.hellnet.com.br:5432`.

| Item | Valor |
|---|---|
| Backend | Service `tools/postgres-lh-rw`, porta 5432 |
| Gateway | `kube-system/hellnet` |
| Cilium | 1.20.5 (Helm release `cilium`, namespace `kube-system`) |
| IP do Gateway | `192.168.1.254` (LoadBalancer via LB-IPAM) |

Arquitetura pretendida:

```text
Cliente
  |
  v
postgres.hellnet.com.br:5432
  |  (DNS: dnsmasq local na LAN; oci-arm-1 via tailnet)
  v
192.168.1.254:5432
  |  (L2/ARP na LAN, ou rota Tailscale 192.168.1.254/32 via subnet router)
  v
Cilium Gateway hellnet (listener postgres, TCP 5432)
  |
  v
TCPRoute tools/postgres (datapath L4/eBPF)
  |
  v
postgres-lh-rw.tools:5432 -> pod postgres-lh-1 (10.244.0.251:5432)
  |
  v
PostgreSQL 
```

### Requisitos originais e flexibilizações

| Requisito original | Status |
|---|---|
| Sem LoadBalancer, NodePort, VIP, LB-IPAM ou L2 | **Flexibilizado** pelo usuário, na alternativa A: LoadBalancer dedicado `192.168.1.254/32` com LB-IPAM e L2 restritos a esse IP |
| Sem Tailscale Operator | Mantido |
| Sem proxy TCP manual, hostPort, iptables/nftables manuais, port-forward | Mantido |
| Sem CiliumEnvoyConfig como substituto de TCPRoute | Mantido |
| Não alterar PostgreSQL, CNPG, roles, Secrets, certificados ou `pg_hba` | Mantido nesta operação. A correção do SAN continua pendente e não foi feita |
| Alterar DNS apenas no registro autorizado | Mantido: somente `postgres.hellnet.com.br` foi alterado |
| Preservar HTTP/HTTPS e HTTPRoutes | Mantido |
| Não expor senhas, tokens ou CA nos relatórios | Mantido |
| Downtime aceitável | Autorizado pelo usuário |
| Sem commits automáticos | Mantido |

---

## 3. Linha do tempo

### Etapa 1: investigação inicial

- Cilium 1.20.5 com `gatewayAPI.hostNetwork.enabled: true`. **CONFIRMADO** no `cilium.yml` original.
- Gateway `hellnet` com listeners `http` (80) e `https` (443, TLS Terminate com secret `hellnet`). **CONFIRMADO**.
- HTTPRoutes existentes: `hellnet-redirect` (HTTP para HTTPS, 308) e `argocd`. **CONFIRMADO** em `gateway.yml`.
- PostgreSQL: CloudNativePG `postgres-lh`, 1 instância, primário `postgres-lh-1`. **CONFIRMADO**.
- DNS inicial: `postgres.hellnet.com.br` e os subdomínios apontavam para `192.168.1.2`. **CONFIRMADO** pelo resolvedor do `oci-arm-1`.
- Estratégia inicial: Gateway com `hostNetwork`. Essa configuração **desabilita TCPRoute para todas as Gateways**, como detalhado na seção 4. **CONFIRMADO** no código-fonte.

### Etapa 2: primeiras tentativas

Ordem dos eventos registrados na sessão:

1. **Primeira migração com LoadBalancer.** Foi criado um Service LoadBalancer para a porta 5432. O Cilium alocou automaticamente um **NodePort** (`30284`), o que expôs o PostgreSQL na LAN em `192.168.1.2:30284`. **Risco confirmado e não planejado.**
2. **Rollback da primeira migração.** Foram removidos TCPRoute, listener, `addresses`, pool e L2. O Helm voltou da revisão 9 para a 11 (`helm rollback`), o operador do Cilium foi reiniciado e a rota `TS_ROUTES` foi revertida. **Executado.**
3. **Descoberta da causa do NodePort.** Com `allocateLoadBalancerNodePorts` em `true` (padrão do Kubernetes), todo LoadBalancer ganha NodePorts. **CONFIRMADO**.
4. **Tentativa de deletar o Service gerenciado.** O Service `cilium-gateway-hellnet` tem ownerReference da Gateway. Ao ser deletado, o Cilium o recriou como **NodePort**, até o restart do operador. **CONFIRMADO**.
5. **Restart do operador.** O `cilium-operator` lê o flag `hostNetwork` apenas na inicialização. Após mudar a configuração, foi necessário reiniciar o operador para ele criar o Service como LoadBalancer. **CONFIRMADO**.
6. **Verify-full falhou.** Nessa etapa, o teste TLS com hostname falhou por causa do SAN. **FALHOU** (ver seção 10).

### Etapa 3: investigação do código do Cilium 1.20.5

Detalhada na seção 4. Principais achados: `tcpUDPRouteSupport := !hostNetworkEnabled` (bloqueio global) e a inexistência de `CiliumGatewayL4Config`.

### Etapa 4: decisão arquitetural

Alternativa A, escolhida pelo usuário, detalhada na seção 5.

### Etapa 5: implementação

Ordem registrada na sessão:

1. Criação de `gateway-lb.yml` (pool, L2, `CiliumGatewayClassConfig`). Aplicado.
2. Patch da GatewayClass `cilium` com `parametersRef`, apontando para `CiliumGatewayClassConfig hellnet`. Aplicado. **Drift documentado** (seção 6).
3. Helm `cilium` com `gatewayAPI.hostNetwork.enabled: false`. Upgrade para a revisão 12. **CONFIRMADO**.
4. Gateway `hellnet` com `spec.addresses: 192.168.1.254` e listener `postgres` (TCP 5432). Aplicado.
5. TCPRoute `tools/postgres`. Aplicado. **Accepted e ResolvedRefs**.
6. `TS_ROUTES` atualizado no deployment do Tailscale para incluir `192.168.1.254/32`. Aplicado. **CONFIRMADO** pelo deployment.
7. DNS do `oci-arm-1` (dnsmasq), linha `postgres.hellnet.com.br`. Aplicado com backup. **CONFIRMADO**.
8. DNS do Mac (dnsmasq do Homebrew), linha `postgres.hellnet.com.br`. Aplicado com backup, dnsmasq reiniciado. **CONFIRMADO**.

### Etapa 6: validação

Seção 7.

---

## 4. Investigação técnica do Cilium 1.20.5

Achados do código-fonte da tag `v1.20.5`:

- **`hostNetwork` e TCPRoute.** Em `operator/pkg/gateway-api/gateway.go`, `tcpUDPRouteSupport := !hostNetworkEnabled`. É um bool global, do reconciliador único. Com `hostNetwork` ligado, **TCPRoute fica desabilitado para todas as Gateways**. **CONFIRMADO** no código.
- **`CiliumGatewayClassConfig`.** O campo `spec.service.type` aceita `LoadBalancer` e `NodePort`. Não aceita `ClusterIP`. `allocateLoadBalancerNodePorts` existe. Não há `externalIPs`. **CONFIRMADO** no código.
- **`spec.addresses`.** O Cilium apenas reflete o endereço no `status.addresses` a partir do ingress do LoadBalancer. Não atribui IP por conta própria. **CONFIRMADO** no código.
- **Papel do LoadBalancer.** O IP do frontend vem do LB-IPAM (pool `gateway-hellnet`), anunciado por L2. **CONFIRMADO** pelo estado do cluster.
- **`allocateLoadBalancerNodePorts`.** Com `true`, o Kubernetes aloca NodePorts. Com `false`, nenhum é alocado. **CONFIRMADO** pelo estado (`nodePort` vazio).
- **Datapath L4/eBPF.** O `cilium service list` mostra `192.168.1.254:5432 LoadBalancer => 10.244.0.251:5432 (active)`. Não há listener no Envoy para essa porta. **CONFIRMADO**.
- **EndpointSlice da Gateway.** Criado e mantido pelo `cilium-operator`, com ownerReference na Gateway e annotation `gateway.cilium.io/backend-service: tools/postgres-lh-rw`. **CONFIRMADO**.
- **`CiliumGatewayL4Config`.** Não existe na versão 1.20.5, conforme a investigação. **CONFIRMADO**.

### Por que a ausência de listener TCP no Envoy não significa TCPRoute quebrado

O encaminhamento de TCPRoute, com `hostNetwork` desligado, usa o datapath eBPF do próprio Cilium. O Envoy cuida de HTTP e HTTPS. Por isso, `cilium-envoy` não tem listener na porta 5432 e isso é o comportamento esperado. A prova do funcionamento é o `psql` que conecta e o datapath que mostra o backend ativo. **CONFIRMADO**.

---

## 5. Decisão arquitetural

Alternativa A, autorizada pelo usuário:

| Elemento | Motivo |
|---|---|
| TCPRoute nativo do Cilium | Único caminho para TCP sem proxy manual, sem CiliumEnvoyConfig e sem hostPort |
| `hostNetwork` desligado | Exigido pelo código: com ele ligado, TCPRoute não funciona |
| LoadBalancer dedicado `192.168.1.254` | Necessário para ter um IP separado do nó, que continua servindo HTTP/HTTPS |
| LB-IPAM restrito a `/32` | Garante que só esse IP é atribuído, sem abrir pool |
| L2 announcements na `enp129s0` | Anuncia o IP na LAN por ARP, sem BGP |
| `allocateLoadBalancerNodePorts: false` | Evita a repetição do NodePort não planejado |
| Listeners HTTP/HTTPS preservados | Requisito explícito |
| Rota Tailscale `192.168.1.254/32` | Permite acesso pela tailnet. O IP `192.168.1.2/32` foi mantido |

Flexibilizações registradas: LoadBalancer e L2 foram aceitos apenas para o IP `192.168.1.254/32`. NodePort ficou proibido na prática, e o `CiliumGatewayClassConfig` garante isso.

---

## 6. Implementação e arquivos

Caminho base: `~/.talos/cluster/`. Repositório git presente, branch `main`, sem remoto verificado.

### `gateway-lb.yml` (novo, não rastreado pelo git)

- **Antes:** não existia.
- **Conteúdo:** `CiliumLoadBalancerIPPool/gateway-hellnet` (`192.168.1.254/32`, `serviceSelector` por `io.cilium.gateway/owning-gateway=hellnet`); `CiliumL2AnnouncementPolicy/gateway-hellnet` (interface `^enp129s0$`, `nodeSelector` `kubernetes.io/hostname=talos-rrj-bis`, `loadBalancerIPs: true`); `CiliumGatewayClassConfig/hellnet` em `kube-system` (`service.type: LoadBalancer`, `allocateLoadBalancerNodePorts: false`).
- **Por que:** controla o IP, o anúncio ARP e o tipo do Service da Gateway.
- **Persistido:** sim, no arquivo. **Não commitado**.

### `gateway.yml`

- **Antes:** Gateway com listeners `http` e `https`, HTTPRoutes `hellnet-redirect` e `argocd`, ClusterIssuer `letsencrypt`, Certificate `hellnet`.
- **Modificado:** comentário do cabeçalho corrigido (citava hostPort).
- **Adicionado:** `spec.addresses: 192.168.1.254`; listener `postgres` (TCP 5432, `allowedRoutes` do namespace `tools` por seletor, `kinds: TCPRoute`); TCPRoute `tools/postgres` (`parentRef` hellnet/postgres, `backendRef` `postgres-lh-rw:5432`).
- **Preservado:** ClusterIssuer, Certificate, listeners HTTP/HTTPS e HTTPRoutes.
- **Persistido:** sim, no arquivo. Modificado, **não commitado**.

### `cilium.yml`

- **Modificado:** `gatewayAPI.hostNetwork.enabled: true` para `false`; `gatewayAPI.useRemoteAddress: false`; `envoy.log.accessLogEnabled: false`; comentário L2 obsoleto removido.
- **Persistido:** sim. Modificado, **não commitado**.
- **Verificação:** render do chart 1.20.5 validado com `gateway-api-hostnetwork-enabled "false"`.

### `tailscale/tailscale.yaml`

- **Modificado:** `TS_ROUTES` de `192.168.1.2/32` para `192.168.1.2/32,192.168.1.254/32`.
- **Persistido:** sim. Modificado, **não commitado**.
- **Aplicado no cluster:** sim. Confirmado: `192.168.1.2/32,192.168.1.254/32`.

### `Makefile`

- **Alvo `crd`:** Gateway API `standard-install` v1.6.3, sem TLSRoute experimental.
- **Alvo `cilium`:** versão 1.20.5.
- **Alvo `gateway`:** aplica `gateway-lb.yml`, faz o patch do `parametersRef` na GatewayClass e aplica `gateway.yml`.
- **Alvo `pihole`:** removido. Não há mais referências.
- **Observação:** o `Makefile` também foi alterado por fora desta sessão. Foi mantido como está.
- **Persistido:** sim. Modificado, **não commitado**.

### Alterações no cluster que não estão no repositório

| Alteração | Onde | Repositório |
|---|---|---|
| `parametersRef` na GatewayClass `cilium` | Cluster | Documentado no alvo `gateway` do Makefile. O chart não gera esse campo (**drift**) |
| Helm revisão 12 | Cluster | Refletido em `cilium.yml` |
| Linha `postgres.hellnet.com.br` no dnsmasq do `oci-arm-1` | `oci-arm-1` | **Não registrado** no repositório |
| Linha `postgres.hellnet.com.br` no dnsmasq do Mac | Mac | **Não registrado** no repositório |
| Backups de dnsmasq | Mac e `oci-arm-1` | Não registrados. Não removidos |

### Estado do git (leitura)

Branch `main`. Além das alterações desta operação, há muitas outras pendências não relacionadas: `kind.yml` deletado, `talos/*` modificado ou deletado, arquivos de observability modificados, `redpanda-register-schemas.sh` deletado e diretórios não rastreados (`argocd/`, `fast/`, `backup/` e outros). **CONFIRMADO**. Essas pendências **não** foram causadas por esta operação e precisam de decisão separada.

---

## 7. Validação e testes

### Control plane

| Teste | Resultado | Estado |
|---|---|---|
| Gateway `Accepted` | True | CONFIRMADO |
| Gateway `Programmed` | True | CONFIRMADO |
| Gateway `status.addresses` | `192.168.1.254` | CONFIRMADO |
| Listener `http` (80) | Accepted e Programmed | CONFIRMADO no teste da migração |
| Listener `https` (443) | Accepted e Programmed | CONFIRMADO no teste da migração |
| Listener `postgres` (TCP 5432) | Accepted e Programmed | CONFIRMADO no teste da migração |
| TCPRoute `Accepted` | True (reason `Accepted`) | CONFIRMADO |
| TCPRoute `ResolvedRefs` | True | CONFIRMADO |
| Backend Service `postgres-lh-rw` | Existe e aponta para `postgres-lh-1` | CONFIRMADO |

### Datapath

| Teste | Resultado | Estado |
|---|---|---|
| Frontend `192.168.1.254:5432` (LoadBalancer) | Presente em `cilium-dbg service list` | CONFIRMADO |
| Backend ativo | `10.244.0.251:5432` (pod `postgres-lh-1`) | CONFIRMADO |
| EndpointSlice da Gateway | Owner Gateway, annotation `backend-service` | CONFIRMADO |
| NodePorts | Nenhum (`allocateLoadBalancerNodePorts: false`) | CONFIRMADO |
| Caminho L4/eBPF | Sem listener TCP no Envoy, backend direto | CONFIRMADO |

### PostgreSQL

| Teste | Resultado | Estado |
|---|---|---|
| TCP `192.168.1.254:5432` a partir do Mac (LAN) | Aberta | CONFIRMADO (2026-11-17) |
| TCP `192.168.1.2:5432` | Fechada, esperado | CONFIRMADO |
| `SELECT 1` pelo IP, com TLS, do Mac | Retornou `1`, usuário `hellnet`, `ssl=t` | CONFIRMADO |
| `SELECT 1` pelo nome `postgres.hellnet.com.br`, `sslmode=require` | Retornou `1` | CONFIRMADO (após o dnsmasq do Mac ser reiniciado) |
| Conexão a partir da tailnet, fora da LAN | Não executada. Tailscale parado no Mac | **NÃO TESTADO** |

### HTTP/HTTPS

| Teste | Resultado | Estado |
|---|---|---|
| `https` nos nove hosts, via `192.168.1.2` | Igual à linha de base | CONFIRMADO na migração |
| `https` nos nove hosts, via `192.168.1.254` | Igual à linha de base | CONFIRMADO na migração |
| `http` 80 redireciona para HTTPS com 308 | Confirmado | CONFIRMADO na migração |
| Testes pelo hostname via Cloudflare Tunnel | Não verificado, configuração fora do cluster | NÃO TESTADO |

Observação: o teste acima foi feito pelo IP com o cabeçalho `Host` correto. Os testes pelo nome, via DNS, só foram feitos para o `argocd`, que resolve para `192.168.1.2`.

Teste deste relatório (2026-11-17, leitura): `argocd.hellnet.com.br` resolve para `192.168.1.2` no Mac. `postgres.hellnet.com.br` resolve para `192.168.1.254`.

---

## 8. DNS

### DNS original

- Todos os subdomínios `*.hellnet.com.br` apontavam para `192.168.1.2`. **CONFIRMADO**, via dnsmasq do `oci-arm-1` com `address=/.hellnet.com.br/192.168.1.2`.
- O apex `hellnet.com.br` tinha uma entrada no `/etc/hosts` do Mac apontando para um IP público do Cloudflare. **CONFIRMADO**. Essa entrada não afeta os subdomínios, mas sobrescreve o apex no Mac, mesmo na LAN.

### Split DNS do Tailscale

- MagicDNS em `100.100.100.100`. **CONFIRMADO**.
- Regra de split: `hellnet.com.br` vai para `100.77.208.104`, que é o `oci-arm-1`. **CONFIRMADO** em `tailscale dns status` na sessão.
- O `oci-arm-1` roda dnsmasq 2.91, escutando em `100.77.208.104`. **CONFIRMADO** (CHAOS `version.bind` e `listen-address` no arquivo).
- Papel do dnsmasq do `oci-arm-1`: responder os nomes `hellnet` para clientes da tailnet, sem depender do Mac. **PROVÁVEL**. Não consultei o painel do Tailscale para confirmar o motivo original da escolha.
- Resolução e conectividade são coisas diferentes. Resolver o nome para `192.168.1.254` não garante que o IP seja alcançável. Para a tailnet, o IP é alcançável pela rota anunciada (seção 9).

### DNS local do Mac

- O dnsmasq do Homebrew escuta em `127.0.0.1:53` e atende `hellnet.com.br`. **CONFIRMADO** pelo `scutil --dns` (resolver #10 com `nameserver 127.0.0.1`).
- Arquivo: `/opt/homebrew/etc/dnsmasq.d/hellnet.conf`. Conteúdo atual:
  - `address=/hellnet.com.br/192.168.1.2`
  - `listen-address=127.0.0.1`
  - `address=/postgres.hellnet.com.br/192.168.1.254` (**adicionada nesta operação**)
- Backup criado: `hellnet.conf.bak-20261117-173754`. **CONFIRMADO**.
- O processo foi reiniciado pelo usuário. Confirmado pelo `lstart` de 17/11 17:39. **CONFIRMADO**.
- Não consegui ler `/etc/resolver` (permissão negada). A origem exata do resolver #10 **NÃO CONFIRMADA**.
- Diferença entre os dois resolvedores: o dnsmasq do Mac é local e só funciona no Mac. O `oci-arm-1` atende a tailnet inteira.

### Resultados DNS comprovados

| Consulta | Resultado | Fonte |
|---|---|---|
| `postgres.hellnet.com.br` pelo resolvedor do sistema no Mac | `192.168.1.254` | CONFIRMADO, após reinício do dnsmasq local |
| `argocd.hellnet.com.br` pelo resolvedor do sistema no Mac | `192.168.1.2` | CONFIRMADO |
| `postgres.hellnet.com.br` no `oci-arm-1` | `192.168.1.254` | CONFIRMADO (leitura do arquivo e consulta) |
| `postgres.hellnet.com.br` pelo MagicDNS | Timeout, porque o Tailscale está parado | CONFIRMADO. Resultado atual, não representa o estado normal |

Não declare que a resolução pela tailnet foi validada. O teste depende do Tailscale estar ligado.

---

## 9. Tailscale

Quatro estados que não são equivalentes:

| Estado | Situação | Estado de comprovação |
|---|---|---|
| Rota **anunciada** | O subnet router anuncia `192.168.1.2/32,192.168.1.254/32` | CONFIRMADO pelo `TS_ROUTES` no deployment |
| Rota **aprovada** | Aprovação manual no painel | **NÃO CONFIRMADO**. O Tailscale está parado no Mac, e a aprovação não foi verificada no painel |
| Rota **disponível para o cliente** | Cliente com o Tailscale ligado recebe a rota | **NÃO TESTADO** |
| Conexão PostgreSQL pela tailnet | `psql` fora da LAN | **NÃO TESTADO** |

- **Configuração anterior de `TS_ROUTES`:** `192.168.1.2/32`. **CONFIRMADO** no histórico.
- **Configuração atual:** `192.168.1.2/32,192.168.1.254/32`. **CONFIRMADO** no cluster.
- **Testes efetivamente realizados:** a rota foi verificada como anunciada pelo subnet router, e o IP foi testado pela LAN. **Nenhum teste pela tailnet foi executado**.
- **Pendências:** aprovar a rota no painel e testar fora da LAN. **PENDENTE**.

---

## 10. TLS e certificados do PostgreSQL

Testes realizados:

| Modo | Resultado | Estado |
|---|---|---|
| `sslmode=require` pelo IP | Conecta, `ssl=t` | CONFIRMADO |
| `sslmode=require` pelo nome | Conecta | CONFIRMADO |
| `sslmode=verify-ca` pelo IP | Conecta, cadeia validada | CONFIRMADO |
| `sslmode=verify-full` pelo nome | **Falha**: certificado sem `postgres.hellnet.com.br` no SAN | **FALHOU** |

Mensagem de erro, sem dados sensíveis: o certificado do servidor é para `postgres-lh-rw` (e mais 11 nomes), não para `postgres.hellnet.com.br`.

**Causa:** o certificado é emitido pelo CloudNativePG e inclui apenas os nomes `postgres-lh-rw`, `-r` e `-ro`, além dos nomes internos. **CONFIRMADO** pelo teste. A lista exata de SANs **NÃO CONFIRMADA** por leitura direta, porque o campo `spec.certificates` do Cluster veio vazio, o que indica configuração padrão.

**Correção necessária, não executada:** incluir `postgres.hellnet.com.br` como nome alternativo do certificado do servidor, por exemplo com `serverAltDNSNames` no `Cluster` do CloudNativePG. Essa mudança afeta o PostgreSQL e exige janela de restart. **PENDENTE**, fora do escopo autorizado.

**Até a correção:** clientes devem usar `sslmode=require` ou `verify-ca`.

---

## 11. Estado final da infraestrutura

| Componente | Estado final | Evidência | Classificação |
|---|---|---|---|
| Cilium | 1.20.5 | `helm history` | CONFIRMADO |
| Helm revision | 12, `deployed` (revisões 9 a 11 anteriores, 11 é rollback para 9) | `helm history` | CONFIRMADO |
| `gatewayAPI.hostNetwork` | `false` | `cilium.yml`, render validado | CONFIRMADO no repositório. No ConfigMap `cilium-config`, a chave não foi encontrada por consulta direta | PROVÁVEL |
| Gateway `hellnet` | Accepted=True, Programmed=True | `kubectl` | CONFIRMADO |
| Listener HTTP | `80`, HTTP | `kubectl` | CONFIRMADO |
| Listener HTTPS | `443`, HTTPS, TLS Terminate | `kubectl` | CONFIRMADO |
| Listener TCP | `5432`, TCP, rotas de `tools` | `kubectl` | CONFIRMADO |
| TCPRoute `tools/postgres` | Accepted=True, ResolvedRefs=True | `kubectl` | CONFIRMADO |
| LoadBalancer | `cilium-gateway-hellnet`, `192.168.1.254`, portas 80, 443, 5432 | `kubectl` | CONFIRMADO |
| LB-IPAM | Pool `gateway-hellnet`, `192.168.1.254/32` | `kubectl` | CONFIRMADO |
| L2 Announcement | Policy `gateway-hellnet`, `^enp129s0$`, nó `talos-rrj-bis` | `kubectl` | CONFIRMADO |
| ClassConfig | `hellnet`, `allocateLoadBalancerNodePorts: false` | `kubectl` | CONFIRMADO |
| GatewayClass `parametersRef` | Presente, Accepted=True | `kubectl` | CONFIRMADO (drift, ver seção 6) |
| NodePorts | Nenhum | `kubectl` | CONFIRMADO |
| PostgreSQL | `postgres-lh`, 1/1 pronto, primário `postgres-lh-1` | `kubectl` | CONFIRMADO |
| Endereço do PostgreSQL | `192.168.1.254:5432` (via Gateway) | `cilium-dbg` e teste TCP | CONFIRMADO |
| DNS Mac (LAN) | `postgres` para `192.168.1.254`, `argocd` para `192.168.1.2` | `dscacheutil` | CONFIRMADO |
| DNS `oci-arm-1` | `postgres` para `192.168.1.254`, demais para `192.168.1.2` | leitura do arquivo | CONFIRMADO |
| Tailscale | **Parado no Mac** | `tailscale status` | CONFIRMADO. Estado atual |
| Rota Tailscale | Anunciada no `TS_ROUTES` | deployment | CONFIRMADO. Aprovação NÃO CONFIRMADA |
| TLS `verify-full` | **Falha** | teste | FALHOU |
| Commit | Não feito | `git status` | CONFIRMADO |

Endereços e portas relevantes:

| Serviço | Endereço | Porta |
|---|---|---|
| PostgreSQL via Gateway | `192.168.1.254` | 5432 |
| HTTP/HTTPS (Envoy) | `192.168.1.2` e `192.168.1.254` | 80, 443 |
| PostgreSQL direto no pod | `10.244.0.251` | 5432 |
| dnsmasq do `oci-arm-1` | `100.77.208.104` | 53 |
| dnsmasq do Mac | `127.0.0.1` | 53 |
| MagicDNS | `100.100.100.100` | 53 |

---

## 12. Rollback

### Rollbacks executados nas tentativas anteriores

- **Primeira migração**: TCPRoute, listener, `addresses`, pool e L2 removidos; Helm voltou da revisão 9 para a 11; operador reiniciado; `TS_ROUTES` revertido para `192.168.1.2/32`. **Executado** e confirmado.

### Recursos criados nesta operação

- `CiliumLoadBalancerIPPool/gateway-hellnet`
- `CiliumL2AnnouncementPolicy/gateway-hellnet`
- `CiliumGatewayClassConfig/kube-system/hellnet`
- `TCPRoute/tools/postgres`
- Listener `postgres` na Gateway `hellnet`
- `spec.addresses` na Gateway `hellnet`
- `parametersRef` na GatewayClass `cilium`
- Linha `postgres.hellnet.com.br` no dnsmasq do Mac e do `oci-arm-1`
- Backups de dnsmasq
- Helm revisão 12 (a partir da 11)

### Recursos preexistentes que não devem ser removidos

- Gateway `hellnet`, listeners HTTP e HTTPS, Certificate `hellnet`, ClusterIssuer `letsencrypt`
- HTTPRoutes `hellnet-redirect` e `argocd`
- Service `cilium-gateway-hellnet` (gerenciado pelo Cilium)
- Linha `address=/.hellnet.com.br/192.168.1.2` nos dnsmasq

### Rollback documentado para a implementação atual (não executado)

```sh
# 1. Helm: voltar à revisão anterior (hostNetwork ligado)
helm -n kube-system rollback cilium 11 --wait --timeout 15m

# 2. Remover o TCPRoute
kubectl -n tools delete tcproute postgres

# 3. Remover o listener postgres e os addresses da Gateway
kubectl -n kube-system patch gateway hellnet --type=json \
  -p '[{"op":"remove","path":"/spec/listeners/2"},{"op":"remove","path":"/spec/addresses"}]'

# 4. Remover pool, L2 e ClassConfig
kubectl delete ciliumloadbalancerippool gateway-hellnet
kubectl delete ciliuml2announcementpolicy gateway-hellnet
kubectl -n kube-system delete ciliumgatewayclassconfig hellnet

# 5. Remover o parametersRef da GatewayClass
kubectl patch gatewayclass cilium --type=json -p '[{"op":"remove","path":"/spec/parametersRef"}]'

# 6. Reverter TS_ROUTES
kubectl -n tailscale set env deploy/tailscale TS_ROUTES=192.168.1.2/32

# 7. Reiniciar o operador
kubectl -n kube-system rollout restart deploy/cilium-operator
```

### Problemas encontrados na revisão do procedimento

1. **`helm rollback cilium 11` restaura a revisão 11, que é cópia da revisão 9.** Isso está correto para voltar ao estado com `hostNetwork` ligado, mas o número precisa ser confirmado na hora, porque a revisão atual é 12. Não é um erro de comando, mas é uma dependência do histórico.
2. **`patch --type=json` com `/spec/listeners/2`** depende da ordem dos listeners. Se a Gateway for editada e o `postgres` não estiver no índice 2, o comando remove o listener errado. Melhor usar o nome do listener em um patch de merge ou reaplicar o `gateway.yml` sem o listener.
3. **Não há passo de rollback para o DNS.** As linhas `postgres.hellnet.com.br` no dnsmasq do Mac e do `oci-arm-1` continuam apontando para `192.168.1.254` depois do rollback. Sem o passo de DNS, o nome aponta para um IP que deixa de responder. Reverter para `192.168.1.2` ou remover a linha.
4. **Não há passo de rollback do repositório.** Os arquivos `gateway-lb.yml` (não rastreado), `gateway.yml`, `cilium.yml`, `tailscale/tailscale.yaml` e o `Makefile` continuam com as alterações. Se o `make gateway` for executado depois do rollback, ele recria o estado novo.
5. **Remover o `CiliumGatewayClassConfig` antes do `parametersRef`** pode deixar a GatewayClass referenciando um objeto inexistente, o que gera erro de status. A ordem recomendada é o passo 5 antes do passo 4.
6. **Reiniciar o operador ao final** é necessário para recriar o Service como NodePort, como aconteceu na primeira tentativa. Isso significa que o rollback volta a expor NodePorts. Se o objetivo do rollback for voltar ao estado anterior, esse é o comportamento esperado.

---

## 13. Pendências e recomendações

| # | Pendência | Impacto | Dependências | Evidência de pendência |
|---|---|---|---|---|
| 1 | Validar o DNS e a conexão pela tailnet, fora da LAN | Clientes remotos podem não conseguir o nome | Tailscale ligado, rota aprovada (item 2) | Tailscale parado; teste não executado. **NÃO TESTADO** |
| 2 | Confirmar a aprovação da rota `192.168.1.254/32` no painel | Sem aprovação, o IP não é alcançável pela tailnet | Acesso ao painel do Tailscale | Estado não verificado. **PENDENTE** |
| 3 | Validar `psql` pela tailnet, com `sslmode=require` | Confirma o caminho remoto | Itens 1 e 2 | **NÃO TESTADO** |
| 4 | Corrigir o SAN do certificado para permitir `verify-full` | Clientes não validam o hostname | Mudança no Cluster CNPG, com janela de restart | **FALHOU**. Fora do escopo |
| 5 | Confirmar a linha do `oci-arm-1` após qualquer mudança futura | Divergência de DNS entre Mac e tailnet | Acesso ao `oci-arm-1` | Confirmada hoje. **CONFIRMADO** |
| 6 | Decidir sobre o drift do `parametersRef` na GatewayClass | Pode ser sobrescrito por upgrade do chart | Decisão sobre GitOps | **PENDENTE**. Documentado no Makefile |
| 7 | Revisar os backups de dnsmasq | Consumo de espaço e confusão sobre qual arquivo vale | Decisão do usuário | Backups existem no Mac (`hellnet.conf.bak-20261117-173754`) e no `oci-arm-1` (`hellnet.conf.bak-20261117-203620`). **PENDENTE** |
| 8 | Revisar e commitar as alterações do repositório | Estado não versionado | Decisão do usuário | `git status` mostra alterações desta operação e de outras. **PENDENTE** |
| 9 | Registrar no repositório as linhas de DNS do Mac e do `oci-arm-1` | Documentação incompleta | Decisão sobre onde registrar | Linhas não estão em nenhum arquivo do repositório. **PENDENTE** |
| 10 | Atualizar o procedimento de rollback (seção 12) | Rollback pode deixar DNS e repositório inconsistentes | Nenhuma | Problemas listados na seção 12. **PENDENTE** |

Não há recomendação de mudança arquitetural. A arquitetura atual foi escolhida pelas restrições do código do Cilium e funciona com os testes disponíveis.

---

## 14. Diagrama da arquitetura

Legenda: setas **contínuas** são caminhos **validados**. Setas **tracejadas** são caminhos **não testados** ou **pendentes**. Os nós em âmbar dependem de ação manual.

```mermaid
flowchart TB
  subgraph LAN["Rede local · 192.168.1.0/24"]
    direction TB
    MAC["Mac<br/>dnsmasq local"]
    LANCLI["Outros dispositivos<br/>na LAN"]
  end

  subgraph TS["Tailnet · Tailscale"]
    direction TB
    REMOTE["Cliente remoto<br/>Tailscale ligado"]
    ARM["oci-arm-1<br/>dnsmasq · 100.77.208.104"]
    SUB["Subnet router cluster-lan<br/>anuncia .2/32 e .254/32"]
  end

  subgraph K8S["Cluster Kubernetes · Talos"]
    direction TB
    GW{{"Gateway hellnet<br/>192.168.1.254"}}
    ENV["Envoy · hostNetwork<br/>192.168.1.2 · HTTP/HTTPS"]
    TR["TCPRoute<br/>tools/postgres"]
    PG[("postgres-lh-rw<br/>10.244.0.251:5432")]
  end

  MAC == "postgres → .254<br/>validado" ==> GW
  MAC == "argocd → .2<br/>validado" ==> ENV
  LANCLI -. "DNS e ARP<br/>não testado" .-> GW

  REMOTE -. "split DNS hellnet.com.br<br/>não testado" .-> ARM
  REMOTE -. "rota 192.168.1.254/32<br/>aprovação pendente" .-> SUB
  SUB -. "encaminha para a LAN" .-> GW

  GW == "TCP 5432 · eBPF<br/>validado" ==> TR
  TR == "backend ativo<br/>validado" ==> PG

  classDef ok fill:#e4f5ea,stroke:#17703a,color:#171a21
  classDef pend fill:#fdf1dc,stroke:#8a5300,color:#171a21
  classDef node fill:#f5f6f8,stroke:#5b6270,color:#171a21
  class MAC,ENV,GW,TR,PG ok
  class SUB,ARM pend
  class LANCLI,REMOTE node
```

---

## 15. Divergências entre fontes

| Tema | Fonte A | Fonte B | Estado atual |
|---|---|---|---|
| Revisão Helm da migração | Nota do ICM: revisão 10 | Histórico do Helm: revisão 12 é a `deployed` | **Revisão 12** é a atual |
| Repositório git | Resposta anterior: sem `.git` | `git status` em `~/.talos/cluster`: repositório presente, branch `main` | **Repositório git existe** |
| Origem do DNS do Tailscale | Memória: "hipótese forte" sobre o `oci-arm-1` | Leitura do `oci-arm-1`: `address=/.hellnet.com.br/192.168.1.2` | **Confirmado** no `oci-arm-1` |
| DNS local do Mac | Resposta anterior: "não há DNS privado local" | `scutil`: resolver #10 com `127.0.0.1` | **Existe** dnsmasq local. A resposta anterior estava errada |
| Tailscale no Mac | Resposta anterior: MagicDNS respondia | `tailscale status`: parado | **Parado** no momento da auditoria |
| Fora da LAN | Resposta anterior: resolução pelo `oci-arm-1` | Não testado | **NÃO TESTADO** |
| Resolver DNS | Memória: não confirmada a origem da entrada `hellnet.com.br` no resolvedor do sistema | `/etc/resolver` não é legível (permissão negada) | **NÃO CONFIRMADO** |

---

## 16. Comandos de diagnóstico

Somente leitura.

```sh
# Estado do Gateway, listeners e TCPRoute
kubectl --context admin@hellnet -n kube-system get gateway hellnet -o yaml
kubectl --context admin@hellnet -n tools get tcproute postgres -o yaml

# Service LoadBalancer e NodePorts
kubectl --context admin@hellnet -n kube-system get svc cilium-gateway-hellnet -o wide

# LB-IPAM, L2 e ClassConfig
kubectl --context admin@hellnet get ciliumloadbalancerippools,ciliuml2announcementpolicies -A
kubectl --context admin@hellnet -n kube-system get ciliumgatewayclassconfig hellnet -o yaml

# Datapath do Cilium (backend do 5432)
kubectl --context admin@hellnet -n kube-system exec ds/cilium -- cilium-dbg service list | grep 5432

# Helm
helm --kube-context admin@hellnet -n kube-system history cilium

# DNS no Mac
dscacheutil -q host -a name postgres.hellnet.com.br
dig @100.100.100.100 +short postgres.hellnet.com.br A

# Portas (TCP)
nc -z -w 3 192.168.1.254 5432 && echo aberta || echo fechada

# PostgreSQL pelo nome (senha por variável de ambiente, nunca exibida)
PGPASSWORD="$(kubectl --context admin@hellnet -n tools get secret hellnet-db -o jsonpath='{.data.password}' | base64 -d)" \
  psql "host=postgres.hellnet.com.br port=5432 dbname=hellnet user=hellnet sslmode=require" -c "select 1"

# Tailscale
tailscale status
tailscale dns status
```

---

## Evidências usadas

- Histórico desta conversa (testes, respostas de comandos e alterações).
- Repositório `~/.talos/cluster`: `git status`, arquivos `cilium.yml`, `gateway.yml`, `gateway-lb.yml`, `tailscale/tailscale.yaml`, `Makefile`.
- Cluster (leitura): Helm history, GatewayClass, Gateway, TCPRoute, Service, pool, L2, ClassConfig, CNPG Cluster, `cilium-dbg service list`.
- Mac (leitura): `/opt/homebrew/etc/dnsmasq.d/hellnet.conf`, `dscacheutil`, `dig`, `nc`, `tailscale status`, `tailscale dns status`, `scutil --dns`.
- `oci-arm-1` (leitura): `/etc/dnsmasq.d/hellnet.conf`, lista de backups.

## Informações que não puderam ser confirmadas

- Aprovação da rota `192.168.1.254/32` no painel do Tailscale.
- Resolução e conexão pela tailnet, fora da LAN.
- Origem do resolver `hellnet.com.br` no Mac (`/etc/resolver` sem permissão).
- Lista exata de SANs do certificado do PostgreSQL.
- Presença da chave `gatewayAPI.hostNetwork` no ConfigMap `cilium-config` (a consulta direta não retornou valor).
- Motivo original da escolha do `oci-arm-1` como servidor do split DNS.
- Teste pelo hostname dos domínios HTTP/HTTPS via Cloudflare Tunnel.

## Confirmação

Nenhuma configuração de infraestrutura foi alterada na produção desta auditoria. Não foram executados `kubectl apply`, `delete`, `patch` ou `edit`, Helm `upgrade`, `rollback` ou `uninstall`, alterações de DNS, alterações no Tailscale, reinícios, modificações de arquivos de configuração, limpeza de backups nem commits. A única escrita foi a criação deste arquivo e do diretório `docs/reports`.
