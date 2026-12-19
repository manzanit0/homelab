MODEL  := ai/qwen3:8B-Q4_K_M
AGENT  := ./agent.yaml
# Where the agent itself listens. Chat UIs must not use this port: it reports
# the agent's tool calls, which a UI then tries to run itself. They connect
# to the proxy from compose.yaml, on 127.0.0.1:8084, which forwards here.
AGENT_PORT := 8085

# compose.yaml is written for the homelab machine, where setup.sh deploys it.
# Here it gets the changes in compose.local.yaml, and an account to run the
# proxy as in place of the homelab one.
COMPOSE := docker compose -f compose.yaml -f compose.local.yaml
export HOMELAB_UID ?= 65534
export HOMELAB_GID ?= 65534

.DEFAULT_GOAL := help
.PHONY: help deps tui api sandbox-tui sandbox-api sandbox-stop sandbox-rm ask down

help: ## List the targets
	@awk -F ':.*## ' '/^[a-z-]+:.*## /{printf "  make %-12s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

deps: ## Pull the model, start SearXNG and the API proxy
	docker model pull $(MODEL)
	$(COMPOSE) up -d

tui: deps ## Chat with granum in the docker agent terminal UI
	docker agent run $(AGENT)

api: deps ## Serve granum as an OpenAI-compatible API (127.0.0.1:8084)
	docker agent serve chat $(AGENT) --listen 127.0.0.1:$(AGENT_PORT)

# --force applies the environment plan (kits, ports, network policy) without
# asking. Run `sbx env plan .` to see what it would apply.
sandbox-tui: deps ## The terminal UI, with granum inside a Docker sandbox
	sbx env run --force .

# The server binds every interface inside the sandbox so the published port
# can reach it; sbxenv.yaml publishes that port on the host's loopback only,
# which is why running without authentication is acceptable. The sandbox is
# stopped afterwards, or the server would keep running inside it.
sandbox-api: deps ## The same API, served from inside a Docker sandbox
	sbx env run --force . -- serve chat /tmp/agent.yaml --listen 0.0.0.0:$(AGENT_PORT) --insecure-no-auth; \
	sbx stop granum >/dev/null 2>&1 || true

sandbox-stop: ## Stop the sandbox, and the API server if it is still running
	sbx stop granum

sandbox-rm: ## Remove the sandbox
	sbx env rm .

ask: deps ## One-shot question: make ask Q="..."
	docker agent run $(AGENT) --exec --hide-tool-results "$(Q)"

down: ## Stop SearXNG and the API proxy
	$(COMPOSE) down
