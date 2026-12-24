#!/usr/bin/env bash
# End-to-end test of the agent with the reference config (config/agent.yaml):
#   a local "hub" (this same binary: OTLP/gRPC with TLS and a bearer token,
#   debug exporter) and a fake jmdn /metrics endpoint.
# Checks: data arrives with the node's identity; the hub's certificate name is
# verified; a hub outage is bridged by the disk queue, also across an agent
# restart; a wrong token is not retried (contract: 401 = fix the token); jmdn's
# ion logs and traces (config/ion.yaml, its receiver unchanged: plain gRPC on the
# default ion address) arrive with the agent's node identity and service.name
# "jmdn" whatever the sender set; the WARN floor drops INFO.
# Needs: openssl, python3, curl. Uses ports 24317, 24319, 16317 (the default ion
# address), 19090, 23133, 28888 on 127.0.0.1.
set -euo pipefail
BIN=$(readlink -f "${1:?usage: scripts/e2e.sh path/to/jmdt-otel-agent}")
ROOT=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d)
pids=()
cleanup() { for p in "${pids[@]}"; do kill "$p" 2>/dev/null || true; done; wait 2>/dev/null || true; rm -rf "$W"; }
trap cleanup EXIT
fail() { echo "FAIL $*"; echo "--- agent log (tail)"; tail -n 30 "$W"/agent*.log 2>/dev/null || true; exit 1; }
ok() { echo "ok   $*"; }

cd "$W"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout ca.key -out ca.crt -days 1 -subj /CN=e2e-ca 2>/dev/null
openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout hub.key -out hub.csr -subj /CN=otlp.jmdt.io 2>/dev/null
printf 'subjectAltName=DNS:otlp.jmdt.io\n' > ext
openssl x509 -req -in hub.csr -CA ca.crt -CAkey ca.key -CAcreateserial -out hub.crt -days 1 -extfile ext 2>/dev/null
echo e2e-token > hub-tokens
echo e2e-token > token
mkdir jmdn
printf '# TYPE jmdn_block_height gauge\njmdn_block_height 29817\n# TYPE jmdn_node_is_sequencer gauge\njmdn_node_is_sequencer 0\n' > jmdn/metrics

cat > hub.yaml <<EOF
extensions:
  bearertokenauth/in: {filename: $W/hub-tokens}
receivers:
  otlp:
    protocols:
      grpc:
        endpoint: 127.0.0.1:24317
        tls: {cert_file: $W/hub.crt, key_file: $W/hub.key}
        auth: {authenticator: bearertokenauth/in}
exporters:
  debug: {verbosity: detailed}
service:
  extensions: [bearertokenauth/in]
  telemetry: {metrics: {level: none}}
  pipelines:
    metrics: {receivers: [otlp], exporters: [debug]}
    logs: {receivers: [otlp], exporters: [debug]}
    traces: {receivers: [otlp], exporters: [debug]}
EOF

# A stand-in for ion (this same binary): takes OTLP/JSON from curl and sends it
# on as ion does, plain gRPC to the agent's default ion address, unchanged.
cat > ion-sender.yaml <<EOF
receivers:
  otlp:
    protocols:
      http: {endpoint: 127.0.0.1:24319}
exporters:
  otlp_grpc:
    endpoint: 127.0.0.1:16317
    tls: {insecure: true}
service:
  telemetry: {metrics: {level: none}}
  pipelines:
    logs: {receivers: [otlp], exporters: [otlp_grpc]}
    traces: {receivers: [otlp], exporters: [otlp_grpc]}
EOF

# Test-only overrides merged over the reference config: local paths, the test
# CA, 5 s intervals. The endpoint is an IP address, so the certificate is only
# accepted through tls.server_name_override (otlp.jmdt.io), as on GCP nodes.
# Optional sources as the installer would add them: systemd only with D-Bus,
# chrony only with chronyd running; jmdn always (a fake endpoint below).
frags=(--config "$ROOT/config/jmdn.yaml" --config "$ROOT/config/ion.yaml")
if [ -S /run/dbus/system_bus_socket ] || [ -S /var/run/dbus/system_bus_socket ]; then
  frags+=(--config "$ROOT/config/systemd.yaml"); with_systemd=1
else
  with_systemd=0; echo "note no D-Bus system bus here: systemd.yaml left out of this run"
