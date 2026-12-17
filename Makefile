# jmdt-otel-agent build. Requires only Go (the pinned toolchain is fetched by
# GOTOOLCHAIN on first use). Every version is pinned here and in
# builder-config.yaml.
OTEL_VERSION      := 0.167.0
GO_TOOLCHAIN      := go1.27.5
CYCLONEDX_VERSION := v1.12.0
VERSION           := $(shell awk '/^  version:/{print $$2}' builder-config.yaml)

export GOTOOLCHAIN := $(GO_TOOLCHAIN)
export CGO_ENABLED := 0
GOARCH ?= $(shell env -u GOARCH go env GOARCH)
GOBIN  := $(CURDIR)/.tools
BIN    := _build/jmdt-otel-agent
DIST   := dist

.PHONY: help tools build validate test e2e sbom package check clean version

help:
	@echo "make build      build $(BIN) for GOARCH=$(GOARCH)"
	@echo "make check      build + validate the reference config + component list + e2e test"
	@echo "make package    tarball + SBOM in $(DIST)/ (GOARCH=amd64|arm64)"
	@echo "make clean"

version:
	@echo $(VERSION)

tools:
	@mkdir -p $(GOBIN)
	# tools run on this machine: never cross-compile them (GOARCH may be set for the agent)
	env -u GOARCH -u GOOS GOBIN=$(GOBIN) go install go.opentelemetry.io/collector/cmd/builder@v$(OTEL_VERSION)
	env -u GOARCH -u GOOS GOBIN=$(GOBIN) go install github.com/CycloneDX/cyclonedx-gomod/cmd/cyclonedx-gomod@$(CYCLONEDX_VERSION)

build: tools
	GOARCH=$(GOARCH) $(GOBIN)/builder --config builder-config.yaml

validate:
	JMDT_NODE_NAME=ci-node JMDT_ROLE=validator $(BIN) validate --config config/agent.yaml
	JMDT_NODE_NAME=ci-node JMDT_ROLE=validator $(BIN) validate --config config/agent.yaml \
	  --config config/systemd.yaml --config config/chrony.yaml --config config/jmdn.yaml --config config/ion.yaml
	$(BIN) components > _build/components.txt
	scripts/check_components.sh _build/components.txt

e2e:
	scripts/e2e.sh $(BIN)

test: validate e2e

check: build test

sbom:
	@mkdir -p $(DIST)
	# SBOM from the module list embedded in the built binary (exactly what shipped)
	$(GOBIN)/cyclonedx-gomod bin -json -licenses -version v$(VERSION) \
	  -output $(DIST)/jmdt-otel-agent_$(VERSION)_linux_$(GOARCH).sbom.cdx.json $(BIN)

package: sbom
	@mkdir -p $(DIST)/stage/jmdt-otel-agent_$(VERSION)_linux_$(GOARCH)
	cp $(BIN) config/agent.yaml config/systemd.yaml config/chrony.yaml config/jmdn.yaml config/ion.yaml packaging/jmdt-otel-agent.service packaging/agent.env.example LICENSE README.md \
	  $(DIST)/stage/jmdt-otel-agent_$(VERSION)_linux_$(GOARCH)/
	tar -C $(DIST)/stage --owner=0 --group=0 --numeric-owner --mtime='2026-01-01 00:00:00Z' --sort=name \
	  -czf $(DIST)/jmdt-otel-agent_$(VERSION)_linux_$(GOARCH).tar.gz jmdt-otel-agent_$(VERSION)_linux_$(GOARCH)
	rm -rf $(DIST)/stage

clean:
	rm -rf _build $(DIST) .tools
