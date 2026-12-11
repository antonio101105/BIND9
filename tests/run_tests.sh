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
    if [ -f "$file" ] && grep -Fq -- "$pattern" "$file"; then
        pass "$desc"
    else
        fail "$desc (no se encontró '$pattern' en $file)"
    fi
}

assert_file_not_contains() {
    local file="$1"
    local pattern="$2"
    local desc="$3"
    if [ -f "$file" ] && ! grep -Fq -- "$pattern" "$file"; then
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

# Comprueba una expresión regular extendida (grep -E) en un archivo
assert_file_matches() {
    local file="$1"
    local regex="$2"
    local desc="$3"
    if [ -f "$file" ] && grep -Eq -- "$regex" "$file"; then
        pass "$desc"
    else
        fail "$desc (no coincide /$regex/ en $file)"
    fi
}

assert_file_not_exists() {
    local file="$1"
    local desc="$2"
    if [ ! -e "$file" ]; then
        pass "$desc"
    else
        fail "$desc (no debería existir $file)"
    fi
}

assert_same_file() {
    local a="$1"
    local b="$2"
    local desc="$3"
    if cmp -s "$a" "$b"; then
        pass "$desc"
    else
        fail "$desc ($b ha cambiado respecto a $a)"
    fi
}

# ¿La lista YAML de bloque "  clave:" contiene el valor indicado?
yaml_list_has() {
    awk -v k="$2" -v v="$3" '
        $0 == "  " k ":" { inlist = 1; next }
        inlist && /^    - / {
            item = substr($0, 7)
            gsub(/^"|"$/, "", item)
            if (item == v) found = 1
            next
        }
        { inlist = 0 }
        END { exit !found }
    ' "$1"
}

assert_yaml_list_has() {
    if yaml_list_has "$1" "$2" "$3"; then
        pass "$4"
    else
        fail "$4 (la lista '$2' de $1 no contiene '$3')"
    fi
}

assert_yaml_list_lacks() {
    if yaml_list_has "$1" "$2" "$3"; then
        fail "$4 (la lista '$2' de $1 contiene '$3')"
    else
        pass "$4"
    fi
}

# Extrae el bloque YAML de una zona directa (desde "  - domain: X" hasta el siguiente elemento)
zone_block() {
    awk -v d="$2" '
        /^[^ ]/ || /^  - / { inz = ($0 == "  - domain: " d) }
        inz { print }
    ' "$1"
}

# Crea un ejecutable a partir del heredoc recibido por stdin
make_exec() {
    mkdir -p "$(dirname "$1")"
    cat >"$1"
    chmod +x "$1"
}

# Mock de 'id' que fija el UID devuelto por 'id -u' (resto de usos -> id real)
REAL_ID="$(command -v id)"
make_mock_id() {
    mkdir -p "$1"
    cat >"$1/id" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "-u" ]; then
    echo $2
    exit 0
fi
exec "$REAL_ID" "\$@"
EOF
    chmod +x "$1/id"
}

# Ejecuta el menú interactivo sobre un archivo existente con respuestas línea a línea
run_menu() {
    local cfg="$1"
    local out="$2"
    shift 2
    printf '%s\n' "$@" | "$SCRIPT" -i -c "$cfg" --skip-bind-check >"$out" 2>&1
}

# Entorno limpio: las variables de entorno del script no deben filtrarse a las pruebas
unset BIND9GEN_CONFIG BIND9GEN_ETC_DIR BIND9GEN_INSTALL_PATH BIND9GEN_OS_RELEASE BIND9GEN_DNS_SERVER BIND9GEN_CLIENT_NETS 2>/dev/null || true
export NO_COLOR=1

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
# Usuario no root (id -u = 1000) para que el estado por defecto sea ./dns_config.yaml
# también cuando la batería se ejecuta como root dentro de Docker.
MOCK_NONROOT="$TMP_TEST/mock_nonroot"
make_mock_id "$MOCK_NONROOT" 1000

# 8a) Sin -c: el asistente arranca directamente y guarda en ./dns_config.yaml
WIZ8_DIR="$TMP_TEST/wiz8"
mkdir -p "$WIZ8_DIR"
INTERACTIVE_YAML="$WIZ8_DIR/dns_config.yaml"
if (
    cd "$WIZ8_DIR"
    printf '%s\n' \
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
        "0" | PATH="$MOCK_NONROOT:$PATH" "$SCRIPT" -i --skip-bind-check >"$TMP_TEST/out_8a.txt" 2>&1
); then
    pass "Asistente sin -c termina con código 0"
else
    fail "Asistente sin -c terminó con error (ver $TMP_TEST/out_8a.txt)"
fi

assert_file_contains "$INTERACTIVE_YAML" "domain: mihomelab.local" "Asistente sin -c usa ./dns_config.yaml y crea el dominio"
assert_file_contains "$INTERACTIVE_YAML" "value: 192.168.50.20" "Asistente interactivo guarda registro A en YAML"
assert_yaml_list_has "$INTERACTIVE_YAML" "allow_query" "192.168.50.0/24" "Asistente guarda allow_query indicado"

# 8b) Añadir un nuevo registro CNAME y generar salida desde el menú interactivo
printf '%s\n' \
    "2" \
    "web" \
    "CNAME" \
    "app" \
    "" \
    "14" \
    "$TMP_TEST/out_interactive" \
    "0" | "$SCRIPT" -i -c "$INTERACTIVE_YAML" --skip-bind-check >"$TMP_TEST/out_8b.txt" 2>&1

assert_file_contains "$INTERACTIVE_YAML" "name: web" "Menú interactivo añade registro CNAME al YAML existente"
assert_file_contains "$TMP_TEST/out_interactive/zones/db.mihomelab.local" "web                     IN      CNAME   app" "Menú interactivo genera zona con registro recién añadido"
assert_file_contains "$TMP_TEST/out_interactive/zones/db.50.168.192.in-addr.arpa" "20              IN      PTR     app.mihomelab.local." "Menú interactivo genera zona inversa PTR automática"

