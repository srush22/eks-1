.PHONY: test lint up down kind-up kind-down tf-plan

test:            ## Unit tests for the app and the Lambdas
	cd app && pytest -q
	cd lambdas && pytest -q

lint:
	cd app && flake8 src tests
	cd lambdas && flake8 --max-line-length 110 .
	helm lint helm/orders-api

up:              ## Run app + Redis locally with docker compose
	docker compose up --build -d
	@echo "API on http://localhost:8080  (try: curl localhost:8080/healthz)"

down:
	docker compose down -v

kind-up:         ## Full Kubernetes deploy on a local kind cluster
	./scripts/kind-up.sh

kind-down:
	kind delete cluster --name orders-local

tf-plan:
	cd terraform && terraform init && terraform plan
