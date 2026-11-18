# Cluster hellnet — Talos Linux bare metal (192.168.1.2) + Cilium + Gateway API
#
#   make up      : CNI, Longhorn, addons, TLS e gateway (cluster ja bootstrapado)
#   make verify  : saude do Talos e do cluster
#   make backup  : snapshot do etcd + config do Talos em ~/.talos/backups
#
# Antes do `make up` (uma vez, ver talos/README.md):
#   talosctl gen config -> apply-config -> bootstrap -> talosctl kubeconfig ~/.kube/hellnet
#
# Token Cloudflare (DNS-01 do cert-manager): make cloudflare CF_API_TOKEN=cfut_xxx
# Token do tunel:                              cloudflared/set-token.sh

SHELL := /bin/bash
.DEFAULT_GOAL := help

# Cluster fixo: ':=' ignora o KUBECONFIG/TALOSCONFIG do ambiente.
export KUBECONFIG  := $(HOME)/.kube/hellnet
export TALOSCONFIG := $(HOME)/.talos/talosconfig

NODE           := 192.168.1.2
CILIUM_VALUES  := cilium.yml
GATEWAY_FILE   := gateway.yml
GATEWAY_API    := https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.6.3
ARGOCD_VERSION ?= stable
HELLNET_APP_KEY ?= $(HOME)/Downloads/hellnet-actions.2026-09-13.private-key.pem
CF_API_TOKEN   ?=

.PHONY: help up net crd cilium certmgr metrics kube-state-metrics addons tools observability argocd \
        cloudflare dev-tls gateway cloudflared cnpg cnpg-barman postgres-secret rabbitmq-init fast-secrets argocd-notifications fast-apps fast-test dns forward forward-stop tailscale keda vpa autoscaling smtp verify backup

help:  ## lista os comandos
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | \
	  awk 'BEGIN {FS = ":.*?## "} {printf "  \033[36m%-20s\033[0m %s\n", $$1, $$2}'

up: net longhorn certmgr metrics kube-state-metrics addons cloudflare dev-tls gateway verify  ## sobe CNI, Longhorn (unico provisionador de storage), addons, TLS e gateway
	@echo "[ok] cluster hellnet up"

net: crd cilium  ## sem Flannel/kube-proxy (patch do Talos), Gateway API CRDs e Cilium

crd:  ## Gateway API CRDs (ANTES do Cilium)
	@echo "[*] gateway-api CRDs v1.6.3 (standard)"
	@kubectl apply --server-side --force-conflicts -f $(GATEWAY_API)/standard-install.yaml
	@# o cluster nao usa binding de admissao do safe-upgrades
	@kubectl delete validatingadmissionpolicybinding,validatingadmissionpolicy safe-upgrades.gateway.networking.k8s.io --ignore-not-found

cilium:  ## Cilium via helm (Talos: sem Flannel/kube-proxy, KubePrism, sem SYS_MODULE)
	@echo "[*] talos machine patch (CNI none, sem kube-proxy)"
	@talosctl -n $(NODE) patch machineconfig --patch @talos/machine-patch.yaml
	@kubectl -n kube-system delete ds kube-flannel kube-proxy --ignore-not-found
	@kubectl -n kube-system delete cm kube-flannel-cfg --ignore-not-found
	@kubectl label ns kube-system pod-security.kubernetes.io/enforce=privileged --overwrite
	@echo "[*] cilium 1.20.5 (helm)"
	@helm upgrade --install cilium cilium/cilium --version 1.20.5 -n kube-system -f $(CILIUM_VALUES) --wait --timeout 5m
	@echo "[*] gateway-api hostnetwork: $$(kubectl -n kube-system get cm cilium-config -o jsonpath='{.data.gateway-api-hostnetwork-enabled}' 2>/dev/null)"

addons: argocd tools observability  ## aplica Argo CD, ferramentas e observabilidade

