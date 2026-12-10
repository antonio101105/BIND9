#!/usr/bin/env bash
# ==============================================================================
# Pruebas unitarias y funcionales para bind9-gen.sh (Bash 3.2+)
# ==============================================================================
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT_DIR/bind9-gen.sh"

TMP_TEST="$(mktemp -d)"
trap 'rm -rf "$TMP_TEST"' EXIT

PASS=0
FAIL=0

pass() {
    PASS=$((PASS + 1))
    printf '[PASS] %s\n' "$1"
}

fail() {
    FAIL=$((FAIL + 1))
    printf '[FAIL] %s\n' "$1" >&2
}

assert_file_contains() {
    local file="$1"
    local pattern="$2"
    local desc="$3"
    if [ -f "$file" ] && grep -Fq "$pattern" "$file"; then
        pass "$desc"
    else
        fail "$desc (no se encontró '$pattern' en $file)"
    fi
}

assert_file_not_contains() {
    local file="$1"
    local pattern="$2"
    local desc="$3"
    if [ -f "$file" ] && ! grep -Fq "$pattern" "$file"; then
        pass "$desc"
    else
        fail "$desc (se encontró patrón inesperado '$pattern' en $file)"
    fi
}

assert_fails() {
    local desc="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        fail "$desc (debía fallar pero salió con 0)"
    else
        pass "$desc"
    fi
}

echo "=== Test 1: --init y generación básica ==="
"$SCRIPT" --init "$TMP_TEST/init.yaml" >/dev/null
"$SCRIPT" -c "$TMP_TEST/init.yaml" -o "$TMP_TEST/out_init" --skip-bind-check -q
assert_file_contains "$TMP_TEST/out_init/named.conf.options" 'version "not disclosed";' "--init genera options estándar"
assert_file_contains "$TMP_TEST/out_init/zones/db.homelab.local" 'mail.homelab.local.' "--init normaliza punto final en MX"

echo "=== Test 2: Generación completa desde examples/dns_config.yaml ==="
"$SCRIPT" -c "$ROOT_DIR/examples/dns_config.yaml" -o "$TMP_TEST/out_yaml" --skip-bind-check -q

assert_file_contains "$TMP_TEST/out_yaml/named.conf.options" '1.1.1.1;' "Forwarder 1.1.1.1 presente"
assert_file_contains "$TMP_TEST/out_yaml/named.conf.options" 'forward first;' "forward_mode first presente"
assert_file_contains "$TMP_TEST/out_yaml/named.conf.local" 'zone "empresa.local"' "Zona directa declarada en named.conf.local"
assert_file_contains "$TMP_TEST/out_yaml/named.conf.local" 'zone "10.168.192.in-addr.arpa"' "Zona inversa auto_ptr /24 declarada"
assert_file_contains "$TMP_TEST/out_yaml/named.conf.local" 'zone "20.10.in-addr.arpa"' "Zona inversa explícita /16 declarada"

Z_EMP="$TMP_TEST/out_yaml/zones/db.empresa.local"
assert_file_contains "$Z_EMP" 'SOA     ns1.empresa.local. admin.empresa.local.' "SOA con email convertido correctamente"
assert_file_contains "$Z_EMP" '@       IN      NS      ns1.empresa.local.' "NS presente en db.empresa.local"
assert_file_contains "$Z_EMP" 'ns1                     IN      A       192.168.10.10' "Glue A automático para ns1"
assert_file_contains "$Z_EMP" 'portal                  IN      CNAME   app01.empresa.local.' "CNAME con FQDN recibe punto final automático"
assert_file_contains "$Z_EMP" 'web                     IN      CNAME   app01' "CNAME relativo preservado"
assert_file_contains "$Z_EMP" '@                       IN      MX      10 mail.empresa.local.' "MX con prioridad y punto final"
assert_file_contains "$Z_EMP" '@                       IN      TXT     "v=spf1 mx -all"' "TXT entrecomillado correctamente"
assert_file_contains "$Z_EMP" '_ldap._tcp              IN      SRV     0 100 389 dc01.empresa.local.' "SRV generado correctamente"

Z_REV24="$TMP_TEST/out_yaml/zones/db.10.168.192.in-addr.arpa"
assert_file_contains "$Z_REV24" '10              IN      PTR     ns1.empresa.local.' "auto_ptr genera PTR para ns1"
assert_file_contains "$Z_REV24" '20              IN      PTR     app01.empresa.local.' "auto_ptr genera PTR para app01"
assert_file_not_contains "$Z_REV24" '10              IN      PTR     empresa.local.' "auto_ptr omite apex '@' si existe host nombrado para esa IP"

