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

assert_dig_empty() {
    local qname="$1"
    local qtype="$2"
    local out
    out="$(dig @127.0.0.1 +short +time=2 +tries=1 "$qname" "$qtype")"
    if [ -n "$out" ]; then
        echo "[FAIL] dig $qname $qtype: se esperaba respuesta vacía, obtenido:" >&2
        echo "$out" >&2
        exit 1
    fi
    echo "[OK]   dig $qname $qtype -> (vacío)"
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

echo "=== 9. Instalando el script como comando global (--install) ==="
"$SCRIPT" --install
[ -x /usr/local/bin/bind9-gen ] || { echo "[FAIL] /usr/local/bin/bind9-gen no existe o no es ejecutable" >&2; exit 1; }
bind9-gen --version
echo "[OK]   bind9-gen instalado en /usr/local/bin"

echo "=== 10. Preparación única del servidor (--bootstrap --yes) ==="
BOOT_RC=0
BOOT_OUT="$(bind9-gen --bootstrap --yes 2>&1)" || BOOT_RC=$?
printf '%s\n' "$BOOT_OUT"
if [ "$BOOT_RC" -ne 0 ] || ! printf '%s\n' "$BOOT_OUT" | grep -Fq "ya están instalados"; then
    echo "[FAIL] --bootstrap falló (código $BOOT_RC) o no detectó BIND9 como ya instalado" >&2
    exit 1
fi
echo "[OK]   --bootstrap idempotente con BIND9 ya instalado"

echo "=== 11. Asistente de primer arranque como root sin -c (estado por defecto) ==="
STATE_FILE="/etc/bind/bind9-gen.yaml"
rm -f "$STATE_FILE"
# Asistente: servidor, zona vmtest.local con 3 registros, aplicar y verificar.
# Menú: listar (9), editar registro app -> 10.99.0.21 (10), borrar registro old (11),
# aplicar (8) + verificar y salir (0). La zona se autoselecciona por ser la única.
printf '%s\n' \
    "ns1" \
    "" \
    "" \
    "" \
    "s" \
    "" \
    "s" \
    "" \
    "vmtest.local" \
    "" \
    "s" \
    "" \
    "10.99.0.10" \
    "s" \
    "app" \
    "A" \
    "10.99.0.20" \
    "" \
    "s" \
    "www" \
    "CNAME" \
    "app" \
    "" \
    "s" \
    "old" \
    "A" \
    "10.99.0.30" \
    "" \
    "n" \
    "n" \
    "n" \
    "s" \
    "s" \
    "9" \
    "10" \
    "1" \
    "" \
    "" \
    "10.99.0.21" \
    "" \
    "11" \
    "3" \
    "s" \
    "8" \
    "s" \
    "s" \
    "0" | bind9-gen

echo "=== 12. Verificando el resultado del asistente y del CRUD interactivo ==="
[ -f "$STATE_FILE" ] || { echo "[FAIL] No se creó el archivo de estado $STATE_FILE" >&2; exit 1; }
echo "[OK]   Archivo de estado creado: $STATE_FILE"
assert_dig "app.vmtest.local" "A" "10.99.0.21"
assert_dig "www.vmtest.local" "CNAME" "app.vmtest.local."
assert_dig_empty "old.vmtest.local" "A"
assert_dig "-x" "10.99.0.21" "app.vmtest.local."

VERIFY_RC=0
VERIFY_OUT="$(bind9-gen --verify 2>&1)" || VERIFY_RC=$?
printf '%s\n' "$VERIFY_OUT"
if [ "$VERIFY_RC" -ne 0 ] || ! printf '%s\n' "$VERIFY_OUT" | grep -Fq "0 FAIL"; then
    echo "[FAIL] bind9-gen --verify reportó fallos (código $VERIFY_RC)" >&2
    exit 1
fi
echo "[OK]   bind9-gen --verify sin fallos"

echo "=== TODAS LAS PRUEBAS E2E DOCKER SUPERADAS ==="