echo "=== Test 9: Autodetección de red (hostname, IPv4 y subred) con mocks ==="
MOCK_NET="$TMP_TEST/mock_net"
make_mock_id "$MOCK_NET" 1000
make_exec "$MOCK_NET/ip" <<'EOF'
#!/usr/bin/env bash
case "$*" in
    *"route get"*)
        echo "1.1.1.1 via 10.77.0.1 dev eth0 src 10.77.0.5 uid 1000"
        echo "    cache"
        ;;
    *"addr show"*)
        echo "2: eth0    inet 10.77.0.5/24 brd 10.77.0.255 scope global eth0\       valid_lft forever preferred_lft forever"
        ;;
    *"route"*)
        echo "default via 10.77.0.1 dev eth0 proto static"
        ;;
esac
exit 0
EOF
make_exec "$MOCK_NET/hostname" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    -I) echo "10.77.0.5" ;;
    *) echo "srv-mock" ;;
esac
EOF

WIZ9_DIR="$TMP_TEST/wiz9"
mkdir -p "$WIZ9_DIR"
AUTO_YAML="$WIZ9_DIR/dns_config.yaml"
# Enter en hostname, forwarders, modo, allow_query, recursión, allow_recursion,
# ocultar versión, SOA, TTL, auto_ptr, nombre NS e IP NS -> valores detectados/por defecto
if (
    cd "$WIZ9_DIR"
    printf '%s\n' \
        "" \
        "" \
        "" \
        "" \
        "" \
        "" \
        "" \
        "" \
        "auto.local" \
        "" \
        "" \
        "" \
        "" \
        "n" \
        "n" \
        "n" \
        "0" | PATH="$MOCK_NET:$PATH" "$SCRIPT" -i --skip-bind-check >"$TMP_TEST/out_9.txt" 2>&1
); then
    pass "Asistente con autodetección termina con código 0"
else
    fail "Asistente con autodetección terminó con error (ver $TMP_TEST/out_9.txt)"
fi

assert_file_contains "$AUTO_YAML" "hostname: srv-mock" "Autodetección pre-rellena el hostname real (srv-mock)"
assert_yaml_list_has "$AUTO_YAML" "allow_query" "10.77.0.0/24" "Autodetección pre-rellena allow_query con la subred activa"
assert_yaml_list_has "$AUTO_YAML" "allow_recursion" "10.77.0.0/24" "Autodetección pre-rellena allow_recursion con la subred activa"
assert_yaml_list_has "$AUTO_YAML" "allow_query" "localhost" "allow_query autodetectado conserva localhost"
assert_yaml_list_has "$AUTO_YAML" "allow_query" "10.0.0.0/16" "allow_query incluye por defecto la red de clientes 10.0.0.0/16"
assert_yaml_list_has "$AUTO_YAML" "allow_recursion" "10.0.0.0/16" "allow_recursion incluye por defecto la red de clientes 10.0.0.0/16"
assert_file_contains "$AUTO_YAML" "name: srv-mock.auto.local" "NS por defecto = hostname detectado + dominio"
assert_file_contains "$AUTO_YAML" "ip: 10.77.0.5" "IP del NS pre-rellenada con la IPv4 principal detectada"
assert_yaml_list_has "$AUTO_YAML" "forwarders" "1.1.1.1" "Forwarders por defecto aceptados con Enter"

echo "=== Test 10: Archivo de estado por defecto (sin -c) ==="
# 10a) Si el archivo de estado ya existe, se abre directamente el menú
cp "$AUTO_YAML" "$TMP_TEST/auto_before.yaml"
if (
    cd "$WIZ9_DIR"
    printf '%s\n' "1" "0" | PATH="$MOCK_NET:$PATH" "$SCRIPT" -i --skip-bind-check >"$TMP_TEST/out_10a.txt" 2>&1
); then
    pass "Segunda ejecución sin -c termina con código 0"
else
    fail "Segunda ejecución sin -c terminó con error (ver $TMP_TEST/out_10a.txt)"
fi
assert_file_contains "$TMP_TEST/out_10a.txt" "auto.local" "Sin -c y con estado existente se abre el menú y lista la zona"
assert_file_not_contains "$TMP_TEST/out_10a.txt" "Hostname del servidor DNS" "Con estado existente no se relanza el asistente inicial"
assert_same_file "$TMP_TEST/auto_before.yaml" "$AUTO_YAML" "Listar desde el menú no modifica el archivo de estado"

# 10b) Como root (id -u = 0) y con /etc/bind presente -> <etc_bind>/bind9-gen.yaml
MOCK_ROOT="$TMP_TEST/mock_root"
make_mock_id "$MOCK_ROOT" 0
ETC_BIND_FAKE="$TMP_TEST/etc_bind"
mkdir -p "$ETC_BIND_FAKE"
WIZ10_DIR="$TMP_TEST/wiz10"
mkdir -p "$WIZ10_DIR"
if (
    cd "$WIZ10_DIR"
    printf '%s\n' \
        "ns1" \
        "1.1.1.1" \
        "first" \
        "localhost" \
        "s" \
        "localhost" \
        "s" \
        "hostmaster" \
        "root.local" \
        "3600" \
        "n" \
        "ns1.root.local" \
        "10.1.1.1" \
        "n" \
        "n" \
        "n" \
        "0" | BIND9GEN_ETC_DIR="$ETC_BIND_FAKE" PATH="$MOCK_ROOT:$PATH" "$SCRIPT" -i --skip-bind-check >"$TMP_TEST/out_10b.txt" 2>&1
); then
    pass "Asistente como root sin -c termina con código 0"
else
    fail "Asistente como root sin -c terminó con error (ver $TMP_TEST/out_10b.txt)"
fi
assert_file_contains "$ETC_BIND_FAKE/bind9-gen.yaml" "domain: root.local" "Como root el estado por defecto es <etc_bind>/bind9-gen.yaml"
assert_file_not_exists "$WIZ10_DIR/dns_config.yaml" "Como root no se crea ./dns_config.yaml"

echo "=== Test 11: CRUD interactivo (listar, editar y eliminar registros y zonas) ==="
CRUD="$TMP_TEST/crud.yaml"
cat >"$CRUD" <<EOF
server:
  hostname: ns1
  bind_dir: $TMP_TEST/crud_bind
  forwarders: [9.9.9.9]
soa:
  email: hostmaster
