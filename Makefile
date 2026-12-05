SHELL := /bin/bash
REPO := $(CURDIR)
PREFIX ?= $(HOME)/.local
DEV_ENV := DSH_SUPERAGENT_HOME=$(REPO)/.sa SA_ALLOW_DEV=1 SA_CLI=make

# 在 .sa 运行时根里执行库函数
define dev
$(DEV_ENV) bash -c 'set -e; . "$(REPO)/lib/superagent.sh"; . "$(REPO)/lib/dev.sh"; $(1)'
endef

.DEFAULT_GOAL := help

help:
	@printf '%s\n' \
	  'dsh-superagent 开发命令（运行时根：.sa）' \
	  '' \
	  '  make doctor | install | start | stop | restart | status | logs | open' \
	  '  make env | creds | versions | tmux | uninstall' \
	  '  make release | link | build | test | lint | sync | setup' \
	  '  make qoder-install | qoder-pat | qoder-status' \
	  '  make tools-install | tools-check | tools-fix-bundle | cnb-config' \
	  '  make upgrade ARGS="--release <tgz>"   # 升级 .sa 实例' \
	  '  make cli | install-cli               # 生成/安装独立运行时 dshsactl' \
	  '' \
	  '使用者请用 ./bin/dshsactl ...（运行时根 ~/.local/share/dsh-superagent）'

doctor:
	@$(call dev,cmd_doctor)

install:
	@$(call dev,cmd_install_dev)

start:
	@$(call dev,cmd_start)

stop:
	@$(call dev,cmd_stop)

restart:
	@$(call dev,cmd_restart)

status:
	@$(call dev,cmd_status)

logs:
	@$(call dev,cmd_logs "$(ARGS)")

open:
	@$(call dev,cmd_open)

env:
	@$(call dev,cmd_env)

creds:
	@$(call dev,cmd_creds)

versions:
	@$(call dev,cmd_versions)

upgrade:
	@$(call dev,cmd_upgrade $(ARGS))

rollback:
	@$(call dev,cmd_rollback)

tmux:
	@$(call dev,cmd_tmux $(ARGS))

uninstall:
	@$(call dev,cmd_uninstall)

release:
	@$(call dev,cmd_release)

link:
	@$(call dev,cmd_link)

build:
	@$(call dev,cmd_build)

test:
	@$(call dev,cmd_test)

lint:
	@$(call dev,cmd_lint)

sync:
	@$(call dev,cmd_sync)

setup:
	@$(call dev,cmd_setup)

qoder-install:
	@$(call dev,cmd_qoder install)

qoder-pat:
	@$(call dev,cmd_qoder pat)

qoder-status:
	@$(call dev,cmd_qoder status)

tools-install:
	@$(call dev,cmd_tools install)

tools-check:
	@$(call dev,cmd_tools check)

tools-fix-bundle:
	@$(call dev,cmd_tools fix-bundle)

cnb-config:
	@$(call dev,cmd_cnb_config)

cli:
	@./scripts/build-cli.sh dist/dshsactl

install-cli: cli
	@install -d "$(PREFIX)/bin"
	@install -m 755 dist/dshsactl "$(PREFIX)/bin/dshsactl"
	@echo "installed $(PREFIX)/bin/dshsactl"

.PHONY: help doctor install start stop restart status logs open env creds versions upgrade rollback tmux uninstall release link build test lint sync setup qoder-install qoder-pat qoder-status tools-install tools-check tools-fix-bundle cnb-config cli install-cli