fi
if pgrep -x chronyd > /dev/null; then frags+=(--config "$ROOT/config/chrony.yaml"); fi
cat > override.yaml <<EOF
extensions:
  bearertokenauth/hub: {filename: $W/token}
  file_storage/queue: {directory: $W/queue, compaction: {directory: $W/queue}}
  health_check: {endpoint: 127.0.0.1:23133}
exporters:
  otlp_grpc/hub:
    tls: {ca_file: $W/ca.crt}
    retry_on_failure: {initial_interval: 1s, max_interval: 3s}
receivers:
  # ion's receiver (otlp/ion) is not overridden: the agent listens where ion.yaml says
  host_metrics: {collection_interval: 5s}
  systemd: {collection_interval: 5s}
  prometheus/jmdn:
    config:
      scrape_configs:
        - job_name: jmdn
          scrape_interval: 5s
          scrape_timeout: 3s
          static_configs: [{targets: ["127.0.0.1:19090"]}]
  prometheus/self:
    config:
      scrape_configs:
        - job_name: jmdt-otel-agent
          scrape_interval: 5s
          static_configs: [{targets: ["127.0.0.1:28888"]}]
          metric_relabel_configs:
            - {source_labels: [__name__], regex: "otelcol_exporter_queue_(size|capacity)", action: keep}
service:
  telemetry: {metrics: {readers: [{pull: {exporter: {prometheus: {host: 127.0.0.1, port: 28888}}}}]}}
EOF

start_hub() { "$BIN" --config hub.yaml > "$1" 2>&1 & hub_pid=$!; pids+=("$hub_pid"); sleep 1; }
start_agent() {
  # JMDT_ION_LISTEN unset: the default ion address from config/ion.yaml
  env -u JMDT_ION_LISTEN JMDT_NODE_NAME=e2e-node JMDT_ROLE=validator JMDT_OTEL_ENDPOINT=127.0.0.1:24317 \
    "$BIN" --config "$ROOT/config/agent.yaml" "${frags[@]}" --config override.yaml > "$1" 2>&1 & agent_pid=$!; pids+=("$agent_pid")
}
count() { grep -a -c "ResourceMetrics #" "$1" || true; }
stamps() { grep -a -A12 "Name: system.uptime" "$@" | grep -a "^Timestamp:" | awk '{print $2"T"$3}' | cut -c1-19 | sort -u; }

python3 -m http.server 19090 --bind 127.0.0.1 --directory jmdn > /dev/null 2>&1 & pids+=($!)
"$BIN" --config ion-sender.yaml > ion-sender.log 2>&1 & pids+=($!)
start_hub hub1.log
start_agent agent1.log

# 1. data arrives, with the node identity the hub expects (CONTRACT.md)
for _ in $(seq 1 30); do [ "$(count hub1.log)" -ge 10 ] && break; sleep 1; done
[ "$(count hub1.log)" -ge 10 ] || fail "no data at the hub after 30 s"
kill -0 "$agent_pid" 2>/dev/null || fail "agent exited"
curl -fsS http://127.0.0.1:23133/ > /dev/null || fail "health_check does not answer"
for want in "service.instance.id: Str(e2e-node)" "host.name: Str(e2e-node)" "jmdt.role: Str(validator)" \
            "service.name: Str(jmdt-otel-agent)" "service.name: Str(jmdn)"; do
  grep -a -q -- "-> $want" hub1.log || fail "resource attribute missing at the hub: $want"
done
grep -a -q -- "-> server.address" hub1.log && fail "server.address should be removed from jmdn resources"
for m in system.cpu.time system.memory.usage system.filesystem.usage system.disk.io system.network.io \
         system.uptime system.linux.memory.available system.memory.limit jmdn_block_height up otelcol_exporter_queue_size; do
  grep -a -q -- "-> Name: $m\$" hub1.log || fail "metric missing at the hub: $m"
done
if [ "$with_systemd" = 1 ]; then
  grep -a -q -- "-> Name: systemd.unit.state\$" hub1.log || fail "metric missing at the hub: systemd.unit.state"
fi
ok "data arrives over TLS (name otlp.jmdt.io checked) with token; node identity and metrics present"