zones:
  - domain: alpha.local
    ttl: 3600
    auto_ptr: true
    ns:
      - name: ns1.alpha.local
        ip: 10.10.0.10
    records:
      - name: www
        type: A
        value: 10.10.0.20
      - name: mail
        type: A
        value: 10.10.0.30
      - name: "@"
        type: MX
        priority: 10
        value: mail.alpha.local
  - domain: beta.local
    ns:
      - ns1.alpha.local
    records:
      - name: app
        type: A
        value: 10.20.0.5
reverse_zones:
  - subnet: 10.30.0.0/24
    ns:
      - ns1.alpha.local
    records:
      - ip: 10.30.0.7
        value: host7.alpha.local
EOF

# 11a) Listar: numeración global (directas 1..F, inversas F+1..) y registros indexados
if run_menu "$CRUD" "$TMP_TEST/out_11a.txt" "1" "0"; then pass "Opción 1 (listar) termina con código 0"; else fail "Opción 1 (listar) falló"; fi
assert_file_contains "$TMP_TEST/out_11a.txt" "[1] alpha.local" "Listado numera la primera zona directa como [1]"
assert_file_contains "$TMP_TEST/out_11a.txt" "[2] beta.local" "Listado numera la segunda zona directa como [2]"
assert_file_contains "$TMP_TEST/out_11a.txt" "[3] 10.30.0.0/24" "Listado numera la zona inversa a continuación ([3])"
assert_file_matches "$TMP_TEST/out_11a.txt" '1\) +www +A +10\.10\.0\.20' "Listado muestra registros con índice numérico"
assert_file_matches "$TMP_TEST/out_11a.txt" '3\) +@ +MX +mail\.alpha\.local' "Listado muestra el MX como registro 3"
assert_file_matches "$TMP_TEST/out_11a.txt" '1\) +10\.30\.0\.7 +PTR +host7\.alpha\.local' "Listado muestra los PTR de la zona inversa"

# 11b) Editar el valor de un registro A (zona 1, registro 1)
if run_menu "$CRUD" "$TMP_TEST/out_11b.txt" "3" "1" "1" "" "" "10.10.0.21" "" "0"; then pass "Editar registro A termina con código 0"; else fail "Editar registro A falló"; fi
assert_file_contains "$CRUD" "value: 10.10.0.21" "Editar registro: nuevo valor A guardado"
assert_file_not_contains "$CRUD" "value: 10.10.0.20" "Editar registro: valor A anterior eliminado"

# 11c) Editar el TTL de un registro (zona 1, registro 2) y después borrarlo con "-"
if run_menu "$CRUD" "$TMP_TEST/out_11c.txt" "3" "1" "2" "" "" "" "300" "0"; then pass "Editar TTL de registro termina con código 0"; else fail "Editar TTL de registro falló"; fi
assert_file_contains "$CRUD" "ttl: 300" "Editar registro: TTL específico guardado"
assert_file_contains "$CRUD" "value: 10.10.0.30" "Editar registro: valor precargado se conserva con Enter"
run_menu "$CRUD" "$TMP_TEST/out_11c2.txt" "3" "1" "2" "" "" "" "-" "0" || true
assert_file_not_contains "$CRUD" "ttl: 300" "Editar registro: TTL '-' vuelve a heredar de la zona"

# 11d) Eliminar un registro con confirmación (MX = registro 3 de la zona 1)
if run_menu "$CRUD" "$TMP_TEST/out_11d.txt" "4" "1" "3" "s" "0"; then pass "Eliminar registro termina con código 0"; else fail "Eliminar registro falló"; fi
assert_file_not_contains "$CRUD" "type: MX" "Eliminar registro confirmado lo quita del YAML"
assert_file_contains "$CRUD" "name: mail" "Eliminar registro no afecta a los demás registros"

# 11e) Eliminar cancelado con "n" conserva el registro
cp "$CRUD" "$TMP_TEST/crud_before_11e.yaml"
run_menu "$CRUD" "$TMP_TEST/out_11e.txt" "4" "2" "1" "n" "0" || true
assert_file_contains "$CRUD" "name: app" "Eliminar cancelado con 'n' conserva el registro"
assert_same_file "$TMP_TEST/crud_before_11e.yaml" "$CRUD" "Eliminar cancelado no modifica el archivo"

# 11f) Editar propiedades de zona (TTL, auto_ptr, NS) de beta.local
if run_menu "$CRUD" "$TMP_TEST/out_11f.txt" "7" "2" "900" "s" "ns1.beta.local=10.20.0.53, ns2.alpha.local" "0"; then pass "Editar zona termina con código 0"; else fail "Editar zona falló"; fi
zone_block "$CRUD" "beta.local" >"$TMP_TEST/beta_block.yaml"
assert_file_contains "$TMP_TEST/beta_block.yaml" "ttl: 900" "Editar zona: TTL actualizado"
assert_file_contains "$TMP_TEST/beta_block.yaml" "auto_ptr: true" "Editar zona: auto_ptr activado"
assert_file_contains "$TMP_TEST/beta_block.yaml" "name: ns1.beta.local" "Editar zona: nuevo NS con IP"
assert_file_contains "$TMP_TEST/beta_block.yaml" "ip: 10.20.0.53" "Editar zona: IP glue del nuevo NS"
assert_file_contains "$TMP_TEST/beta_block.yaml" "- ns2.alpha.local" "Editar zona: segundo NS sin IP"

# 11g) Editar un PTR de la zona inversa (zona 3, registro 1)
if run_menu "$CRUD" "$TMP_TEST/out_11g.txt" "3" "3" "1" "10.30.0.8" "host8.alpha.local" "" "0"; then pass "Editar PTR termina con código 0"; else fail "Editar PTR falló"; fi
assert_file_contains "$CRUD" "ip: 10.30.0.8" "Editar PTR: nueva IP guardada"
assert_file_contains "$CRUD" "value: host8.alpha.local" "Editar PTR: nuevo destino guardado"
assert_file_not_contains "$CRUD" "host7.alpha.local" "Editar PTR: destino anterior eliminado"

