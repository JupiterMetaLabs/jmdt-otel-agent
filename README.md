# jmdt-otel-agent

The telemetry agent for JMDN nodes. It runs next to jmdn on every node, collects
what jmdn itself cannot see (the machine, the services around jmdn, the clock) and
jmdn's own status metrics, and sends everything to a JMDT observability hub over
one authenticated, buffered OTLP connection.

It is a small build of the [OpenTelemetry Collector](https://opentelemetry.io/docs/collector/)
(made with the OpenTelemetry Collector Builder) that holds only the components below,
so it is much smaller than the general-purpose `otelcol-contrib`.
If this build ever has a problem, `otelcol-contrib` of the same version runs the
same configuration.

## Why a separate agent (and not inside jmdn)

| | Inside jmdn (e.g. through ion) | jmdt-otel-agent |
| --- | --- | --- |
| jmdn crashed, hung or stopped for maintenance | silent exactly when needed | keeps reporting, incl. restarts |
| Host, disk, Postgres, Redis, clock | not jmdn's job; would run inside the consensus process | own process, own memory and CPU caps |
| Hub unreachable | in-memory retry, then lost | bounded disk queue, sent when the hub is back |
| Change what is collected | new jmdn release | config change, jmdn untouched |

ion stays jmdn's library for its own traces, logs and metrics.

## What it collects

| Source | How | Interval | Config file |
| --- | --- | --- | --- |
| CPU, load, memory (incl. available memory and total RAM), swap, disks, filesystems (ext4/xfs/btrfs), network, processes, uptime | `host_metrics` (reads `/proc`, `/sys`) | 30 s | `config/agent.yaml` (always) |
| The agent itself: exporter queue fill, send failures, memory | scrape of its own loopback metrics | 60 s | `config/agent.yaml` (always) |
| State, restarts, CPU and memory of `jmdn*`, `*orchestrator*`, `postgresql*`, `redis*`, `chrony`, the agent | `systemd` (D-Bus, read-only) | 30 s | `config/systemd.yaml`, when D-Bus is there |
| Clock offset and skew | `chrony` (chronyd's local command port, read-only) | 60 s | `config/chrony.yaml`, when chronyd runs |
| jmdn's status metrics and whether jmdn answers (`up`) | `prometheus` scrape of jmdn's loopback `/metrics` | 30 s | `config/jmdn.yaml`, when jmdn's metrics endpoint is on |
| jmdn's own logs, WARN and above (and traces, when jmdn's tracing is on) from ion | `otlp` receiver, gRPC on `127.0.0.1:16317` only (not the standard OTLP port 4317, which other OTLP tools use); jmdn.yaml `logging.otel.endpoint` points there (`insecure: true`, no headers: the agent adds the token; `level: warn`) | as ion sends (batches every 5 s) | `config/ion.yaml`, when jmdn's ion export is on and the port is free |

The optional files are separate because a missing source would otherwise stop
the agent (no D-Bus) or log an error every minute (no chronyd, no jmdn endpoint).

Every series and record carries `service.instance.id` and `host.name` (the node name),
`jmdt.role` (`validator` or `sequencer`) and `service.name` (`jmdn` for jmdn's
metrics, logs and traces, `jmdt-otel-agent` for the rest). The agent sets the
node identity itself, also on what ion sends, and always sets `service.name` to
`jmdn` there (ion's port is for jmdn only), whatever jmdn.yaml
`logging.service_name` says. The hub adds `jmdt.client_id`.

Not collected on purpose: jmdn's RPC is never called (every call logs a line and
reads Postgres). Logs from journald are built in for later and are off in the
reference configuration.

## Load and limits

- Reads only: `/proc`, `/sys`, D-Bus, one local HTTP GET of jmdn's `/metrics`
  every 30 s (no jmdn RPC calls).
- systemd caps: 384 MB memory (`MemoryMax`; Go heap limited to 180 MiB), 25 % of one CPU (`CPUQuota`),
  low CPU and IO weight. Measured: about 80 MB resident.
- To the hub: gRPC with TLS and a bearer token, gzip, batches up to 4 MiB,
  a few requests per minute (the hub allows 600 per node).
- Hub down: data waits in a disk queue (`/var/lib/jmdt-otel-agent`: 64 MiB of
  data, file capped at 256 MiB, per signal: metrics, and with `ion.yaml` also
  logs and traces) and is sent, oldest first, when the hub is back,
  also after an agent restart or reboot. When the queue is full, new data is
  refused. A file damaged by a crash is moved aside and a new one started.
  The damaged file stays next to it as `*.backup`: installers remove those.
  Last-resort recovery: stop the agent, delete `/var/lib/jmdt-otel-agent/queue`,
  start it (only queued data is lost).
- Wrong or revoked token (401): not retried; the agent logs it and drops that batch.

## Install

The managed fleet gets the agent from jmdt-ops; public operators from jmdn's v3
scripts. Both do these steps:

1. Download the release tarball for the architecture and verify it (next section).
2. `useradd --system --no-create-home --shell /usr/sbin/nologin jmdt-otel-agent`
3. Install `jmdt-otel-agent` to `/usr/local/bin/` (0755, root).
4. `/etc/jmdt-otel-agent/` (0750 root:jmdt-otel-agent) with `agent.yaml`, the
   optional files this node can use (`systemd.yaml` when
   `/run/dbus/system_bus_socket` exists, `chrony.yaml` when chronyd runs,
   `jmdn.yaml` when jmdn's metrics endpoint is on, `ion.yaml` when jmdn's ion
   export is on and nothing else listens on `127.0.0.1:16317`: a taken port stops
   the whole agent), `agent.env` (from
   `packaging/agent.env.example`, listing those files in `JMDT_OTEL_CONFIGS`)
   and `token` (the operator's hub token, one line); files 0640 root:jmdt-otel-agent.
5. Check `agent.env` before starting: systemd reads it literally (a `#` after a
   value becomes part of the value), so reject any value with whitespace other
   than between `JMDT_OTEL_CONFIGS` entries, a `#`, or `CHANGE_ME`.
6. Install `packaging/jmdt-otel-agent.service` to `/etc/systemd/system/`,
   then `systemctl daemon-reload && systemctl enable --now jmdt-otel-agent`.
7. Check: `systemctl is-active jmdt-otel-agent` and `curl -s 127.0.0.1:13133/`
   (health), `journalctl -u jmdt-otel-agent` for errors. A configuration that
   cannot start stops after 5 tries in 5 minutes (`systemctl status` shows why).

Settings (`agent.env`): `JMDT_NODE_NAME` (not purely numeric) and `JMDT_ROLE`
are required (the agent refuses to start without them). `JMDT_OTEL_ENDPOINT`
defaults to `otlp.jmdt.io:4317`. Fleet nodes inside the hub's cloud network use
the hub's internal address there and keep `JMDT_OTEL_TLS_SERVER_NAME=otlp.jmdt.io`,
so the certificate is still checked and no `/etc/hosts` entry is needed.

Never put the managed fleet's token in a public script or repo: each public
operator gets its own token from the hub's operators.

Keep `JMDT_ION_LISTEN` on loopback (the default): whatever reaches that port is
sent on with the node's hub token. jmdn in a container on a bridge network
cannot reach the host's loopback; do not open the port wider for it. jmdn.yaml
`logging.otel.endpoint` must be the same address as `JMDT_ION_LISTEN`; jmdn
reads it only when it starts, so restart jmdn after changing it.

## Verify a release

Each release has `SHA256SUMS`, a CycloneDX SBOM per architecture and a GitHub
build attestation: a signature, made by this repository's release workflow
without any stored key, that the files were built from a given commit here.

```
sha256sum -c --ignore-missing SHA256SUMS
gh attestation verify jmdt-otel-agent_<version>_linux_amd64.tar.gz --repo JupiterMetaLabs/jmdt-otel-agent \
  --signer-workflow JupiterMetaLabs/jmdt-otel-agent/.github/workflows/release.yml \
  --source-ref refs/tags/v<version> --deny-self-hosted-runners
```

The last three options make sure the files were built by this repository's
release workflow, for that tag, on GitHub's own runners. Releases are made only
from commits on `main`.

jmdt-ops pins each version by its sha256 in a reviewed change.

## Build

Needs Go (the pinned toolchain, Go 1.27.5, is fetched automatically) and, for
the end-to-end test, `openssl`, `python3` and `curl`.

```
make check     # build, validate config/agent.yaml, component list, end-to-end test
make package   # dist/: tarball and SBOM for GOARCH (amd64 or arm64)
```

`scripts/e2e.sh` starts a local hub (TLS with the name `otlp.jmdt.io`, bearer
token), a fake jmdn `/metrics` and the agent with the reference config (plus
`systemd.yaml` where D-Bus exists, as on GitHub's runners, and `ion.yaml`), then
checks: data and node identity arrive; a hub outage is bridged by the disk queue,
also across an agent restart; a wrong token is not retried; an ion log record and
span, sent over gRPC to the default ion port as ion sends them, arrive with the
agent's node identity and `service.name` `jmdn` (whatever name the sender set,
none or empty included), and INFO records dropped by the WARN floor.

## Release

1. Change `dist.version` in `builder-config.yaml` (and `OTEL_VERSION` and the
   module versions when upgrading OpenTelemetry) and add a `CHANGELOG.md` entry, by PR.
2. After merge, tag the merge commit `v<dist.version>` and push the tag.
   The `release` workflow builds amd64 and arm64 on native runners, runs
   `make check` on both, and publishes the tarballs, SBOMs, `SHA256SUMS` and
   the attestation.

Versions are `<OpenTelemetry version>-jmdt.<n>`, e.g. `0.167.0-jmdt.2`.

## License

Apache License 2.0, like the OpenTelemetry Collector it is built from.