tailscale-secret:  ## Secret tailscale/tailscale-auth (TS_AUTHKEY) a partir de TS_AUTHKEY_FILE (arquivo fora do git, ex.: secrets/tailscale-authkey); idempotente; a chave nunca e impressa
	@kubectl create namespace tailscale --dry-run=client -o yaml | kubectl apply -f - >/dev/null
	@kubectl -n tailscale get secret tailscale-auth >/dev/null 2>&1 && echo "Secret tailscale-auth ja existe" || { \
	  test -s "$${TS_AUTHKEY_FILE:-}" || { echo "[!] defina TS_AUTHKEY_FILE=<arquivo com a auth key>"; exit 1; }; \
	  printf '%s' "$$(cat "$$TS_AUTHKEY_FILE")" | kubectl -n tailscale create secret generic tailscale-auth --from-file=TS_AUTHKEY=/dev/stdin >/dev/null && echo "Secret tailscale-auth criado"; }

redpanda-secret:  ## Secret tools/redpanda-admin (admin SASL) se faltar; senha gerada aqui e nunca impressa; idempotente
	@kubectl create namespace tools --dry-run=client -o yaml | kubectl apply -f - >/dev/null
	@kubectl -n tools get secret redpanda-admin >/dev/null 2>&1 && echo "Secret redpanda-admin ja existe" || { \
	  openssl rand -base64 24 | tr -d '\n' | kubectl -n tools create secret generic redpanda-admin --from-literal=username=admin --from-file=password=/dev/stdin >/dev/null && echo "Secret redpanda-admin criado"; }

tools: redpanda-secret  ## aplica PostgreSQL (CloudNativePG), Redis, Redpanda e RabbitMQ (filas/pub-sub)
	@kubectl apply -f tools/

minio-secret:  ## Secret minio/minio-root (rootUser/rootPassword) se faltar; senha gerada aqui e nunca impressa; idempotente
	@kubectl create namespace minio --dry-run=client -o yaml | kubectl apply -f - >/dev/null
	@kubectl -n minio get secret minio-root >/dev/null 2>&1 && echo "Secret minio-root ja existe" || { \
	  openssl rand -base64 24 | tr -d '\n/+=' | cut -c1-32 | kubectl -n minio create secret generic minio-root --from-literal=rootUser=admin --from-file=rootPassword=/dev/stdin >/dev/null && echo "Secret minio-root criado"; }

minio: minio-secret  ## instala SILO (S3, fork MinIO AGPL-3.0, chart 7.0.5 do repo pgsty) single-node no Longhorn; exige `make gateway` antes (listener minio-s3:9000)
	@d=$$(mktemp -d) && git clone -q --branch RELEASE.2026-11-12T00-00-00Z --depth 1 https://github.com/pgsty/silo.git $$d/silo && \
	helm upgrade --install minio $$d/silo/helm/silo -n minio -f minio/helm/values.yaml --wait --timeout 10m; rc=$$?; rm -rf $$d; exit $$rc
	@kubectl apply -f minio/routes.yml

cassandra-secret:  ## Secret tools/cassandra-auth (superusuario hellnet) se faltar; senha gerada aqui e nunca impressa; idempotente
	@kubectl -n tools get secret cassandra-auth >/dev/null 2>&1 && echo "Secret cassandra-auth ja existe" || { \
	  openssl rand -base64 24 | tr -d '\n/+=' | cut -c1-32 | kubectl -n tools create secret generic cassandra-auth --from-literal=username=hellnet --from-file=password=/dev/stdin >/dev/null && echo "Secret cassandra-auth criado"; }

cassandra: cassandra-secret  ## instala Cassandra 5.0.9 single-node (ns tools, PVC Longhorn 10Gi, ClusterIP 9042) com autenticacao; bootstrap idempotente
	@kubectl apply -f cassandra/statefulset.yml
	@kubectl -n tools rollout status statefulset/cassandra --timeout=600s
	@kubectl -n tools exec -i cassandra-0 -c cassandra -- sh -s < cassandra/bootstrap.sh

