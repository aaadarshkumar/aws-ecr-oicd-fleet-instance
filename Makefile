# Fleet deploy shortcuts. Usage: make <target> team=india|us   (team defaults to india)
#   make ps team=us        make up team=india       make logs team=us
#   make config team=us    make build V=4.92.0 [ARCH=amd64]
SHELL := /bin/bash
.DEFAULT_GOAL := help

team ?= india
REGION_india := fdm.rubico.dev
REGION_us    := fdmus.rubico.dev
REGION       := $(REGION_$(team))

# Same wrapper the CI workflow uses, so make and CI can never drift apart.
DC = tools/deploy.sh $(REGION)

.PHONY: help check config ps logs up down restart build
help:
	@echo "make <target> team=india|us"
	@echo "  config   render the merged compose config"
	@echo "  ps       container status"
	@echo "  logs     follow logs"
	@echo "  up       dry-run, then start/update the region (waits for healthy)"
	@echo "  restart  restart the container"
	@echo "  down     stop and remove the container (asks first)"
	@echo "  build V=4.92.0 [ARCH=amd64|arm64]   build fleet:v<V>-<arch> on this host (arch defaults to host)"

check:
	@test -n "$(REGION)" || { echo "team must be india or us"; exit 1; }

config: check
	@$(DC) config

ps: check
	@$(DC) ps

logs: check
	@$(DC) logs -f --tail 100 fleet

up: check
	@$(DC) up -d --dry-run
	@read -p "Apply to $(REGION)? [y/N] " a; \
	  if [ "$$a" = y ]; then $(DC) up -d --wait --wait-timeout 240; else echo "Aborted, nothing changed."; fi

restart: check
	@$(DC) restart fleet

down: check
	@read -p "Stop $(REGION)? [y/N] " a; \
	  if [ "$$a" = y ]; then $(DC) down; else echo "Aborted, nothing changed."; fi

build:
	@test -n "$(V)" || { echo "usage: make build V=4.92.0"; exit 1; }
	@tools/build.sh $(V) $(ARCH)