# 11h) Eliminar una zona completa con confirmación
if run_menu "$CRUD" "$TMP_TEST/out_11h.txt" "8" "2" "s" "0"; then pass "Eliminar zona termina con código 0"; else fail "Eliminar zona falló"; fi
assert_file_not_contains "$CRUD" "domain: beta.local" "Eliminar zona confirmada la quita del YAML"
assert_file_contains "$CRUD" "domain: alpha.local" "Eliminar zona conserva las demás zonas"

# 11i) No se permite eliminar la única zona existente
SINGLE="$TMP_TEST/single.yaml"
cat >"$SINGLE" <<'EOF'
zones:
  - domain: solo.local
    ns: [ns1.solo.local]
    records:
      - name: www
        type: A
        value: 10.40.0.20
EOF
cp "$SINGLE" "$TMP_TEST/single_before.yaml"
if run_menu "$SINGLE" "$TMP_TEST/out_11i.txt" "8" "s" "0"; then pass "Intentar borrar la única zona no cierra el asistente"; else fail "Intentar borrar la única zona cerró el asistente con error"; fi
assert_file_contains "$SINGLE" "domain: solo.local" "Se rechaza eliminar la única zona"
assert_same_file "$TMP_TEST/single_before.yaml" "$SINGLE" "Rechazo de borrado no modifica el archivo"

echo "=== Test 12: Opciones del servidor precargadas desde el archivo ==="
PRE="$TMP_TEST/preload.yaml"
cat >"$PRE" <<'EOF'
server:
  hostname: ns1
  forwarders: [9.9.9.9]
  forward_mode: only
  allow_query: [localhost, 10.50.0.0/16]
  recursion: true
  allow_recursion: [localhost, 10.50.0.0/16]
  hide_version: true
zones:
  - domain: pre.local
    ns: [ns1.pre.local]
    records:
      - name: www
        type: A
        value: 10.50.0.20
EOF

# 12a) Enter en todo: forwarders, modo, allow_query, recursión, allow_recursion, ocultar versión, avanzadas (n)
if run_menu "$PRE" "$TMP_TEST/out_12a.txt" "9" "" "" "" "" "" "" "" "0"; then pass "Opción 9 con Enter termina con código 0"; else fail "Opción 9 con Enter falló"; fi
assert_yaml_list_has "$PRE" "forwarders" "9.9.9.9" "Opción 9 precarga y conserva forwarders actuales"
assert_yaml_list_lacks "$PRE" "forwarders" "1.1.1.1" "Opción 9 no vuelve a valores fijos (1.1.1.1)"
assert_file_contains "$PRE" "forward_mode: only" "Opción 9 conserva forward_mode actual"
assert_yaml_list_has "$PRE" "allow_query" "10.50.0.0/16" "Opción 9 conserva allow_query actual"
assert_yaml_list_has "$PRE" "allow_recursion" "10.50.0.0/16" "Opción 9 conserva allow_recursion actual"

# 12b) Opciones avanzadas: listen_on, listen_on_v6, allow_transfer, rate_limit, DNSSEC, SOA
if run_menu "$PRE" "$TMP_TEST/out_12b.txt" "9" "" "" "" "" "" "" "s" \
    "" "" "10.0.0.2" "15" "" "admin@x.local" "" "" "" "" "" "0"; then
    pass "Opción 9 avanzada termina con código 0"
else
    fail "Opción 9 avanzada falló"
fi
assert_file_contains "$PRE" "rate_limit: 15" "Opción 9 permite definir rate_limit"
assert_yaml_list_has "$PRE" "allow_transfer" "10.0.0.2" "Opción 9 permite editar allow_transfer"
assert_file_contains "$PRE" "admin@x.local" "Opción 9 permite editar el correo SOA"
assert_yaml_list_has "$PRE" "forwarders" "9.9.9.9" "Opción 9 avanzada conserva forwarders"
assert_yaml_list_has "$PRE" "listen_on" "any" "Opción 9 avanzada conserva listen_on por defecto"

# 12c) "-" en rate_limit lo desactiva (se elimina del archivo)
run_menu "$PRE" "$TMP_TEST/out_12c.txt" "9" "" "" "" "" "" "" "s" \
    "" "" "" "-" "" "" "" "" "" "" "" "0" || true
assert_file_not_contains "$PRE" "rate_limit" "rate_limit '-' lo elimina de la configuración"
assert_yaml_list_has "$PRE" "allow_transfer" "10.0.0.2" "allow_transfer precargado se conserva con Enter"

echo "=== Test 13: Errores no fatales en el menú interactivo ==="
ERRCFG="$TMP_TEST/errors.yaml"
cat >"$ERRCFG" <<'EOF'
zones:
  - domain: pre.local
    ns: [ns1.pre.local]
    records:
      - name: www
        type: A
        value: 10.50.0.20
EOF

# 13a) --check falla (named-checkzone simulado con error) y el menú sigue vivo
MOCK_CHECKFAIL="$TMP_TEST/mock_checkfail"
make_exec "$MOCK_CHECKFAIL/named-checkconf" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
make_exec "$MOCK_CHECKFAIL/named-checkzone" <<'EOF'
#!/usr/bin/env bash
echo "zone error simulated" >&2
exit 1
EOF
if printf '%s\n' "10" "1" "0" | PATH="$MOCK_CHECKFAIL:$PATH" "$SCRIPT" -i -c "$ERRCFG" >"$TMP_TEST/out_13a.txt" 2>&1; then
    pass "Fallo de --check desde el menú no cierra el asistente (exit 0)"
else
    fail "Fallo de --check desde el menú cerró el asistente con error"
fi
assert_file_contains "$TMP_TEST/out_13a.txt" "zone error simulated" "Se muestra el diagnóstico de named-checkzone"
assert_file_matches "$TMP_TEST/out_13a.txt" '1\) +www +A +10\.50\.0\.20' "Tras el error el menú sigue y ejecuta la siguiente opción (listar)"

# 13b) Cambio inválido (NS duplicado) se descarta sin tocar el archivo
cp "$ERRCFG" "$TMP_TEST/errors_before.yaml"
if run_menu "$ERRCFG" "$TMP_TEST/out_13b.txt" "7" "" "" "ns1.a.local, ns1.a.local" "0"; then
    pass "Cambio inválido no cierra el asistente (exit 0)"
else
    fail "Cambio inválido cerró el asistente con error"
