# Changelog

## 0.167.0-jmdt.1 (2026-12-18)

First version.
- OpenTelemetry Collector 0.167.0 build (Go 1.27.5): receivers `host_metrics`,
  `systemd`, `chrony`, `prometheus` (no service discovery), `journald`, `otlp`;
  processors `memory_limiter`, `resource`, `filter`; exporters `otlp_grpc`,
  `debug`; extensions `bearertokenauth`, `file_storage`, `health_check`.
- Configuration: `config/agent.yaml` (host metrics and the agent's own queue
  health, always) plus optional `systemd.yaml`, `chrony.yaml`, `jmdn.yaml` for
  sources the node has, and `ion.yaml` for jmdn's own logs (WARN and above) and
  traces from ion (OTLP/gRPC on 127.0.0.1:4317, sent on with the agent's token,
  queue and node identity); to the hub over OTLP/gRPC with TLS and a token file;
  64 MiB disk queue per signal (metrics; with `ion.yaml` also logs and traces;
  each file capped at 256 MiB, recreated if damaged); node identity
  from `JMDT_NODE_NAME` and `JMDT_ROLE`.
- systemd unit with memory/CPU caps, sandboxing and a start limit.
- CI: build and end-to-end test on amd64 and arm64. Release (tags on `main` only):
  tarballs, SHA256SUMS, CycloneDX SBOMs, GitHub build attestation.