observability:  ## aplica observabilidade
	@kubectl apply -f observability/
	@# Talos aplica PodSecurity baseline: alloy (hostPath) e node-exporter (hostNetwork) precisam de privileged
	@kubectl label ns observability pod-security.kubernetes.io/enforce=privileged --overwrite
	@kubectl create configmap grafana-dashboards -n observability \
		--from-file=node-exporter-full.json=observability/dashboards/node-exporter-full.json \
		--from-file=cloudnativepg.json=observability/dashboards/cloudnativepg.json \
		--from-file=redpanda.json=observability/dashboards/redpanda.json \
		--from-file=redis-overview.json=observability/dashboards/redis-overview.json \
		--from-file=claude-code-metrics.json=observability/dashboards/claude-code-metrics.json \
		--dry-run=client -o yaml | kubectl apply --server-side --force-conflicts -f -
	@kubectl rollout restart deployment/grafana -n observability
	@kubectl rollout status deployment/grafana -n observability --timeout=180s

argocd:  ## instala Argo CD
	@echo "[*] Argo CD ($(ARGOCD_VERSION))"
	@kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -
	@kubectl apply --server-side --force-conflicts -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/$(ARGOCD_VERSION)/manifests/install.yaml
	@kubectl patch configmap argocd-cmd-params-cm -n argocd --type merge \
		-p '{"data":{"server.insecure":"true"}}'
	@kubectl patch configmap argocd-cm -n argocd --type merge \
		-p '{"data":{"users.anonymous.enabled":"true"}}'
	@kubectl patch configmap argocd-rbac-cm -n argocd --type merge \
		-p '{"data":{"policy.default":"role:admin"}}'
	@kubectl rollout restart deployment/argocd-server -n argocd
	@kubectl rollout status deployment/argocd-server -n argocd --timeout=180s
	@kubectl rollout status deployment/argocd-repo-server -n argocd --timeout=180s
	@kubectl rollout status statefulset/argocd-application-controller -n argocd --timeout=180s

certmgr:  ## cert-manager + aguarda cainjector
	@echo "[*] cert-manager 1.21.1"
	@kubectl apply -f https://github.com/cert-manager/cert-manager/releases/download/v1.21.1/cert-manager.yaml
	@if ! kubectl get deployment cert-manager -n cert-manager -o jsonpath='{.spec.template.spec.containers[0].args}' | grep -q 'dns01-recursive-nameservers='; then \
		kubectl patch deployment cert-manager -n cert-manager --type=json \
			-p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--dns01-recursive-nameservers=1.1.1.1:53,8.8.8.8:53"},{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--dns01-recursive-nameservers-only"}]'; \
	fi
	@kubectl wait --for=condition=Ready pod -n cert-manager -l app.kubernetes.io/component=cainjector --timeout=120s

metrics:  ## metrics-server v0.9.0 (kubectl top); argumentos do Talos aplicados de forma idempotente (o apply do upstream os zera)
	@echo "[*] metrics-server v0.9.0"
	@kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/download/v0.9.0/components.yaml
	@for a in --kubelet-insecure-tls --kubelet-preferred-address-types=InternalIP,ExternalIP,Hostname --kubelet-use-node-status-port; do \
	  kubectl get deployment metrics-server -n kube-system -o jsonpath='{.spec.template.spec.containers[0].args}' | grep -qF -- "$$a" || \
	  kubectl patch deployment metrics-server -n kube-system --type=json -p="[{\"op\":\"add\",\"path\":\"/spec/template/spec/containers/0/args/-\",\"value\":\"$$a\"}]"; \
	done
	@kubectl wait --for=condition=Available deployment/metrics-server -n kube-system --timeout=120s

kube-state-metrics:  ## kube-state-metrics (metrics de cluster p/ Prometheus)
	@echo "[*] kube-state-metrics"
	@kubectl apply -k https://github.com/kubernetes/kube-state-metrics.git//examples/standard?ref=main
	@kubectl wait --for=condition=Available deployment/kube-state-metrics -n kube-system --timeout=120s

cloudflare:  ## secret Cloudflare (precisa CF_API_TOKEN com Zone:Read + DNS:Edit)
	@if [ -z "$(CF_API_TOKEN)" ]; then \
	  echo "[!] CF_API_TOKEN vazio — rode: make cloudflare CF_API_TOKEN=cfut_xxx"; \
	else \
	  echo "[*] criando secret cloudflare-api-token"; \
		kubectl create secret generic cloudflare-api-token -n cert-manager \
		  --from-literal=api-token='$(CF_API_TOKEN)' --dry-run=client -o yaml | kubectl apply -f -; \
		fi