fi
assert_same_file "$TMP_TEST/errors_before.yaml" "$ERRCFG" "Cambio inválido se descarta y el YAML no cambia"
assert_file_contains "$TMP_TEST/out_13b.txt" "duplicado" "Se muestra el motivo de la validación fallida"

# 13c) --apply sin permisos de root: se ofrece re-ejecutar con sudo
MOCK_SUDO="$TMP_TEST/mock_sudo"
make_mock_id "$MOCK_SUDO" 1000
make_exec "$MOCK_SUDO/sudo" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$SUDO_LOG"
exit 0
EOF
SUDO_LOG="$TMP_TEST/sudo.log"
: >"$SUDO_LOG"
export SUDO_LOG
cat >"$TMP_TEST/cfg13c.yaml" <<'EOF'
server:
  hostname: ns1
  bind_dir: /nonexistent-bind9gen/bind
zones:
  - domain: sudo.local
    ns: [ns1.sudo.local]
    records:
      - name: www
        type: A
        value: 10.60.0.20
EOF
TMP_ABS="$(cd "$TMP_TEST" && pwd)"
if (
    cd "$TMP_TEST"
    printf '%s\n' "12" "s" "s" "n" "0" | PATH="$MOCK_SUDO:$PATH" "$SCRIPT" -i -c cfg13c.yaml --skip-bind-check >"$TMP_TEST/out_13c.txt" 2>&1
); then
    pass "--apply sin root desde el menú no cierra el asistente"
else
    fail "--apply sin root desde el menú cerró el asistente con error"
fi
assert_file_contains "$SUDO_LOG" "--apply" "Se re-ejecuta --apply mediante sudo"
assert_file_contains "$SUDO_LOG" "$TMP_ABS/cfg13c.yaml" "sudo recibe la ruta absoluta del archivo de configuración"

echo "=== Test 14: Verificación en vivo (--verify) con systemctl, ss y dig simulados ==="
MOCK_VERIFY="$TMP_TEST/mock_verify"
make_exec "$MOCK_VERIFY/systemctl" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    list-unit-files)
        echo "UNIT FILE STATE PRESET"
        echo "named.service enabled enabled"
        echo "bind9.service alias -"
        ;;
    is-active) echo "active" ;;
    is-enabled) echo "enabled" ;;
esac
exit 0
EOF
make_exec "$MOCK_VERIFY/ss" <<'EOF'
#!/usr/bin/env bash
echo "Netid State  Recv-Q Send-Q Local Address:Port Peer Address:Port Process"
echo "udp   UNCONN 0      0      127.0.0.1:53       0.0.0.0:*"
echo "tcp   LISTEN 0      10     127.0.0.1:53       0.0.0.0:*"
EOF
make_exec "$MOCK_VERIFY/dig" <<'EOF'
#!/usr/bin/env bash
# dig simulado: responde según MOCK_DIG_MAP (líneas "nombre|TIPO|respuesta")
q=""
t="A"
while [ "$#" -gt 0 ]; do
    case "$1" in
        @*|+*) ;;
        -x)
            shift
            q="${1:-}"
            t="PTR"
            ;;
        *)
            if [ -z "$q" ]; then
                q="$1"
            else
                t="$1"
            fi
            ;;
    esac
    shift
done
q="${q%.}"
awk -F'|' -v q="$q" -v t="$t" 'tolower($1) == tolower(q) && toupper($2) == toupper(t) { print $3 }' "$MOCK_DIG_MAP"
exit 0
EOF

VERIFY_CFG="$TMP_TEST/verify.yaml"
cat >"$VERIFY_CFG" <<'EOF'
server:
  hostname: ns1
zones:
  - domain: verif.local
    auto_ptr: true
    ns:
      - name: ns1.verif.local
        ip: 10.9.0.10
    records:
      - name: app
        type: A
        value: 10.9.0.20
      - name: www
        type: CNAME
        value: app
      - name: mail
        type: A
        value: 10.9.0.30
      - name: "@"
        type: MX
        priority: 10
        value: mail.verif.local
      - name: "@"
        type: TXT
        value: "v=spf1 mx -all"
      - name: v6
        type: AAAA
        value: "fd00:0:0::50"
      - name: _sip._udp
        type: SRV
        priority: 10
        weight: 5
        port: 5060
        value: app.verif.local
reverse_zones:
  - subnet: 10.8.0.0/24
    ns:
      - ns1.verif.local
    records:
      - ip: 10.8.0.5
        value: host.verif.local
EOF

DIG_MAP_OK="$TMP_TEST/dig_ok.map"
cat >"$DIG_MAP_OK" <<'EOF'
verif.local|SOA|ns1.verif.local. hostmaster.verif.local. 2026121101 86400 7200 3600000 3600
verif.local|NS|ns1.verif.local.
ns1.verif.local|A|10.9.0.10
app.verif.local|A|10.9.0.20
www.verif.local|CNAME|app.verif.local.
mail.verif.local|A|10.9.0.30
verif.local|MX|10 mail.verif.local.
verif.local|TXT|"v=spf1 mx -all"
v6.verif.local|AAAA|fd00::50
_sip._udp.verif.local|SRV|10 5 5060 app.verif.local.
0.8.10.in-addr.arpa|SOA|ns1.verif.local. hostmaster.verif.local. 2026121101 86400 7200 3600000 3600
0.9.10.in-addr.arpa|SOA|ns1.verif.local. hostmaster.verif.local. 2026121101 86400 7200 3600000 3600
10.9.0.10|PTR|ns1.verif.local.
10.9.0.20|PTR|app.verif.local.
10.9.0.30|PTR|mail.verif.local.
10.8.0.5|PTR|host.verif.local.
EOF

if MOCK_DIG_MAP="$DIG_MAP_OK" PATH="$MOCK_VERIFY:$PATH" "$SCRIPT" -c "$VERIFY_CFG" --verify >"$TMP_TEST/out_14a.txt" 2>&1; then
    pass "--verify termina con código 0 cuando todo resuelve"
else
    fail "--verify falló con respuestas correctas (ver $TMP_TEST/out_14a.txt)"