# 2. hub outage: points taken while the hub is down arrive afterwards,
#    also across an agent restart (the queue is on disk)
kill "$hub_pid"; wait "$hub_pid" 2>/dev/null || true
down_from=$(date -u +%Y-%m-%dT%H:%M:%S)
sleep 12
kill -TERM "$agent_pid"; wait "$agent_pid" 2>/dev/null || true
[ -s "$W/queue/exporter_otlp_grpc_hub_metrics" ] || fail "no disk queue file while the hub was down"
start_agent agent2.log
sleep 3
start_hub hub2.log
sleep 15
got=$(stamps hub2.log | awk -v t="$down_from" '$1 >= t' | head -1)
[ -n "$got" ] || fail "no points from the outage window reached the hub"
# the outage started at $down_from; the first queued point must be from within the first 6 s of it
first=$(stamps hub2.log | awk -v t="$down_from" '$1 >= t' | head -1)
gap=$(( $(date -u -d "$first" +%s) - $(date -u -d "$down_from" +%s) ))
[ "$gap" -le 6 ] || fail "points from the start of the outage are missing (first at $first, outage from $down_from)"
ok "hub outage bridged by the disk queue, across an agent restart (first queued point $first)"

# 3. wrong token: not retried, logged; delivery resumes when the token is right
echo wrong-token > hub-tokens
sleep 8
grep -a -q "code = Unauthenticated" agent2.log || fail "no Unauthenticated error with a wrong token"
grep -a "code = Unauthenticated" agent2.log | grep -a -q "Permanent error" || fail "Unauthenticated was retried (expected a permanent error)"
echo e2e-token > hub-tokens
sleep 4
n1=$(count hub2.log); sleep 15; n2=$(count hub2.log)   # the queue flushes every 10 s
[ "$n2" -gt "$n1" ] || fail "delivery did not resume after the token was fixed"
ok "wrong token: permanent error, not retried; delivery resumes after the fix"

# 4. jmdn's ion telemetry (config/ion.yaml): log records and a span, as ion
#    sends them (plain gRPC to the default ion address, through the stand-in),
#    reach the hub with the agent's node identity, not the sender's own, and
#    service.name "jmdn" whatever the sender set (jmdn, an alias, empty, none);
#    an INFO record is dropped by the WARN floor
now=$(date +%s%N)
curl -fsS -H 'Content-Type: application/json' http://127.0.0.1:24319/v1/logs -d '{"resourceLogs":[
  {"resource":{"attributes":[
    {"key":"service.name","value":{"stringValue":"jmdn"}},{"key":"host.name","value":{"stringValue":"jmdn-reported-name"}}]},
   "scopeLogs":[{"logRecords":[
    {"timeUnixNano":"'"$now"'","severityNumber":13,"severityText":"WARN","body":{"stringValue":"e2e-ion-log-line"}},
    {"timeUnixNano":"'"$now"'","severityNumber":9,"severityText":"INFO","body":{"stringValue":"e2e-ion-info-line"}}]}]},
  {"resource":{"attributes":[
    {"key":"service.name","value":{"stringValue":"e2e-node-alias"}},{"key":"host.name","value":{"stringValue":"jmdn-reported-name"}},
    {"key":"service.name","value":{"stringValue":"e2e-dup-name"}},{"key":"host.name","value":{"stringValue":"jmdn-reported-name"}},
    {"key":"jmdt.role","value":{"stringValue":"e2e-dup-role"}},{"key":"jmdt.role","value":{"stringValue":"e2e-dup-role"}}]},
   "scopeLogs":[{"logRecords":[
    {"timeUnixNano":"'"$now"'","severityNumber":13,"severityText":"WARN","body":{"stringValue":"e2e-ion-alias-line"}}]}]},
  {"resource":{"attributes":[
    {"key":"service.name","value":{"stringValue":""}},{"key":"host.name","value":{"stringValue":"jmdn-reported-name"}}]},
   "scopeLogs":[{"logRecords":[
    {"timeUnixNano":"'"$now"'","severityNumber":13,"severityText":"WARN","body":{"stringValue":"e2e-ion-empty-line"}}]}]},
  {"resource":{"attributes":[
    {"key":"host.name","value":{"stringValue":"jmdn-reported-name"}}]},
   "scopeLogs":[{"logRecords":[
    {"timeUnixNano":"'"$now"'","severityNumber":13,"severityText":"WARN","body":{"stringValue":"e2e-ion-unnamed-line"}}]}]}]}' > /dev/null \
  || fail "ion stand-in does not accept log records"