dev-tls:  ## TLS self-signed temporario ate o cert-manager emitir o certificado real
	@if ! kubectl get secret hellnet -n kube-system >/dev/null 2>&1; then \
		tmpdir=$$(mktemp -d); \
		openssl req -x509 -nodes -newkey rsa:2048 -days 7 \
			-keyout $$tmpdir/tls.key -out $$tmpdir/tls.crt \
			-subj '/CN=*.hellnet.com.br' \
			-addext 'subjectAltName=DNS:*.hellnet.com.br,DNS:hellnet.com.br' >/dev/null 2>&1; \
		kubectl create secret tls hellnet -n kube-system \
			--cert=$$tmpdir/tls.crt --key=$$tmpdir/tls.key; \
		rm -rf $$tmpdir; \
	fi

gateway:  ## aplica LB-IPAM/L2 da Gateway, a GatewayClass config, a Gateway e as rotas (HTTP/HTTPS e TCPRoute)
	@echo "[*] gateway-lb.yml (LB-IPAM, L2, CiliumGatewayClassConfig)"
	@kubectl apply -f gateway-lb.yml
	@kubectl patch gatewayclass cilium --type=merge -p '{"spec":{"parametersRef":{"group":"cilium.io","kind":"CiliumGatewayClassConfig","name":"hellnet","namespace":"kube-system"}}}'
	@echo "[*] $(GATEWAY_FILE)"
	@kubectl apply -f $(GATEWAY_FILE)

cloudflared:  ## tunel Cloudflare (precisa do secret: cloudflared/set-token.sh)
	@kubectl apply -f cloudflared/cloudflared.yaml

CNPG_VERSION ?= 1.30.1
cnpg:  ## operador CloudNativePG (ns tools, junto dos clusters Postgres em tools/postgres.yml)
	@curl -fsSL https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v$(CNPG_VERSION)/cnpg-$(CNPG_VERSION).yaml | sed 's/cnpg-system/tools/g' | kubectl apply --server-side --force-conflicts -f - >/dev/null
	@kubectl -n tools rollout status deployment/cnpg-controller-manager --timeout=180s

BARMAN_PLUGIN_VERSION ?= 0.15.1
cnpg-barman:  ## plugin Barman Cloud do CloudNativePG (backup/WAL para o R2 via ObjectStore; ns tools; exige cert-manager)
	@curl -fsSL https://github.com/cloudnative-pg/plugin-barman-cloud/releases/download/v$(BARMAN_PLUGIN_VERSION)/manifest.yaml | sed 's/cnpg-system/tools/g' | kubectl apply -f - >/dev/null
	@kubectl -n tools rollout status deployment/barman-cloud --timeout=180s

postgres-credentials:  ## Secret postgres-credentials (usuario/senha/banco do PostgreSQL) gerado se faltar; a senha nunca e impressa e um Secret existente nunca e sobrescrito
	@kubectl create namespace tools --dry-run=client -o yaml | kubectl apply -f - >/dev/null
	@kubectl -n tools get secret postgres-credentials >/dev/null 2>&1 && echo "Secret postgres-credentials ja existe" || { \
	  p=$$(openssl rand -base64 24 | tr -d '\n\/+=' | cut -c1-32); \
	  kubectl -n tools create secret generic postgres-credentials --from-literal=POSTGRES_USER=postgres --from-literal=POSTGRES_PASSWORD="$$p" --from-literal=POSTGRES_DB=fast >/dev/null && echo "Secret postgres-credentials criado"; }

postgres-secret: postgres-credentials  ## Secret postgres-superuser (basic-auth) para o CloudNativePG, copiado de postgres-credentials (nada e impresso)
	@kubectl -n tools get secret postgres-superuser >/dev/null 2>&1 && echo "postgres-superuser ja existe" || { \
	  u=$$(kubectl -n tools get secret postgres-credentials -o jsonpath='{.data.POSTGRES_USER}' | base64 -d); \
	  p=$$(kubectl -n tools get secret postgres-credentials -o jsonpath='{.data.POSTGRES_PASSWORD}' | base64 -d); \
	  kubectl -n tools create secret generic postgres-superuser --type=kubernetes.io/basic-auth --from-literal=username="$$u" --from-literal=password="$$p" >/dev/null && echo "postgres-superuser criado"; }