Z_REV16="$TMP_TEST/out_yaml/zones/db.20.10.in-addr.arpa"
assert_file_contains "$Z_REV16" '50.1            IN      PTR     vm01.lab.local.' "Zona inversa /16 calcula host inverso D.C"

echo "=== Test 3: Paridad JSON vs YAML ==="
if command -v jq >/dev/null 2>&1 || command -v python3 >/dev/null 2>&1; then
    "$SCRIPT" -c "$ROOT_DIR/examples/dns_config.json" -o "$TMP_TEST/out_json" --skip-bind-check -q
    if diff -ru "$TMP_TEST/out_yaml" "$TMP_TEST/out_json" >/dev/null; then
        pass "Salida JSON idéntica a salida YAML"
    else
        fail "Diferencias inesperadas entre salida JSON y YAML"
    fi
else
    pass "Prueba JSON omitida (ni jq ni python3 disponibles)"
fi

echo "=== Test 4: Listas inline, orden arbitrario de claves e incremento de serial ==="
cat >"$TMP_TEST/flex.yaml" <<EOF
server:
  bind_dir: $TMP_TEST/mock_etc_bind
  allow_query: [localhost, 10.0.0.0/8]
  forwarders: [9.9.9.9]
soa:
  serial: auto
zones:
  - ns: [ns1.flex.local]
    records:
      - value: 10.0.0.10
        type: A
        name: ns1
      - name: txtlong
        type: TXT
        value: 'hola mundo' # comentario inline
    auto_ptr: true
    domain: flex.local
EOF

mkdir -p "$TMP_TEST/mock_etc_bind/zones"
TODAY="$(date +%Y%m%d)"
cat >"$TMP_TEST/mock_etc_bind/zones/db.flex.local" <<EOF
@ IN SOA ns1.flex.local. hostmaster.flex.local. (
    ${TODAY}01 ; Serial
    86400 ; Refresh
    7200 ; Retry
    3600000 ; Expire
    3600 ) ; Negative Cache TTL
EOF

"$SCRIPT" -c "$TMP_TEST/flex.yaml" -o "$TMP_TEST/out_flex" --skip-bind-check -q
assert_file_contains "$TMP_TEST/out_flex/zones/db.flex.local" "${TODAY}02" "Serial auto se incrementa respecto al existente (${TODAY}01 -> ${TODAY}02)"
assert_file_contains "$TMP_TEST/out_flex/named.conf.options" '9.9.9.9;' "Lista inline en YAML parseada correctamente"
assert_file_contains "$TMP_TEST/out_flex/zones/db.flex.local" '"hola mundo"' "Comentario inline tras comillas simples ignorado correctamente"

echo "=== Test 5: --diff detecta cambios y ausencia de cambios ==="
DIFF_OUT="$("$SCRIPT" -c "$TMP_TEST/flex.yaml" --diff --skip-bind-check)"
if printf '%s' "$DIFF_OUT" | grep -Fq '[NUEVO]'; then
    pass "--diff detecta archivos nuevos respecto a bind_dir"
else
    fail "--diff no reportó archivos nuevos"
fi
cp -R "$TMP_TEST/out_flex"/. "$TMP_TEST/mock_etc_bind/"
NO_DIFF_OUT="$("$SCRIPT" -c "$TMP_TEST/flex.yaml" --diff --skip-bind-check)"
if printf '%s' "$NO_DIFF_OUT" | grep -Fq 'Sin cambios'; then
    pass "--diff reporta sin cambios cuando coincide"
else
    fail "--diff reportó diferencias falsas"
fi

echo "=== Test 6: Validación negativa (detección de errores humanos) ==="
cat >"$TMP_TEST/bad_ip.yaml" <<'EOF'
zones:
  - domain: bad.local
    records:
      - name: host1
        type: A
        value: 192.168.1.999
EOF
assert_fails "Rechaza IPv4 fuera de rango (999)" "$SCRIPT" -c "$TMP_TEST/bad_ip.yaml" --check --skip-bind-check

cat >"$TMP_TEST/bad_cname_apex.yaml" <<'EOF'
zones:
  - domain: bad.local
    records:
      - name: "@"
        type: CNAME
        value: other.local
EOF
assert_fails "Rechaza CNAME en apex '@'" "$SCRIPT" -c "$TMP_TEST/bad_cname_apex.yaml" --check --skip-bind-check

cat >"$TMP_TEST/bad_cname_conflict.yaml" <<'EOF'
zones:
  - domain: bad.local
    records:
      - name: web
        type: A
        value: 192.168.1.10
      - name: web
        type: CNAME
        value: app
