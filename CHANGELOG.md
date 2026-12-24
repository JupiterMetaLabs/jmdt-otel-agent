# Changelog

## 0.167.0-jmdt.2 (2026-12-24)

- `ion.yaml`: the ion receiver's default address is now `127.0.0.1:16317`
  (was `127.0.0.1:4317`, the standard OTLP port that other OTLP tools also
  use). Still plain gRPC on loopback only.
- Docs: `service.name` on what ion sends stays always `jmdn` (`upsert`, as
  in jmdt.1), whatever jmdn.yaml `logging.service_name` says (an alias or an
  empty value included), so jmdn's logs and traces share one name at the hub
  on every node; with its own port, only jmdn sends to this receiver.
  `service.instance.id`, `host.name` and `jmdt.role` are always the agent's.
- `ion.yaml`: a resource that carries one of these four keys more than once
  now arrives with exactly one of each, the agent's (every copy is removed
  first; before, only the first copy was replaced). jmdn never repeats them.
- Docs: jmdn's `logging.otel.level` sets ion's export level (the old comment
  said jmdn had none); set it to `warn` to match the agent's WARN floor.
- e2e: ion records are sent over gRPC to the default ion address, as ion sends
  them; checks that `service.name` arrives as exactly one `jmdn` whether the
  sender set `jmdn`, another name, an empty name or none, and exactly one of
  each identity key when a sender repeats them.

Upgrade: operators who set `JMDT_ION_LISTEN` explicitly are unaffected.
jmdn.yaml `logging.otel.endpoint` must always match the agent's ion listen
address, and jmdn reads jmdn.yaml only when it starts. Nodes using `ion.yaml`
on the default address: upgrade the agent, then change jmdn.yaml
`logging.otel.endpoint` to `127.0.0.1:16317` and restart jmdn (until jmdn
restarts, ion cannot deliver and drops jmdn's logs and traces; jmdn is not
blocked). To avoid a jmdn restart now, set `JMDT_ION_LISTEN=127.0.0.1:4317`
before upgrading, and move both to `127.0.0.1:16317` at the next planned jmdn
restart.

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