redpanda-acl:  ## redpanda: usuarios SASL, autorizacao, ACLs e configs (idempotente). Modo enxuto por padrao (REDPANDA_LEAN=0 para o padrao do Redpanda)
	@REDPANDA_LEAN=$${REDPANDA_LEAN:-1} tools/redpanda-acl.sh

redpanda-schemas-backup:  ## backup somente leitura do Schema Registry em ~/talos-backup/redpanda-schemas-<data> (nunca sobrescreve)
	@tools/redpanda-schemas-backup.sh $(HOME)/talos-backup/redpanda-schemas-$$(date +%Y%m%d-%H%M%S)

redpanda-schemas-restore:  ## restaura o Schema Registry: make redpanda-schemas-restore DIR=<backup> (registry precisa estar vazio; ver tools/REDPANDA-SCHEMAS.md)
	@test -n "$(DIR)" || { echo "uso: make redpanda-schemas-restore DIR=<diretorio-do-backup>"; exit 1; }
	@tools/redpanda-schemas-restore.sh "$(DIR)"

redpanda-topics:  ## redpanda: topicos br.com.hellnet.fast.* (+ .dlq) e validacao de schema no broker (idempotente)
	@tools/redpanda-topics.sh

rabbitmq-init:  ## rabbitmq: garante os usuarios guest/guest (admin) e o usuario do Secret rabbitmq (admin) (idempotente; nenhum valor e impresso)
	@kubectl -n tools exec rabbitmq-0 -- rabbitmqctl list_users --no-table-headers 2>/dev/null | grep -q '^guest' && echo "usuario guest ja existe" || { \
	  kubectl -n tools exec rabbitmq-0 -- rabbitmqctl add_user guest guest >/dev/null && \
	  kubectl -n tools exec rabbitmq-0 -- rabbitmqctl set_user_tags guest administrator >/dev/null && \
	  kubectl -n tools exec rabbitmq-0 -- rabbitmqctl set_permissions -p / guest ".*" ".*" ".*" >/dev/null && echo "usuario guest criado"; }
	@u=$$(kubectl -n tools get secret rabbitmq -o jsonpath='{.data.username}' | base64 -d); p=$$(kubectl -n tools get secret rabbitmq -o jsonpath='{.data.password}' | base64 -d); \
	  kubectl -n tools exec rabbitmq-0 -- rabbitmqctl list_users --no-table-headers 2>/dev/null | grep -q "^$$u" && echo "usuario $$u ja existe" || { \
	  kubectl -n tools exec rabbitmq-0 -- rabbitmqctl add_user "$$u" "$$p" >/dev/null && \
	  kubectl -n tools exec rabbitmq-0 -- rabbitmqctl set_user_tags "$$u" administrator >/dev/null && \
	  kubectl -n tools exec rabbitmq-0 -- rabbitmqctl set_permissions -p / "$$u" ".*" ".*" ".*" >/dev/null && echo "usuario $$u criado"; }

fast-secrets:  ## secret fast-database (ns fast) a partir do postgres-credentials; nenhum valor e impresso
	@bash fast/bootstrap-secrets.sh

argocd-notifications:  ## notificacoes do Argo CD -> commit status do GitHub (chave do app hellnet-actions em HELLNET_APP_KEY)
	@test -f "$(HELLNET_APP_KEY)" || { echo "[!] defina HELLNET_APP_KEY=<caminho da chave .pem do app hellnet-actions>"; exit 1; }
	@kubectl -n argocd patch secret argocd-notifications-secret --type merge -p "$$(printf '{"stringData":{"github-privateKey":%s}}' "$$(python3 -c 'import json,sys;print(json.dumps(open(sys.argv[1]).read()))' "$(HELLNET_APP_KEY)")")" >/dev/null
	@kubectl apply -f argocd/notifications.yaml
	@kubectl -n argocd rollout restart deploy/argocd-notifications-controller >/dev/null && echo "[ok] notificacoes configuradas"

