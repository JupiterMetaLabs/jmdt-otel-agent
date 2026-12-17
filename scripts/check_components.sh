#!/usr/bin/env bash
# The binary must contain exactly the components the reference config and
# jmdt-ops rely on. Fails when one is missing (a manifest edit dropped it).
set -euo pipefail
f=${1:?components file}
need=(host_metrics systemd chrony prometheus journald otlp memory_limiter resource filter otlp_grpc debug bearertokenauth file_storage health_check)
missing=0
for c in "${need[@]}"; do
  grep -Eq "^\s+- name: ${c}$" "$f" || { echo "FAIL component missing: $c"; missing=1; }
done
[ "$missing" = 0 ] && echo "ok   components: ${need[*]}"
exit "$missing"