fi
assert_file_contains "$TMP_TEST/out_14a.txt" "0 FAIL" "--verify informa 0 FAIL"
assert_file_contains "$TMP_TEST/out_14a.txt" "[OK]" "--verify muestra comprobaciones [OK]"
assert_file_not_contains "$TMP_TEST/out_14a.txt" "[FAIL]" "--verify no muestra [FAIL] con respuestas correctas"
assert_file_contains "$TMP_TEST/out_14a.txt" "10.9.0.20" "--verify comprueba el registro A configurado"
assert_file_contains "$TMP_TEST/out_14a.txt" "host.verif.local." "--verify comprueba el PTR de la zona inversa explícita"

DIG_MAP_BAD="$TMP_TEST/dig_bad.map"
sed 's/^app\.verif\.local|A|10\.9\.0\.20$/app.verif.local|A|10.9.0.99/' "$DIG_MAP_OK" >"$DIG_MAP_BAD"
if MOCK_DIG_MAP="$DIG_MAP_BAD" PATH="$MOCK_VERIFY:$PATH" "$SCRIPT" -c "$VERIFY_CFG" --verify >"$TMP_TEST/out_14b.txt" 2>&1; then
    fail "--verify debía salir con código 1 ante una respuesta incorrecta"
else
    pass "--verify sale con código distinto de 0 ante una respuesta incorrecta"
fi
assert_file_contains "$TMP_TEST/out_14b.txt" "[FAIL]" "--verify marca [FAIL] la respuesta incorrecta"

echo "=== Test 15: --install y --bootstrap (aprovisionamiento único) con mocks ==="
# 15a) --install copia el script como comando global
INSTALL_TARGET="$TMP_TEST/inst/bin/bind9-gen"
mkdir -p "$(dirname "$INSTALL_TARGET")"
if BIND9GEN_INSTALL_PATH="$INSTALL_TARGET" "$SCRIPT" --install >"$TMP_TEST/out_15a.txt" 2>&1; then
    pass "--install termina con código 0"
else
    fail "--install falló (ver $TMP_TEST/out_15a.txt)"
fi
if [ -f "$INSTALL_TARGET" ] && [ -x "$INSTALL_TARGET" ]; then
    pass "--install deja el comando ejecutable en la ruta destino"
else
    fail "--install no creó un ejecutable en $INSTALL_TARGET"
fi
assert_same_file "$SCRIPT" "$INSTALL_TARGET" "--install copia el script sin modificaciones"
if "$INSTALL_TARGET" --version >"$TMP_TEST/out_15a_version.txt" 2>&1; then
    pass "El comando instalado responde a --version"
else
    fail "El comando instalado no responde a --version"
fi
assert_file_contains "$TMP_TEST/out_15a_version.txt" "bind9-gen" "--version del comando instalado identifica bind9-gen"

"$SCRIPT" --help >"$TMP_TEST/out_help.txt" 2>&1 || true
assert_file_contains "$TMP_TEST/out_help.txt" "--bootstrap" "--help documenta --bootstrap"
assert_file_contains "$TMP_TEST/out_help.txt" "--install" "--help documenta --install"
assert_file_contains "$TMP_TEST/out_help.txt" "--verify" "--help documenta --verify"

# 15b) --bootstrap --yes: paquetes, cortafuegos y servicio (todo simulado)
MOCK_BOOT="$TMP_TEST/mock_boot"
make_mock_id "$MOCK_BOOT" 0
BOOT_LOG="$TMP_TEST/boot.log"
: >"$BOOT_LOG"
export BOOT_LOG
make_exec "$MOCK_BOOT/apt-get" <<'EOF'
#!/usr/bin/env bash
printf 'apt-get %s\n' "$*" >>"$BOOT_LOG"
if [ "${1:-}" = "install" ]; then
    # Simula la instalación creando las herramientas en este directorio de mocks
    dir="$(cd "$(dirname "$0")" && pwd)"
    for t in named named-checkconf named-checkzone dig; do
        printf '#!/usr/bin/env bash\nexit 0\n' >"$dir/$t"
        chmod +x "$dir/$t"
    done
fi
exit 0
EOF
make_exec "$MOCK_BOOT/systemctl" <<'EOF'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >>"$BOOT_LOG"
case "${1:-}" in
    list-unit-files)
        echo "UNIT FILE STATE PRESET"
        echo "named.service disabled enabled"
        ;;
    is-enabled) echo "disabled" ;;
    is-active) echo "inactive" ;;
esac
exit 0
EOF
make_exec "$MOCK_BOOT/ufw" <<'EOF'
#!/usr/bin/env bash
printf 'ufw %s\n' "$*" >>"$BOOT_LOG"
if [ "${1:-}" = "status" ]; then
    echo "Status: active"
fi
exit 0
EOF
make_exec "$MOCK_BOOT/firewall-cmd" <<'EOF'
#!/usr/bin/env bash
printf 'firewall-cmd %s\n' "$*" >>"$BOOT_LOG"
echo "not running"
exit 252
EOF
cat >"$TMP_TEST/os-release" <<'EOF'
NAME="Debian GNU/Linux"
ID=debian
PRETTY_NAME="Debian GNU/Linux 12 (mock)"
EOF

REAL_BIND=0
if command -v named-checkconf >/dev/null 2>&1 || [ -x /usr/sbin/named-checkconf ] || [ -x /usr/bin/named-checkconf ]; then
    REAL_BIND=1
fi

if BIND9GEN_OS_RELEASE="$TMP_TEST/os-release" PATH="$MOCK_BOOT:$PATH" "$SCRIPT" --bootstrap --yes >"$TMP_TEST/out_15b.txt" 2>&1; then
    pass "--bootstrap --yes termina con código 0"
else
    fail "--bootstrap --yes falló (ver $TMP_TEST/out_15b.txt)"
fi
if [ "$REAL_BIND" -eq 1 ]; then
    assert_file_contains "$TMP_TEST/out_15b.txt" "ya están instalados" "--bootstrap detecta BIND9 ya instalado"
    assert_file_not_contains "$BOOT_LOG" "apt-get install" "--bootstrap no reinstala paquetes si ya existen"
else
    assert_file_matches "$BOOT_LOG" '^apt-get install .*bind9 bind9-utils dnsutils' "--bootstrap instala bind9, bind9-utils y dnsutils con apt-get"
    assert_file_contains "$BOOT_LOG" "apt-get update" "--bootstrap actualiza índices antes de instalar"
