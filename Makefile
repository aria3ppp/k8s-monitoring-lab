SHELL := /bin/bash
ROOT := $(shell pwd)
KUBECONFIG ?= $(ROOT)/.kube/lab.yaml
export KUBECONFIG
APP_IMAGE := localhost:32000/lab/orders-api
WEB_IMAGE := localhost:32000/lab/orders-web
APP_TAG ?= v1.0.0
REGISTRY ?= $(shell multipass info k8s-cp1 --format json 2>/dev/null | jq -r '.info["k8s-cp1"].ipv4[0]' 2>/dev/null):32000
GITHUB_OWNER ?=
GITHUB_PREFIX ?= k8s-monitoring-lab

.PHONY: host vms cluster addons kubeconfig discover storage cnpg app web web-app image gitea seed-gitea argocd monitoring lint status verify destroy

host:
	./infra/scripts/00-host.sh

vms:
	./infra/scripts/01-vms.sh

cluster:
	./infra/scripts/02-cluster.sh

addons:
	./infra/scripts/03-addons.sh

kubeconfig:
	./infra/scripts/04-kubeconfig.sh

discover:
	./infra/scripts/discover.sh

storage:
	./infra/scripts/08-storage.sh

cnpg:
	./infra/scripts/09-cnpg.sh

image:
	docker build --build-arg VERSION=$(APP_TAG) --build-arg COMMIT=manual \
		-t $(REGISTRY)/lab/orders-api:$(APP_TAG) orders-api
	docker push $(REGISTRY)/lab/orders-api:$(APP_TAG)

app:
	helm upgrade --install orders ./orders-deploy/charts/orders-api \
		-n orders --create-namespace \
		--set image.tag=$(APP_TAG) \
		--set serviceMonitor.enabled=false

web:
	docker build -t $(REGISTRY)/lab/orders-web:$(APP_TAG) orders-api/web
	docker push $(REGISTRY)/lab/orders-web:$(APP_TAG)

web-app:
	helm upgrade --install orders-web ./orders-deploy/charts/orders-web \
		-n orders --create-namespace \
		--set image.tag=$(APP_TAG)

gitea:
	./infra/scripts/05-gitea.sh

seed-gitea:
	GITHUB_OWNER="$(GITHUB_OWNER)" PREFIX="$(GITHUB_PREFIX)" ./infra/scripts/seed-gitea.sh

argocd:
	./infra/scripts/06-argocd.sh

monitoring:
	./infra/scripts/07-monitoring.sh

lint:
	bash -n infra/scripts/*.sh
	jq empty observability/dashboards/*.json
	cd orders-api && go vet ./... && go test ./...
	cd lab/loadgen && go vet ./... && go build ./...
	helm lint orders-deploy/charts/orders-api orders-deploy/charts/orders-web
	helm template orders orders-deploy/charts/orders-api -n orders >/dev/null

status:
	kubectl get nodes -o wide
	kubectl -n orders get pods -o wide
	kubectl -n orders get cluster orders-db
	kubectl -n argocd get applications 2>/dev/null || true

verify:
	./infra/scripts/verify.sh

destroy:
	./infra/scripts/99-destroy.sh
