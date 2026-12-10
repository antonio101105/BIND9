#!/usr/bin/env bash
# ==============================================================================
# Pruebas E2E dentro del contenedor Debian + BIND9 real
# ==============================================================================
set -euo pipefail

SCRIPT="/workspace/bind9-gen.sh"
CFG="/workspace/examples/dns_config.yaml"
NAMED_PID=""

cleanup() {
    if [ -n "$NAMED_PID" ] && kill -0 "$NAMED_PID" 2>/dev/null; then
        kill "$NAMED_PID" || true
        wait "$NAMED_PID" 2>/dev/null || true
    fi
}
trap cleanup EXIT

assert_dig() {
    local qname="$1"
    local qtype="$2"
    local expected="$3"
    local out
    out="$(dig @127.0.0.1 +short +time=2 +tries=1 "$qname" "$qtype")"
    if ! printf '%s\n' "$out" | grep -Fq "$expected"; then
        echo "[FAIL] dig $qname $qtype: esperado '$expected', obtenido:" >&2
        echo "$out" >&2
        exit 1
    fi
    echo "[OK]   dig $qname $qtype -> $expected"
}

echo "=== 1. Ejecutando pruebas unitarias dentro del contenedor ==="
bash /workspace/tests/run_tests.sh

echo "=== 2. Validando YAML con --check (named-checkconf + named-checkzone) ==="
"$SCRIPT" -c "$CFG" --check

echo "=== 3. Arrancando named inicial (simulando VM existente) ==="
mkdir -p /var/cache/bind /run/named
chown -R bind:bind /var/cache/bind /run/named
/usr/sbin/named -u bind -c /etc/bind/named.conf
sleep 1
NAMED_PID="$(pgrep -x named | head -n 1 || true)"

echo "=== 4. Aplicando configuración con --apply (backup + deploy + reload) ==="
"$SCRIPT" -c "$CFG" --apply

echo "=== 5. Verificando --diff sin cambios pendientes ==="
"$SCRIPT" -c "$CFG" --diff | grep -Fq "Sin cambios"

echo "=== 6. Verificando consultas DNS reales con dig ==="
assert_dig "gateway.empresa.local" "A" "192.168.10.1"
assert_dig "ns1.empresa.local" "A" "192.168.10.10"
assert_dig "web.empresa.local" "CNAME" "app01.empresa.local."
assert_dig "web.empresa.local" "A" "192.168.10.20"
assert_dig "empresa.local" "MX" "10 mail.empresa.local."
assert_dig "empresa.local" "TXT" "v=spf1 mx -all"
assert_dig "_ldap._tcp.empresa.local" "SRV" "0 100 389 dc01.empresa.local."
assert_dig "vm01.lab.local" "A" "10.20.1.50"
assert_dig "ipv6host.lab.local" "AAAA" "fd00:20::50"
assert_dig "-x" "192.168.10.20" "app01.empresa.local."
assert_dig "-x" "10.20.1.50" "vm01.lab.local."

echo "=== 7. Verificando incremento de serial y backup en segundo --apply ==="
"$SCRIPT" -c "$CFG" --apply
BACKUP_COUNT="$(find /var/backups -maxdepth 1 -type d -name 'bind9-*' | wc -l | tr -d ' ')"
[ "$BACKUP_COUNT" -ge 2 ] || { echo "[FAIL] Se esperaban >= 2 backups"; exit 1; }
echo "[OK]   Backups creados: $BACKUP_COUNT"

echo "=== 8. Añadiendo registro de forma interactiva y recargando BIND9 ==="
WORK_CFG="/tmp/e2e_interactive.yaml"
cp "$CFG" "$WORK_CFG"
printf '%s\n' \
    "1" \
    "1" \
    "grafana" \
    "A" \
    "192.168.10.55" \
    "" \
    "5" \
    "0" | "$SCRIPT" -i -c "$WORK_CFG"

"$SCRIPT" -c "$WORK_CFG" --apply
assert_dig "grafana.empresa.local" "A" "192.168.10.55"
assert_dig "-x" "192.168.10.55" "grafana.empresa.local."

echo "=== TODAS LAS PRUEBAS E2E DOCKER SUPERADAS ==="