fi
assert_file_contains "$BOOT_LOG" "ufw allow 53/tcp" "--bootstrap abre 53/tcp en ufw"
assert_file_contains "$BOOT_LOG" "ufw allow 53/udp" "--bootstrap abre 53/udp en ufw"
assert_file_contains "$BOOT_LOG" "systemctl enable --now named" "--bootstrap habilita y arranca named"

echo "=== Test 16: Enter en blanco cancela altas opcionales sin perder lo introducido ==="
# Reproduce un caso real: tras crear la primera zona se contesta "s" a otra zona por
# error. Antes no había forma de salir sin Ctrl+C (y se perdía todo el asistente).
CFG16="$TMP_TEST/cfg16.yaml"
if printf '%s\n' \
    "antonio.local" "" "" "" "" "" "" \
    "antonio" \
    "antonio.local" "" "" "antonio.local" "172.16.0.10" "" \
    "www.antonio.local" "" "172.16.0.20" "" "" \
    "m1.antonio.local" "" "172.16.0.11" "" "" \
    "" \
    "s" "" \
    "n" "n" "0" | PATH="$MOCK_NONROOT:$PATH" "$SCRIPT" -i -c "$CFG16" --skip-bind-check >"$TMP_TEST/out_16a.txt" 2>&1; then
    pass "Asistente termina con código 0 tras cancelar la zona adicional"
else
    fail "Asistente falló al cancelar la zona adicional (ver $TMP_TEST/out_16a.txt)"
fi
assert_file_contains "$TMP_TEST/out_16a.txt" "Alta de zona cancelada" "Enter en blanco cancela la zona adicional del asistente"
assert_file_not_contains "$TMP_TEST/out_16a.txt" "El dominio es obligatorio" "La zona adicional no obliga a escribir un dominio"
assert_file_contains "$TMP_TEST/out_16a.txt" "Sin más registros" "Enter en blanco en el nombre termina la lista de registros"
assert_file_contains "$CFG16" "domain: antonio.local" "La primera zona se guarda tras cancelar la adicional"
assert_file_contains "$CFG16" "value: 172.16.0.11" "Los registros introducidos se conservan"
if [ "$(grep -c -- '- domain:' "$CFG16" 2>/dev/null)" = "1" ]; then
    pass "La zona cancelada no se añade al archivo"
else
    fail "El archivo debería tener exactamente una zona"
fi

# En el menú, Enter en blanco cancela añadir zona, registro y zona inversa
cp "$CFG16" "$TMP_TEST/cfg16.orig"
if run_menu "$CFG16" "$TMP_TEST/out_16b.txt" "5" "" "2" "" "6" "" "0"; then
    pass "Menú sigue abierto tras cancelar altas con Enter"
else
    fail "Menú terminó con error al cancelar altas (ver $TMP_TEST/out_16b.txt)"
fi
assert_same_file "$TMP_TEST/cfg16.orig" "$CFG16" "Cancelar altas desde el menú no modifica el archivo"
assert_file_contains "$TMP_TEST/out_16b.txt" "Alta de zona inversa cancelada" "Enter en blanco cancela la zona inversa del menú"

# La pista de --verify sin archivo de estado indica sudo cuando se ejecuta como root
mkdir -p "$TMP_TEST/etc16"
if BIND9GEN_ETC_DIR="$TMP_TEST/etc16" PATH="$MOCK_ROOT:$PATH" "$SCRIPT" --verify >"$TMP_TEST/out_16c.txt" 2>&1; then
    fail "--verify sin archivo de estado debería fallar"
else
    pass "--verify sin archivo de estado falla de forma controlada"
fi
assert_file_contains "$TMP_TEST/out_16c.txt" "Créalo con el asistente: sudo " "La pista para root indica ejecutar el asistente con sudo"

echo "=== Test 17: Redes cliente por defecto configurables (BIND9GEN_CLIENT_NETS) ==="
# Mismo asistente que el Test 9 (todo con Enter) variando la variable de entorno
run_wizard_client_nets() {
    local dir="$1"
    local out="$2"
    shift 2
    mkdir -p "$dir"
    (
        cd "$dir"
        printf '%s\n' "" "" "" "" "" "" "" "" "auto.local" "" "" "" "" "n" "n" "n" "0" |
            env "$@" PATH="$MOCK_NET:$PATH" "$SCRIPT" -i --skip-bind-check >"$out" 2>&1
    )
}

# 17a) Red propia + una inválida + la red detectada repetida (sin duplicados)
if run_wizard_client_nets "$TMP_TEST/wiz17a" "$TMP_TEST/out_17a.txt" \
    "BIND9GEN_CLIENT_NETS=192.168.99.0/24, red-mala!, 10.77.0.0/24"; then
    pass "Asistente con BIND9GEN_CLIENT_NETS propio termina con código 0"
else
    fail "Asistente con BIND9GEN_CLIENT_NETS propio falló (ver $TMP_TEST/out_17a.txt)"
fi
assert_yaml_list_has "$TMP_TEST/wiz17a/dns_config.yaml" "allow_query" "192.168.99.0/24" "BIND9GEN_CLIENT_NETS añade la red indicada a allow_query"
assert_yaml_list_has "$TMP_TEST/wiz17a/dns_config.yaml" "allow_recursion" "192.168.99.0/24" "BIND9GEN_CLIENT_NETS añade la red indicada a allow_recursion"
assert_yaml_list_lacks "$TMP_TEST/wiz17a/dns_config.yaml" "allow_query" "10.0.0.0/16" "Con BIND9GEN_CLIENT_NETS propio no se añade 10.0.0.0/16"
assert_file_contains "$TMP_TEST/out_17a.txt" "red-mala!" "Una red inválida en BIND9GEN_CLIENT_NETS se avisa y se ignora"
if [ "$(grep -c -- '    - 10.77.0.0/24' "$TMP_TEST/wiz17a/dns_config.yaml")" = "2" ]; then
    pass "La red detectada no se duplica aunque también esté en BIND9GEN_CLIENT_NETS"
else
    fail "La red detectada aparece duplicada en las ACL"
fi