curl -fsS -H 'Content-Type: application/json' http://127.0.0.1:24319/v1/traces -d '{"resourceSpans":[{"resource":{"attributes":[
  {"key":"service.name","value":{"stringValue":"e2e-node-alias"}},{"key":"host.name","value":{"stringValue":"jmdn-reported-name"}}]},"scopeSpans":[{"spans":[{"traceId":"5b8efff798038103d269b633813fc60c",
  "spanId":"eee19b7ec3c1b174","name":"e2e-ion-span","kind":1,"startTimeUnixNano":"'"$now"'","endTimeUnixNano":"'"$now"'"}]}]}]}' > /dev/null \
  || fail "ion stand-in does not accept a span"
for _ in $(seq 1 30); do
  grep -a -q "e2e-ion-span" hub2.log && grep -a -q "e2e-ion-log-line" hub2.log && grep -a -q "e2e-ion-alias-line" hub2.log \
    && grep -a -q "e2e-ion-empty-line" hub2.log && grep -a -q "e2e-ion-unnamed-line" hub2.log && break
  sleep 1
done
grep -a -q "e2e-ion-span" hub2.log || fail "ion span did not reach the hub (sent to the default ion address 127.0.0.1:16317)"
# the resource block printed by the hub for the record (from its ResourceLog / ResourceSpans line)
block_of() { awk -v start="$1" -v want="$2" 'index($0, start) {b=""} {b=b $0 "\n"} index($0, want) {printf "%s", b; exit}' hub2.log; }
# ion_record <body> <service.name expected>: the record arrived with the agent's
# node identity (the sender's own host.name gone) and exactly that service.name
ion_record() {
  local blk
  grep -a -q "Body: Str($1)" hub2.log || fail "ion log record $1 did not reach the hub (sent to the default ion address 127.0.0.1:16317)"
  blk=$(block_of "ResourceLog #" "Body: Str($1)")
  [ -n "$blk" ] || fail "ion log record block $1 not found at the hub"
  echo "$blk" | grep -a -q -- "-> service.instance.id: Str(e2e-node)" || fail "ion log record $1 without the agent's node identity"
  echo "$blk" | grep -a -q -- "-> host.name: Str(e2e-node)" || fail "ion log record $1 kept the sender's own host.name"
  echo "$blk" | grep -a -q -- "-> jmdt.role: Str(validator)" || fail "ion log record $1 without the agent's role"
  if echo "$blk" | grep -a -q "jmdn-reported-name"; then fail "the sender's own host.name reached the hub ($1)"; fi
  local k
  for k in service.name service.instance.id host.name jmdt.role; do
    [ "$(echo "$blk" | grep -a -c -- "-> $k: ")" = 1 ] || fail "ion log record $1: not exactly one $k"
  done
  if echo "$blk" | grep -a -q "e2e-dup-"; then fail "a sender's repeated identity key reached the hub ($1)"; fi
  echo "$blk" | grep -a -q -- "-> service.name: Str($2)\$" || fail "ion log record $1: service.name at the hub is not $2"
}
ion_record e2e-ion-log-line jmdn      # sender set jmdn
ion_record e2e-ion-alias-line jmdn    # sender set another name (e.g. its alias), and repeated identity keys: one of each, the agent's
ion_record e2e-ion-empty-line jmdn    # sender set an empty name: replaced
ion_record e2e-ion-unnamed-line jmdn  # sender set none: added
grep -a -q "e2e-ion-info-line" hub2.log && fail "an INFO record passed the WARN floor"
sblk=$(block_of "ResourceSpans #" "e2e-ion-span")
[ -n "$sblk" ] || fail "ion span block not found at the hub"
echo "$sblk" | grep -a -q -- "-> service.instance.id: Str(e2e-node)" || fail "ion span without the agent's node identity"
echo "$sblk" | grep -a -q -- "-> host.name: Str(e2e-node)" || fail "ion span kept jmdn's own host.name"
echo "$sblk" | grep -a -q -- "-> service.name: Str(jmdn)\$" || fail "ion span: service.name at the hub is not jmdn"
[ -e "$W/queue/exporter_otlp_grpc_hub_logs" ] || fail "ion logs have no disk queue of their own"
ok "ion: gRPC to 127.0.0.1:16317; WARN records and a span arrive with the agent's node identity; service.name always jmdn (set, alias, empty, none); one of each identity key even when the sender repeats them; INFO dropped by the floor"

rss=$(awk '/VmRSS/{print $2}' "/proc/$agent_pid/status")
ok "agent RSS ${rss} kB"
echo "PASS e2e"