fast-apps:  ## ApplicationSet do Argo CD que le o repo hellnet-gitops (Kustomize); sync automatico (prune + selfHeal)
	@kubectl apply -f https://raw.githubusercontent.com/guilhermelinosp/hellnet-gitops/main/bootstrap/applicationset.yaml
	@kubectl -n argocd get applications

fast-test:  ## smoke test do fast pelo port-forward (sobe o proprio, em localhost:18080)
	@bash fast/smoke-test.sh

dns:  ## dnsmasq local -> Talos hellnet 192.168.1.2 (sudo)
	@echo "[*] dnsmasq local (sudo)"
	@sudo mkdir -p /opt/homebrew/etc/dnsmasq.d
	@printf 'address=/.hellnet.com.br/$(NODE)\nlisten-address=127.0.0.1\n' \
	  | sudo tee /opt/homebrew/etc/dnsmasq.d/hellnet.conf >/dev/null
	@sudo launchctl kickstart -k system/homebrew.mxcl.dnsmasq 2>/dev/null || brew services restart dnsmasq

forward:  ## port-forward em localhost (religa sozinho): postgres 5432, redis 6379, kafka 9092 (exige SASL: usuario admin, Secret tools/redpanda-admin), schema-registry 8081, rabbitmq 5672 e painel 15672, fast-platform 18080, fast-sockets 18081
	@$(MAKE) -s forward-stop
	@for p in postgres:5432 redis:6379 redpanda:9092 redpanda:8081 rabbitmq:5672 rabbitmq:15672; do \
	  nohup sh -c "while true; do kubectl -n tools port-forward svc/$${p%%:*} $${p##*:}:$${p##*:};sleep 0.3; done" >/tmp/pf-$${p%%:*}-$${p##*:}.log 2>&1 & \
	done
	@for p in fast-platform:18080 fast-sockets:18081; do \
	  nohup sh -c "while true; do kubectl -n fast port-forward svc/$${p%%:*} $${p##*:}:80;sleep 0.3; done" >/tmp/pf-$${p%%:*}-$${p##*:}.log 2>&1 & \
	done; sleep 4
	@lsof -nP -iTCP -sTCP:LISTEN | grep -E ':(5432|6379|9092|8081|5672|15672|18080|18081) ' | awk '{print $$1, $$9}' | sort -u

forward-stop:  ## encerra os port-forwards
	@pkill -f 'while true; do kubectl -n (tools|fast) port-forward' || true
	@pkill -f 'port-forward svc/(postgres|redis|redpanda|fast-platform|fast-sockets)' || true

tailscale:  ## subnet router Tailscale (rota 192.168.1.2/32); secret tailscale-auth no ns tailscale
	@kubectl apply -f tailscale/tailscale.yaml
	@kubectl -n tailscale get deploy,pod

keda:  ## KEDA 2.21.0 (ns keda): ScaledObject/ScaledJob/TriggerAuthentication; escala por eventos e ate zero
	@helm repo add kedacore https://kedacore.github.io/charts >/dev/null 2>&1; helm repo update kedacore >/dev/null
	@helm upgrade --install keda kedacore/keda --version 2.21.0 -n keda --create-namespace -f autoscaling/keda-values.yaml --wait --timeout 5m
	@kubectl -n keda get deploy

vpa:  ## Vertical Pod Autoscaler 1.7.1 (chart fairwinds 5.1.0, ns vpa): recommender + updater + admission controller
	@helm repo add fairwinds-stable https://charts.fairwinds.com/stable >/dev/null 2>&1; helm repo update fairwinds-stable >/dev/null
	@helm upgrade --install vpa fairwinds-stable/vpa --version 5.1.0 -n vpa --create-namespace -f autoscaling/vpa-values.yaml --wait --timeout 5m
	@kubectl -n vpa get deploy

autoscaling: keda vpa  ## HPA (metrics-server ja existe) + KEDA + VPA; VPA do fast em modo Off (so recomenda)
	@kubectl apply -f autoscaling/fast-vpa.yml
	@kubectl top node >/dev/null && echo "metrics-server ok (base do HPA e do VPA)"

smtp:  ## e-mail (SMTP Hostinger contato@hellnet.com.br) no Alertmanager e Grafana; exige o secret smtp-contato (chave password) no ns observability
	@kubectl -n observability get secret smtp-contato >/dev/null 2>&1 || { echo "[!] crie o secret antes: kubectl -n observability create secret generic smtp-contato --from-literal=password='<senha da caixa>'"; exit 1; }
	@kubectl apply -f observability/smtp/alertmanager-config.yml
	@kubectl -n observability patch deployment alertmanager --patch-file observability/smtp/alertmanager-patch.yml
	@kubectl -n observability patch deployment grafana --patch-file observability/smtp/grafana-patch.yml
	@kubectl -n observability rollout status deployment/alertmanager --timeout=120s
	@kubectl -n observability rollout status deployment/grafana --timeout=180s
	@# `make observability` reaplica o alertmanager.yml base e desfaz o e-mail: rode `make smtp` de novo depois

verify:  ## valida Talos e componentes essenciais
	@echo "[*] validando"
	@talosctl -n $(NODE) health
	@kubectl wait --for=condition=Ready nodes --all --timeout=120s
	@kubectl rollout status daemonset/cilium -n kube-system --timeout=180s
	@kubectl rollout status daemonset/node-exporter -n observability --timeout=180s
	@kubectl get pods -A

backup:  ## snapshot do etcd + config do Talos em ~/.talos/backups (0600)
	@mkdir -p $(HOME)/.talos/backups && chmod 700 $(HOME)/.talos/backups
	@d=$$(date +%Y%m%d-%H%M); \
	  talosctl -n $(NODE) etcd snapshot $(HOME)/.talos/backups/etcd-$$d.db && \
	  tar czf $(HOME)/.talos/backups/hellnet-config-$$d.tgz -C $(HOME)/.talos hellnet talosconfig && \
	  chmod 600 $(HOME)/.talos/backups/*; \
	  ls -lh $(HOME)/.talos/backups

.PHONY: kyverno tetragon trivy velero velero-init security

kyverno:  ## Kyverno 3.9.2 (ns kyverno): policy engine; sem politicas ainda
	@helm repo add kyverno https://kyverno.github.io/kyverno/ >/dev/null 2>&1; helm repo update kyverno >/dev/null
	@helm upgrade --install kyverno kyverno/kyverno --version 3.9.2 -n kyverno --create-namespace -f security/kyverno-values.yaml --wait --timeout 5m
	@kubectl -n kyverno get deploy

tetragon:  ## Tetragon 1.8.0 (ns kube-system): observabilidade eBPF de runtime, so observacao
	@helm repo add cilium https://helm.cilium.io >/dev/null 2>&1; helm repo update cilium >/dev/null
	@helm upgrade --install tetragon cilium/tetragon --version 1.8.0 -n kube-system -f security/tetragon-values.yaml --wait --timeout 5m
	@kubectl -n kube-system get ds tetragon

trivy:  ## Trivy Operator 0.38.1 (ns trivy): scan continuo de imagens/config/RBAC
	@helm repo add aqua https://aquasecurity.github.io/helm-charts/ >/dev/null 2>&1; helm repo update aqua >/dev/null
	@helm upgrade --install trivy-operator aqua/trivy-operator --version 0.38.1 -n trivy --create-namespace -f security/trivy-operator-values.yaml --wait --timeout 5m
	@kubectl -n trivy get deploy

velero-init:  ## velero: Secret velero-credentials a partir do remote rclone "r2" (Cloudflare R2, bucket backup); idempotente; nenhum valor e impresso
	@kubectl create namespace velero --dry-run=client -o yaml | kubectl apply -f - >/dev/null
	@kubectl -n velero get secret velero-credentials >/dev/null 2>&1 && echo "Secret velero-credentials ja existe" || { \
	  kid=$$(rclone config dump | jq -r '.r2.access_key_id // empty'); sec=$$(rclone config dump | jq -r '.r2.secret_access_key // empty'); \
	  [ -n "$$kid" ] && [ -n "$$sec" ] || { echo "[!] remote rclone r2 sem credenciais"; exit 1; }; \
	  printf '[default]\naws_access_key_id=%s\naws_secret_access_key=%s\n' "$$kid" "$$sec" | kubectl -n velero create secret generic velero-credentials --from-file=cloud=/dev/stdin >/dev/null && echo "Secret velero-credentials criado"; }

velero-repo-secret:  ## Secret velero-repo-credentials (senha do repositorio Kopia) a partir de secrets/kopia-repo-password (local, fora do git); nada impresso
	@test -s secrets/kopia-repo-password || { echo "[!] falta secrets/kopia-repo-password (senha do repositorio Kopia)"; exit 1; }
	@kubectl create namespace velero --dry-run=client -o yaml | kubectl apply -f - >/dev/null
	@kubectl -n velero get secret velero-repo-credentials >/dev/null 2>&1 && echo "Secret velero-repo-credentials ja existe" || { \
	  kubectl -n velero create secret generic velero-repo-credentials --from-file=repository-password=secrets/kopia-repo-password >/dev/null && echo "Secret velero-repo-credentials criado"; }

velero: velero-repo-secret  ## Velero 12.2.3 (ns velero): backup do cluster para o Cloudflare R2 (bucket backup/homelab/velero); rode make velero-init antes
	@helm repo add vmware-tanzu https://vmware-tanzu.github.io/helm-charts >/dev/null 2>&1; helm repo update vmware-tanzu >/dev/null
	@kubectl create namespace velero --dry-run=client -o yaml | kubectl apply -f -
	@# Talos aplica PodSecurity baseline: o node-agent (hostPath) precisa de privileged
	@kubectl label ns velero pod-security.kubernetes.io/enforce=privileged --overwrite
	@kubectl -n velero get secret velero-credentials >/dev/null || { echo "[!] falta o Secret velero-credentials no ns velero (ver security/velero-values.yaml)"; exit 1; }
	@helm upgrade --install velero vmware-tanzu/velero --version 12.2.3 -n velero -f security/velero-values.yaml --wait --timeout 5m
	@kubectl -n velero get deploy

security: kyverno tetragon trivy velero  ## Kyverno + Tetragon + Trivy Operator + Velero

.PHONY: rollouts

rollouts:  ## Argo Rollouts 2.43.9 / v1.10.2 (ns argocd, junto do Argo CD): canary e blue/green; controller com 1 replica, sem dashboard
	@helm repo add argo https://argoproj.github.io/argo-helm >/dev/null 2>&1; helm repo update argo >/dev/null
	@helm upgrade --install argo-rollouts argo/argo-rollouts --version 2.43.9 -n argocd -f delivery/argo-rollouts-values.yaml --wait --timeout 5m
	@kubectl -n argocd get deploy

.PHONY: kubescape

kubescape:  ## Kubescape operator 1.42.0 (ns kubescape): so scan de configuracao dos workloads (NSA/CIS/MITRE); resultados em CRDs (kubectl get configurationscansummaries -A)
	@helm repo add kubescape https://kubescape.github.io/helm-charts/ >/dev/null 2>&1; helm repo update kubescape >/dev/null
	@helm upgrade --install kubescape kubescape/kubescape-operator --version 1.42.0 -n kubescape --create-namespace -f security/kubescape-values.yaml --wait --timeout 8m
	@kubectl -n kubescape get deploy

.PHONY: tailscale-secret postgres-credentials redpanda-secret velero-repo-secret redpanda-schemas-backup redpanda-schemas-restore
longhorn:  ## Longhorn 1.12.2 (ns longhorn-system): storage replicado no no; StorageClass 'longhorn' PADRAO e UNICO provisionador dinamico; snapshots CSI + RecurringJob
	@helm repo add longhorn https://charts.longhorn.io >/dev/null 2>&1; helm repo update longhorn >/dev/null
	@kubectl create namespace longhorn-system --dry-run=client -o yaml | kubectl apply -f -
	@kubectl label ns longhorn-system pod-security.kubernetes.io/enforce=privileged --overwrite
	@kubectl apply -f longhorn/snapshot-crds/
	@helm upgrade --install longhorn longhorn/longhorn --version 1.12.2 -n longhorn-system -f longhorn/values.yaml --wait --timeout 15m
	@kubectl apply -f longhorn/volumesnapshotclass.yaml -f longhorn/recurringjob.yaml
	@kubectl patch sc longhorn -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}' >/dev/null
	@kubectl -n longhorn-system get pods

.PHONY: longhorn