EOF
assert_fails "Rechaza conflicto CNAME + A para el mismo nombre" "$SCRIPT" -c "$TMP_TEST/bad_cname_conflict.yaml" --check --skip-bind-check

printf 'server:\n\thostname: ns1\n' >"$TMP_TEST/bad_tab.yaml"
assert_fails "Rechaza tabulaciones en YAML" "$SCRIPT" -c "$TMP_TEST/bad_tab.yaml" --check --skip-bind-check

echo "=== Test 7: Integración con named-checkconf / named-checkzone (simulado) ==="
mkdir -p "$TMP_TEST/mock_bin"
cat >"$TMP_TEST/mock_bin/named-checkconf" <<'EOF'
#!/usr/bin/env bash
printf 'mock named-checkconf %s\n' "$*" >>"${MOCK_LOG}"
exit 0
EOF
cat >"$TMP_TEST/mock_bin/named-checkzone" <<'EOF'
#!/usr/bin/env bash
printf 'mock named-checkzone %s\n' "$*" >>"${MOCK_LOG}"
exit 0
EOF
chmod +x "$TMP_TEST/mock_bin/named-checkconf" "$TMP_TEST/mock_bin/named-checkzone"

MOCK_LOG="$TMP_TEST/mock_bind.log"
export MOCK_LOG
PATH="$TMP_TEST/mock_bin:$PATH" "$SCRIPT" -c "$ROOT_DIR/examples/dns_config.yaml" --check -q
assert_file_contains "$MOCK_LOG" "mock named-checkconf -z -t" "Invoca named-checkconf -z -t con chroot temporal"
assert_file_contains "$MOCK_LOG" "mock named-checkzone empresa.local" "Invoca named-checkzone para zona directa"
assert_file_contains "$MOCK_LOG" "mock named-checkzone 10.168.192.in-addr.arpa" "Invoca named-checkzone para zona inversa auto"

cat >"$TMP_TEST/mock_bin/named-checkzone" <<'EOF'
#!/usr/bin/env bash
echo "zone error simulated" >&2
exit 1
EOF
chmod +x "$TMP_TEST/mock_bin/named-checkzone"
assert_fails "Aborta si named-checkzone devuelve error" env PATH="$TMP_TEST/mock_bin:$PATH" "$SCRIPT" -c "$ROOT_DIR/examples/dns_config.yaml" --check -q

echo "=== Test 8: Modo interactivo (-i) creación y edición de YAML ==="
# 8a) Crear nuevo archivo de configuración de forma interactiva
INTERACTIVE_YAML="$TMP_TEST/interactive.yaml"
printf '%s\n' \
    "1" \
    "$INTERACTIVE_YAML" \
    "ns1" \
    "1.1.1.1, 8.8.8.8" \
    "first" \
    "localhost, 192.168.50.0/24" \
    "s" \
    "localhost, 192.168.50.0/24" \
    "s" \
    "admin@mihomelab.local" \
    "mihomelab.local" \
    "3600" \
    "s" \
    "ns1.mihomelab.local" \
    "192.168.50.10" \
    "s" \
    "app" \
    "A" \
    "192.168.50.20" \
    "" \
    "n" \
    "n" \
    "n" \
    "0" | "$SCRIPT" -i --skip-bind-check >/dev/null

assert_file_contains "$INTERACTIVE_YAML" "domain: mihomelab.local" "Asistente interactivo crea dominio en YAML"
assert_file_contains "$INTERACTIVE_YAML" "value: 192.168.50.20" "Asistente interactivo guarda registro A en YAML"

# 8b) Añadir un nuevo registro CNAME y generar salida desde el menú interactivo
printf '%s\n' \
    "1" \
    "web" \
    "CNAME" \
    "app" \
    "" \
    "6" \
    "$TMP_TEST/out_interactive" \
    "0" | "$SCRIPT" -i -c "$INTERACTIVE_YAML" --skip-bind-check >/dev/null

assert_file_contains "$INTERACTIVE_YAML" "name: web" "Menú interactivo añade registro CNAME al YAML existente"
assert_file_contains "$TMP_TEST/out_interactive/zones/db.mihomelab.local" "web                     IN      CNAME   app" "Menú interactivo genera zona con registro recién añadido"
assert_file_contains "$TMP_TEST/out_interactive/zones/db.50.168.192.in-addr.arpa" "20              IN      PTR     app.mihomelab.local." "Menú interactivo genera zona inversa PTR automática"

echo "----------------------------------------------"
printf 'Resumen: %d pasadas, %d fallidas\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