# 17b) Variable definida vacía: solo localhost y la red detectada
if run_wizard_client_nets "$TMP_TEST/wiz17b" "$TMP_TEST/out_17b.txt" "BIND9GEN_CLIENT_NETS="; then
    pass "Asistente con BIND9GEN_CLIENT_NETS vacío termina con código 0"
else
    fail "Asistente con BIND9GEN_CLIENT_NETS vacío falló (ver $TMP_TEST/out_17b.txt)"
fi
assert_yaml_list_lacks "$TMP_TEST/wiz17b/dns_config.yaml" "allow_query" "10.0.0.0/16" "BIND9GEN_CLIENT_NETS vacío no añade redes extra"
assert_yaml_list_has "$TMP_TEST/wiz17b/dns_config.yaml" "allow_query" "10.77.0.0/24" "BIND9GEN_CLIENT_NETS vacío conserva la red detectada"

echo "=== Test 18: Zonas con varios NS (una línea por NS y glue de cada uno) ==="
MULTI_NS="$TMP_TEST/multi_ns.yaml"
cat >"$MULTI_NS" <<'EOF'
server:
  hostname: ns1
  allow_query: [localhost]
soa:
  email: admin@multi.local
zones:
  - domain: multi.local
    auto_ptr: true
    ns:
      - name: ns1.multi.local
        ip: 10.9.0.1
      - name: ns2.multi.local
        ip: 10.9.0.2
      - name: ns3.otro.local
    records:
      - name: www
        type: A
        value: 10.9.0.10
reverse_zones:
  - subnet: 10.9.0.0/24
    ns: [ns1.multi.local, ns2.multi.local]
EOF
if "$SCRIPT" -c "$MULTI_NS" -o "$TMP_TEST/out_multi_ns" --skip-bind-check -q >"$TMP_TEST/out_18.txt" 2>&1; then
    pass "Generación con varios NS termina con código 0"
else
    fail "Generación con varios NS falló (ver $TMP_TEST/out_18.txt)"
fi
MULTI_DB="$TMP_TEST/out_multi_ns/zones/db.multi.local"
MULTI_REV="$TMP_TEST/out_multi_ns/zones/db.0.9.10.in-addr.arpa"
assert_file_matches "$MULTI_DB" '^@ +IN +NS +ns1\.multi\.local\.$' "Primer NS en su propia línea"
assert_file_matches "$MULTI_DB" '^@ +IN +NS +ns2\.multi\.local\.$' "Segundo NS en su propia línea"
assert_file_matches "$MULTI_DB" '^@ +IN +NS +ns3\.otro\.local\.$' "NS externo en su propia línea"
assert_file_matches "$MULTI_DB" '^ns1 +IN +A +10\.9\.0\.1$' "Glue del primer NS"
assert_file_matches "$MULTI_DB" '^ns2 +IN +A +10\.9\.0\.2$' "Glue del segundo NS (antes se perdía)"
assert_file_not_contains "$MULTI_DB" ".@" "Ningún NS queda pegado a otro en la misma línea"
assert_file_matches "$MULTI_REV" '^@ +IN +NS +ns2\.multi\.local\.$' "Zona inversa: segundo NS en su propia línea"
assert_file_matches "$MULTI_REV" '^2 +IN +PTR +ns2\.multi\.local\.$' "PTR automático del glue del segundo NS"
if [ "$REAL_BIND" -eq 1 ]; then
    if "$SCRIPT" -c "$MULTI_NS" --check -q >"$TMP_TEST/out_18_check.txt" 2>&1; then
        pass "named-checkzone real acepta la zona con varios NS"
    else
        fail "named-checkzone real rechaza la zona con varios NS (ver $TMP_TEST/out_18_check.txt)"
    fi
fi

echo "=== Test 19: Validación de rutas del servidor (bind_dir, cache_dir, zones_subdir) ==="
path_cfg() {
    printf 'server:\n  hostname: ns1\n%s\nzones:\n  - domain: a.local\n' "$2" >"$TMP_TEST/path_$1.yaml"
    printf '%s' "$TMP_TEST/path_$1.yaml"
}
assert_fails "bind_dir con comillas (inyección en named.conf) se rechaza" \
    "$SCRIPT" -c "$(path_cfg quote '  bind_dir: "/etc/bind\"; include \"/tmp/x"')" --lint
assert_fails "bind_dir relativo se rechaza" "$SCRIPT" -c "$(path_cfg rel '  bind_dir: etc/bind')" --lint
assert_fails "bind_dir con '..' se rechaza" "$SCRIPT" -c "$(path_cfg dotdot '  bind_dir: /etc/../tmp')" --lint
assert_fails "cache_dir relativo se rechaza" "$SCRIPT" -c "$(path_cfg cache '  cache_dir: var/cache')" --lint
assert_fails "zones_subdir absoluto se rechaza" "$SCRIPT" -c "$(path_cfg zabs '  zones_subdir: /zones')" --lint
assert_fails "zones_subdir que sale con '..' se rechaza" "$SCRIPT" -c "$(path_cfg zup '  zones_subdir: ../fuera')" --lint
assert_fails "zones_subdir vacío se rechaza" "$SCRIPT" -c "$(path_cfg zempty '  zones_subdir: ""')" --lint
assert_fails "zones_subdir con barra invertida se rechaza" "$SCRIPT" -c "$(path_cfg zbs '  zones_subdir: "zo\\\\nes"')" --lint
if "$SCRIPT" -c "$(path_cfg ok '  bind_dir: /etc/bind/
  cache_dir: /var/cache/bind/
  zones_subdir: zonas/internas')" --lint >"$TMP_TEST/out_19.txt" 2>&1; then
    pass "Rutas válidas (barra final y subdirectorio anidado) se aceptan"
else
    fail "Rutas válidas rechazadas (ver $TMP_TEST/out_19.txt)"
fi
"$SCRIPT" -c "$(path_cfg quote '  bind_dir: "/etc/bind\"; include \"/tmp/x"')" --lint >"$TMP_TEST/out_19b.txt" 2>&1 || true
assert_file_contains "$TMP_TEST/out_19b.txt" "server.bind_dir contiene un carácter no permitido" "El error indica qué opción y por qué"

echo "----------------------------------------------"
printf 'Resumen: %d pasadas, %d fallidas\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
