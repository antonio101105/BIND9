#!/usr/bin/env bash
# ==============================================================================
# bind9-gen.sh - Generador IaC declarativo para servidores DNS BIND9
# ==============================================================================
# Convierte un archivo declarativo (YAML o JSON) en una configuración BIND9
# completa y validada (named.conf.options, named.conf.local, zonas directas e
# inversas), evitando errores de sintaxis manuales.
#
# Pensado para despliegue seguro en máquinas virtuales (Debian/Ubuntu/RHEL) con
# backup, named-checkconf, named-checkzone, recarga y rollback automático, y
# validación aislada en contenedores Docker durante pruebas.
#
# Compatible con Bash 3.2+ y herramientas POSIX estándar (sin dependencias
# externas para YAML).
# ==============================================================================

set -euo pipefail

VERSION="1.1.0"
IR_SEP="$(printf '\037')"

# Valores por defecto de CLI
CONFIG_FILE=""
OUTPUT_DIR="./out"
MODE="generate" # generate | check | diff | apply | init | interactive | verify
MODE_EXPLICIT=0
NO_BACKUP=0
OVERWRITE_MAIN_CONF=0
SKIP_BIND_CHECK=0
VERBOSE=0
QUIET=0
ASSUME_YES=0
DO_INSTALL=0
DO_BOOTSTRAP=0

# Servidor DNS consultado por --verify
VERIFY_SERVER="${BIND9GEN_DNS_SERVER:-127.0.0.1}"

# Redes cliente que el asistente propone por defecto en allow_query y allow_recursion,
# además de localhost y la red detectada del equipo. Lista separada por comas; si se
# define vacía (BIND9GEN_CLIENT_NETS=) no se añade ninguna. 10.0.0.0/16 es la red de
# los clientes que llegan a través del router del laboratorio.
CLIENT_NETS_DEFAULT="${BIND9GEN_CLIENT_NETS-10.0.0.0/16}"

# Directorio temporal de trabajo
WORK_DIR=""

# Ruta absoluta de este script: las acciones del menú (--check, --diff, --apply,
# --verify) se ejecutan en un proceso hijo para que un error no cierre el asistente.
BASH_BIN="${BASH:-bash}"
SELF_PATH=""
resolve_self_path() {
    local p="$1"
    case "$p" in
        */*) ;;
        *)
            if [ ! -f "$p" ]; then
                p="$(command -v "$p" 2>/dev/null || true)"
            fi
            ;;
    esac
    if [ -n "$p" ] && [ -f "$p" ]; then
        SELF_PATH="$(cd "$(dirname "$p")" && pwd)/$(basename "$p")"
    fi
}
resolve_self_path "$0"

# ------------------------------------------------------------------------------
# Utilidades de salida y limpieza
# ------------------------------------------------------------------------------
if [ -t 1 ] && [ "${NO_COLOR:-}" = "" ]; then
    C_RESET="$(printf '\033[0m')"
    C_RED="$(printf '\033[0;31m')"
    C_GREEN="$(printf '\033[0;32m')"
    C_YELLOW="$(printf '\033[0;33m')"
    C_BLUE="$(printf '\033[0;34m')"
else
    C_RESET="" C_RED="" C_GREEN="" C_YELLOW="" C_BLUE=""
fi

log_info() {
    [ "$QUIET" -eq 1 ] && return 0
    printf '%s[INFO]%s %s\n' "$C_BLUE" "$C_RESET" "$*"
}

log_ok() {
    [ "$QUIET" -eq 1 ] && return 0
    printf '%s[OK]%s   %s\n' "$C_GREEN" "$C_RESET" "$*"
}

log_warn() {
    printf '%s[WARN]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2
}

log_err() {
    printf '%s[ERR]%s  %s\n' "$C_RED" "$C_RESET" "$*" >&2
}

log_debug() {
    [ "$VERBOSE" -eq 1 ] || return 0
    printf '[DBG]  %s\n' "$*" >&2
}

die() {
    log_err "$*"
    exit 1
}

cleanup() {
    if [ -n "${WORK_DIR:-}" ] && [ -d "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR"
    fi
}
trap cleanup EXIT

usage() {
    cat <<'EOF'
Uso: bind9-gen.sh [OPCIONES]

Generador declarativo de configuración BIND9 (Infraestructura como Código).

Puesta en marcha (una sola vez por máquina):
      --install             Instala este script como comando global (/usr/local/bin/bind9-gen)
      --bootstrap           Prepara el servidor: instala BIND9 si falta (apt/dnf/yum), abre
                            53/tcp y 53/udp en ufw/firewalld y habilita el servicio named/bind9
  -y, --yes                 Responde "sí" a las preguntas de --install / --bootstrap

Configuración:
  -i, --interactive         Asistente interactivo: pide todo lo necesario, guarda el estado y
                            permite listar/añadir/editar/borrar zonas y registros y desplegar
                            (también se activa si se ejecuta sin argumentos)
  -c, --config <archivo>    Archivo de configuración YAML o JSON. Sin -c se usa el archivo de
                            estado por defecto: /etc/bind/bind9-gen.yaml (root) o ./dns_config.yaml
  -o, --output <directorio> Directorio de salida local (por defecto: ./out)
      --check               Genera en temporal y valida sintaxis + BIND9 sin escribir en salida
      --diff                Muestra diferencias entre la configuración generada y el sistema (/etc/bind)
      --apply               Valida, hace backup y despliega en el sistema (requiere root)
      --verify              Comprueba servicio, puerto 53 y resolución (dig @127.0.0.1) de todos
                            los registros configurados, mostrando OK/FAIL
      --lint                Valida solo el archivo (sintaxis y reglas DNS) sin usar BIND9 ni root
      --init [archivo]      Crea una plantilla inicial dns_config.yaml (o ruta indicada)
      --no-backup           No crear backup en --apply (no recomendado)
      --overwrite-main-conf Sobrescribir también named.conf principal en --apply
      --skip-bind-check     Permite generar aunque named-checkconf/named-checkzone no estén instalados
  -v, --verbose             Muestra información detallada
  -q, --quiet               Reduce salida informativa
  -h, --help                Muestra esta ayuda
      --version             Muestra la versión del script

Ejemplos:
  sudo ./bind9-gen.sh --install --bootstrap   # una sola vez en la VM
  sudo bind9-gen                              # asistente: pregunta todo, aplica y verifica
  sudo bind9-gen --verify
  bind9-gen.sh -i
  bind9-gen.sh -i -c dns_config.yaml
  bind9-gen.sh --init dns_config.yaml
  bind9-gen.sh -c dns_config.yaml -o ./build
  bind9-gen.sh -c dns_config.yaml --check
  bind9-gen.sh -c dns_config.yaml --diff
  sudo bind9-gen.sh -c dns_config.yaml --apply
EOF
}

# ------------------------------------------------------------------------------
# Plantilla inicial (--init)
# ------------------------------------------------------------------------------
cmd_init() {
    local target="${1:-dns_config.yaml}"
    if [ -e "$target" ]; then
        die "El archivo '$target' ya existe. Elimínalo o indica otra ruta."
    fi
    local parent
    parent="$(dirname "$target")"
    [ "$parent" = "." ] || mkdir -p "$parent"

    cat >"$target" <<'EOF'
# ==============================================================================
# Configuración declarativa para BIND9 (bind9-gen.sh)
# ==============================================================================
server:
  hostname: ns1
  default_ttl: 3600
  listen_on:
    - any
  listen_on_v6:
    - none
  recursion: true
  allow_query:
    - localhost
    - 192.168.1.0/24
  allow_recursion:
    - localhost
    - 192.168.1.0/24
  allow_transfer:
    - none
  forwarders:
    - 1.1.1.1
    - 8.8.8.8
  forward_mode: first        # first | only
  dnssec_validation: auto    # auto | yes | no
  hide_version: true
  bind_dir: /etc/bind
  zones_subdir: zones
  cache_dir: /var/cache/bind
  zone_type: master          # master | primary
  service_name: auto         # auto | bind9 | named

soa:
  serial: auto               # auto (YYYYMMDDNN) o entero fijo (ej. 2026010101)
  email: hostmaster          # hostmaster -> hostmaster.<dominio>. o correo completo
  refresh: 86400
  retry: 7200
  expire: 3600000
  minimum: 3600

zones:
  - domain: homelab.local
    ttl: 3600
    auto_ptr: true
    ns:
      - name: ns1.homelab.local
        ip: 192.168.1.10
    records:
      - name: "@"
        type: A
        value: 192.168.1.10
      - name: gateway
        type: A
        value: 192.168.1.1
      - name: app
        type: A
        value: 192.168.1.20
      - name: web
        type: CNAME
        value: app
      - name: mail
        type: A
        value: 192.168.1.30
      - name: "@"
        type: MX
        priority: 10
        value: mail.homelab.local
      - name: "@"
        type: TXT
        value: "v=spf1 mx -all"
EOF
    log_ok "Plantilla creada en '$target'. Edítala y ejecuta: $0 -c $target"
}

# ------------------------------------------------------------------------------
# Parsers de entrada (YAML en awk puro / JSON vía jq o python3)
# ------------------------------------------------------------------------------
parse_yaml_to_ir() {
    local yaml_file="$1"
    local ir_file="$2"

    awk '
    function trim(s) {
        sub(/^[ \t\r\n]+/, "", s)
        sub(/[ \t\r\n]+$/, "", s)
        return s
    }

    function strip_comment(s,    i, c, prev, in_sq, in_dq, out) {
        in_sq = 0
        in_dq = 0
        out = ""
        for (i = 1; i <= length(s); i++) {
            c = substr(s, i, 1)
            prev = (i > 1) ? substr(s, i - 1, 1) : ""
            if (c == "\047" && !in_dq) {
                in_sq = !in_sq
            } else if (c == "\"" && !in_sq && prev != "\\") {
                in_dq = !in_dq
            } else if (c == "#" && !in_sq && !in_dq) {
                if (i == 1 || prev == " " || prev == "\t") {
                    break
                }
            }
            out = out c
        }
        return out
    }

    function unquote(s,    first, last) {
        s = trim(s)
        if (length(s) >= 2) {
            first = substr(s, 1, 1)
            last = substr(s, length(s), 1)
            if (first == "\"" && last == "\"") {
                s = substr(s, 2, length(s) - 2)
                gsub(/\\"/, "\"", s)
                gsub(/\\\\/, "\\", s)
                return s
            }
            if (first == "\047" && last == "\047") {
                s = substr(s, 2, length(s) - 2)
                gsub(/\047\047/, "\047", s)
                return s
            }
        }
        return s
    }

    function count_indent(s,    i, c, n) {
        n = 0
        for (i = 1; i <= length(s); i++) {
            c = substr(s, i, 1)
            if (c == " ") {
                n++
            } else if (c == "\t") {
                printf("ERROR: Tabulación detectada en línea %d; usa espacios en YAML.\n", NR) > "/dev/stderr"
                exit 2
            } else {
                break
            }
        }
        return n
    }

    function split_inline_list(raw, arr,    inner, i, c, prev, in_sq, in_dq, token, count) {
        inner = trim(raw)
        inner = substr(inner, 2, length(inner) - 2)
        count = 0
        token = ""
        in_sq = 0
        in_dq = 0
        for (i = 1; i <= length(inner); i++) {
            c = substr(inner, i, 1)
            prev = (i > 1) ? substr(inner, i - 1, 1) : ""
            if (c == "\047" && !in_dq) {
                in_sq = !in_sq
                token = token c
            } else if (c == "\"" && !in_sq && prev != "\\") {
                in_dq = !in_dq
                token = token c
            } else if (c == "," && !in_sq && !in_dq) {
                token = unquote(token)
                if (token != "") {
                    count++
                    arr[count] = token
                }
                token = ""
            } else {
                token = token c
            }
        }
        token = unquote(token)
        if (token != "") {
            count++
            arr[count] = token
        }
        return count
    }

    function parse_kv(s, kv,    i, c, in_sq, in_dq, prev, k, v) {
        in_sq = 0
        in_dq = 0
        for (i = 1; i <= length(s); i++) {
            c = substr(s, i, 1)
            prev = (i > 1) ? substr(s, i - 1, 1) : ""
            if (c == "\047" && !in_dq) {
                in_sq = !in_sq
            } else if (c == "\"" && !in_sq && prev != "\\") {
                in_dq = !in_dq
            } else if (c == ":" && !in_sq && !in_dq) {
                if (i == length(s) || substr(s, i + 1, 1) == " " || substr(s, i + 1, 1) == "\t") {
                    k = trim(substr(s, 1, i - 1))
                    v = trim(substr(s, i + 1))
                    kv["key"] = unquote(k)
                    kv["val"] = v
                    return 1
                }
            }
        }
        return 0
    }

    function flush_ns() {
        if (ns_open) {
            if (section == "zones") {
                if (ns_name == "") {
                    printf("ERROR: Entrada ns sin nombre en zona %d.\n", z_idx) > "/dev/stderr"
                    exit 2
                }
                out_zonens[++n_zonens] = "ZONENS" S z_idx S ns_name S ns_ip
            } else if (section == "reverse_zones") {
                if (ns_name == "") {
                    printf("ERROR: Entrada ns sin nombre en zona inversa %d.\n", rz_idx) > "/dev/stderr"
                    exit 2
                }
                out_revns[++n_revns] = "REVNS" S rz_idx S ns_name
            }
            ns_open = 0
            ns_name = ""
            ns_ip = ""
        }
    }

    function flush_rec() {
        if (rec_open) {
            if (section == "zones") {
                out_zonerec[++n_zonerec] = "ZONEREC" S z_idx S rec_name S rec_type S rec_val S rec_prio S rec_weight S rec_port S rec_ttl S rec_ptr
            } else if (section == "reverse_zones") {
                out_revrec[++n_revrec] = "REVREC" S rz_idx S rec_ip S rec_val S rec_ttl
            }
            rec_open = 0
            rec_name = ""; rec_type = ""; rec_val = ""; rec_prio = ""
            rec_weight = ""; rec_port = ""; rec_ttl = ""; rec_ptr = ""; rec_ip = ""
        }
    }

    function set_ns_field(k, v) {
        if (k == "name") ns_name = unquote(v)
        else if (k == "ip") ns_ip = unquote(v)
        else {
            printf("ERROR: Clave desconocida en ns (%s) línea %d.\n", k, NR) > "/dev/stderr"
            exit 2
        }
    }

    function set_rec_field(k, v) {
        v = unquote(v)
        if (k == "name") rec_name = v
        else if (k == "type") rec_type = v
        else if (k == "value") rec_val = v
        else if (k == "priority") rec_prio = v
        else if (k == "weight") rec_weight = v
        else if (k == "port") rec_port = v
        else if (k == "ttl") rec_ttl = v
        else if (k == "ptr") rec_ptr = v
        else if (k == "ip") rec_ip = v
        else {
            printf("ERROR: Clave desconocida en registro (%s) línea %d.\n", k, NR) > "/dev/stderr"
            exit 2
        }
    }

    function set_zone_field(k, v) {
        v = unquote(v)
        if (k == "domain") z_domain[z_idx] = v
        else if (k == "ttl") z_ttl[z_idx] = v
        else if (k == "auto_ptr") z_auto_ptr[z_idx] = v
        else {
            printf("ERROR: Clave desconocida en zona (%s) línea %d.\n", k, NR) > "/dev/stderr"
            exit 2
        }
    }

    function set_revzone_field(k, v) {
        v = unquote(v)
        if (k == "subnet") rz_subnet[rz_idx] = v
        else if (k == "ttl") rz_ttl[rz_idx] = v
        else {
            printf("ERROR: Clave desconocida en zona inversa (%s) línea %d.\n", k, NR) > "/dev/stderr"
            exit 2
        }
    }

    function handle_zone_prop(k, v,    n, i, items) {
        if (k == "ns" || k == "records") {
            z_sub = k
            if (v != "" && v != "[]") {
                if (substr(v, 1, 1) == "[" && substr(v, length(v), 1) == "]") {
                    n = split_inline_list(v, items)
                    for (i = 1; i <= n; i++) {
                        if (k == "ns") {
                            ns_open = 1; ns_name = items[i]; ns_ip = ""
                            flush_ns()
                        }
                    }
                } else {
                    printf("ERROR: \"%s\" espera una lista en línea %d.\n", k, NR) > "/dev/stderr"
                    exit 2
                }
            }
        } else {
            z_sub = ""
            if (section == "zones") {
                set_zone_field(k, v)
            } else {
                set_revzone_field(k, v)
            }
        }
    }

    BEGIN {
        S = "\037"
        section = ""
        active_opt_list = ""
        z_idx = 0
        rz_idx = 0
        z_sub = ""
        z_item_indent = -1
        rz_item_indent = -1
        sub_item_indent = -1
        ns_open = 0; rec_open = 0
        n_opts = 0; n_zonens = 0; n_zonerec = 0; n_revns = 0; n_revrec = 0
    }

    {
        raw = $0
        sub(/\r$/, "", raw)
        clean = strip_comment(raw)
        if (trim(clean) == "") next

        indent = count_indent(clean)
        line = trim(clean)

        if (indent == 0) {
            if (!parse_kv(line, kv)) {
                printf("ERROR: Sintaxis YAML inválida en línea %d: %s\n", NR, line) > "/dev/stderr"
                exit 2
            }
            flush_ns()
            flush_rec()
            section = kv["key"]
            active_opt_list = ""
            z_sub = ""
            sub_item_indent = -1
            if (section != "server" && section != "soa" && section != "zones" && section != "reverse_zones") {
                printf("ERROR: Sección raíz desconocida \"%s\" en línea %d.\n", section, NR) > "/dev/stderr"
                exit 2
            }
            if (kv["val"] != "" && kv["val"] != "[]") {
                printf("ERROR: La sección \"%s\" debe contener claves o elementos, no \"%s\" (línea %d).\n", section, kv["val"], NR) > "/dev/stderr"
                exit 2
            }
            next
        }

        if (section == "server" || section == "soa") {
            if (substr(line, 1, 2) == "- " || line == "-") {
                if (active_opt_list == "") {
                    printf("ERROR: Elemento de lista inesperado en línea %d.\n", NR) > "/dev/stderr"
                    exit 2
                }
                val = unquote(trim(substr(line, 2)))
                if (val != "") {
                    out_opts[++n_opts] = "OPTLIST" S section "." active_opt_list S val
                }
                next
            }
            if (!parse_kv(line, kv)) {
                printf("ERROR: Sintaxis inválida en sección %s línea %d: %s\n", section, NR, line) > "/dev/stderr"
                exit 2
            }
            k = kv["key"]; v = kv["val"]
            if (v == "") {
                active_opt_list = k
            } else if (substr(v, 1, 1) == "[" && substr(v, length(v), 1) == "]") {
                active_opt_list = ""
                n = split_inline_list(v, items)
                for (i = 1; i <= n; i++) {
                    out_opts[++n_opts] = "OPTLIST" S section "." k S items[i]
                }
            } else {
                active_opt_list = ""
                out_opts[++n_opts] = "OPT" S section "." k S unquote(v)
            }
            next
        }

        if (section == "zones" || section == "reverse_zones") {
            is_dash = (substr(line, 1, 2) == "- " || line == "-")

            if (section == "zones" && is_dash && (z_item_indent == -1 || indent <= z_item_indent)) {
                flush_ns()
                flush_rec()
                z_item_indent = indent
                z_idx++
                z_domain[z_idx] = ""; z_ttl[z_idx] = ""; z_auto_ptr[z_idx] = ""
                z_sub = ""
                sub_item_indent = -1
                rest = trim(substr(line, 2))
                if (rest != "") {
                    if (!parse_kv(rest, kv)) {
                        printf("ERROR: Elemento de zona inválido en línea %d.\n", NR) > "/dev/stderr"
                        exit 2
                    }
                    handle_zone_prop(kv["key"], kv["val"])
                }
                next
            }

            if (section == "reverse_zones" && is_dash && (rz_item_indent == -1 || indent <= rz_item_indent)) {
                flush_ns()
                flush_rec()
                rz_item_indent = indent
                rz_idx++
                rz_subnet[rz_idx] = ""; rz_ttl[rz_idx] = ""
                z_sub = ""
                sub_item_indent = -1
                rest = trim(substr(line, 2))
                if (rest != "") {
                    if (!parse_kv(rest, kv)) {
                        printf("ERROR: Elemento de zona inversa inválido en línea %d.\n", NR) > "/dev/stderr"
                        exit 2
                    }
                    handle_zone_prop(kv["key"], kv["val"])
                }
                next
            }

            if (is_dash) {
                if (z_sub == "") {
                    printf("ERROR: Lista inesperada en línea %d.\n", NR) > "/dev/stderr"
                    exit 2
                }
                sub_item_indent = indent
                rest = trim(substr(line, 2))
                if (z_sub == "ns") {
                    flush_ns()
                    ns_open = 1; ns_name = ""; ns_ip = ""
                    if (rest != "") {
                        if (parse_kv(rest, kv)) {
                            set_ns_field(kv["key"], kv["val"])
                        } else {
                            ns_name = unquote(rest)
                        }
                    }
                } else if (z_sub == "records") {
                    flush_rec()
                    rec_open = 1
                    rec_name = ""; rec_type = ""; rec_val = ""; rec_prio = ""
                    rec_weight = ""; rec_port = ""; rec_ttl = ""; rec_ptr = ""; rec_ip = ""
                    if (rest != "") {
                        if (!parse_kv(rest, kv)) {
                            printf("ERROR: Registro inválido en línea %d: %s\n", NR, rest) > "/dev/stderr"
                            exit 2
                        }
                        set_rec_field(kv["key"], kv["val"])
                    }
                }
                next
            }

            if (!parse_kv(line, kv)) {
                printf("ERROR: Sintaxis YAML inválida en línea %d: %s\n", NR, line) > "/dev/stderr"
                exit 2
            }
            k = kv["key"]; v = kv["val"]

            if (sub_item_indent != -1 && indent > sub_item_indent) {
                if (z_sub == "ns" && ns_open) {
                    set_ns_field(k, v)
                    next
                }
                if (z_sub == "records" && rec_open) {
                    set_rec_field(k, v)
                    next
                }
            }

            flush_ns()
            flush_rec()
            sub_item_indent = -1

            handle_zone_prop(k, v)
            next
        }
    }

    END {
        flush_ns()
        flush_rec()
        for (i = 1; i <= n_opts; i++) print out_opts[i]
        for (i = 1; i <= z_idx; i++) {
            print "ZONE" S i S z_domain[i] S z_ttl[i] S z_auto_ptr[i]
        }
        for (i = 1; i <= n_zonens; i++) print out_zonens[i]
        for (i = 1; i <= n_zonerec; i++) print out_zonerec[i]
        for (i = 1; i <= rz_idx; i++) {
            print "REVZONE" S i S rz_subnet[i] S rz_ttl[i]
        }
        for (i = 1; i <= n_revns; i++) print out_revns[i]
        for (i = 1; i <= n_revrec; i++) print out_revrec[i]
    }
    ' "$yaml_file" >"$ir_file"
}

parse_json_to_ir() {
    local json_file="$1"
    local ir_file="$2"

    if command -v jq >/dev/null 2>&1; then
        jq -r '
          "\u001f" as $s |
          def emit_kv($prefix; $obj):
            ($obj // {}) | to_entries[] |
            if (.value | type) == "array" then
              .key as $k | .value[] | "OPTLIST\($s)\($prefix).\($k)\($s)\(.)"
            else
              "OPT\($s)\($prefix).\(.key)\($s)\(.value)"
            end;
          emit_kv("server"; .server),
          emit_kv("soa"; .soa),
          ((.zones // []) | to_entries[] |
            (.key + 1) as $idx | .value as $z |
            "ZONE\($s)\($idx)\($s)\($z.domain // "")\($s)\($z.ttl // "")\($s)\($z.auto_ptr // "")",
            (($z.ns // [])[] |
              if type == "string" then
                "ZONENS\($s)\($idx)\($s)\(.)\($s)"
              else
                "ZONENS\($s)\($idx)\($s)\(.name // "")\($s)\(.ip // "")"
              end
            ),
            (($z.records // [])[] |
              "ZONEREC\($s)\($idx)\($s)\(.name // "")\($s)\(.type // "")\($s)\(.value // "")\($s)\(.priority // "")\($s)\(.weight // "")\($s)\(.port // "")\($s)\(.ttl // "")\($s)\(.ptr // "")"
            )
          ),
          ((.reverse_zones // []) | to_entries[] |
            (.key + 1) as $idx | .value as $rz |
            "REVZONE\($s)\($idx)\($s)\($rz.subnet // "")\($s)\($rz.ttl // "")",
            (($rz.ns // [])[] |
              if type == "string" then
                "REVNS\($s)\($idx)\($s)\(.)"
              else
                "REVNS\($s)\($idx)\($s)\(.name // "")"
              end
            ),
            (($rz.records // [])[] |
              "REVREC\($s)\($idx)\($s)\(.ip // "")\($s)\(.value // "")\($s)\(.ttl // "")"
            )
          )
        ' "$json_file" >"$ir_file"
    elif command -v python3 >/dev/null 2>&1; then
        python3 - "$json_file" >"$ir_file" <<'PYEOF'
import json, sys

S = "\x1f"
with open(sys.argv[1], "r", encoding="utf-8") as f:
    data = json.load(f)

def bstr(v):
    if v is None:
        return ""
    if isinstance(v, bool):
        return "true" if v else "false"
    return str(v)

for sec in ("server", "soa"):
    obj = data.get(sec) or {}
    for k, v in obj.items():
        if isinstance(v, list):
            for item in v:
                print(S.join(["OPTLIST", f"{sec}.{k}", bstr(item)]))
        else:
            print(S.join(["OPT", f"{sec}.{k}", bstr(v)]))

for idx, z in enumerate(data.get("zones") or [], 1):
    print(S.join(["ZONE", str(idx), bstr(z.get("domain")), bstr(z.get("ttl")), bstr(z.get("auto_ptr"))]))
    for ns in z.get("ns") or []:
        if isinstance(ns, str):
            print(S.join(["ZONENS", str(idx), ns, ""]))
        else:
            print(S.join(["ZONENS", str(idx), bstr(ns.get("name")), bstr(ns.get("ip"))]))
    for rec in z.get("records") or []:
        print(S.join([
            "ZONEREC", str(idx),
            bstr(rec.get("name")), bstr(rec.get("type")), bstr(rec.get("value")),
            bstr(rec.get("priority")), bstr(rec.get("weight")), bstr(rec.get("port")),
            bstr(rec.get("ttl")), bstr(rec.get("ptr"))
        ]))

for idx, rz in enumerate(data.get("reverse_zones") or [], 1):
    print(S.join(["REVZONE", str(idx), bstr(rz.get("subnet")), bstr(rz.get("ttl"))]))
    for ns in rz.get("ns") or []:
        if isinstance(ns, str):
            print(S.join(["REVNS", str(idx), ns]))
        else:
            print(S.join(["REVNS", str(idx), bstr(ns.get("name"))]))
    for rec in rz.get("records") or []:
        print(S.join([
            "REVREC", str(idx),
            bstr(rec.get("ip")), bstr(rec.get("value")), bstr(rec.get("ttl"))
        ]))
PYEOF
    else
        die "Para leer archivos .json se requiere 'jq' o 'python3' (o usa formato .yaml sin dependencias)."
    fi
}

# ------------------------------------------------------------------------------
# Validación y normalización DNS
# ------------------------------------------------------------------------------
to_lower() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

to_upper() {
    printf '%s' "$1" | tr '[:lower:]' '[:upper:]'
}

normalize_bool() {
    local val
    val="$(to_lower "$1")"
    case "$val" in
        true|yes|1|on) printf 'true' ;;
        false|no|0|off) printf 'false' ;;
        *) return 1 ;;
    esac
}

is_valid_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

is_valid_ipv4() {
    local ip="$1"
    local old_ifs="$IFS"
    local oct
    IFS='.'
    # shellcheck disable=SC2086
    set -- $ip
    IFS="$old_ifs"
    [ "$#" -eq 4 ] || return 1
    for oct in "$1" "$2" "$3" "$4"; do
        is_valid_uint "$oct" || return 1
        [ "$oct" -ge 0 ] && [ "$oct" -le 255 ] || return 1
        case "$oct" in
            0[0-9]*) return 1 ;;
        esac
    done
    return 0
}

is_valid_ipv6() {
    local ip="$1"
    case "$ip" in
        *:*)
            case "$ip" in
                *[!0-9a-fA-F:]*) return 1 ;;
                *::*::*) return 1 ;;
            esac
            return 0
            ;;
        *) return 1 ;;
    esac
}

is_valid_cidr() {
    local val="$1"
    case "$val" in
        */*)
            local ip="${val%%/*}"
            local mask="${val#*/}"
            is_valid_uint "$mask" || return 1
            if is_valid_ipv4 "$ip"; then
                [ "$mask" -ge 0 ] && [ "$mask" -le 32 ] || return 1
                return 0
            elif is_valid_ipv6 "$ip"; then
                [ "$mask" -ge 0 ] && [ "$mask" -le 128 ] || return 1
                return 0
            fi
            return 1
            ;;
        *) return 1 ;;
    esac
}

is_valid_acl_entry() {
    local entry="$1"
    case "$entry" in
        any|none|localhost|localnets) return 0 ;;
        *)
            is_valid_ipv4 "$entry" && return 0
            is_valid_ipv6 "$entry" && return 0
            is_valid_cidr "$entry" && return 0
            return 1
            ;;
    esac
}

is_valid_domain() {
    local d="$1"
    d="${d%.}"
    [ -n "$d" ] || return 1
    [ "${#d}" -le 253 ] || return 1
    case "$d" in
        .*|*..*|*-|*-.*) return 1 ;;
    esac
    awk -v d="$d" 'BEGIN {
        n = split(d, labels, ".")
        for (i = 1; i <= n; i++) {
            l = labels[i]
            if (length(l) < 1 || length(l) > 63) exit 1
            if (l !~ /^[A-Za-z0-9_]([A-Za-z0-9_-]*[A-Za-z0-9_])?$/) exit 1
        }
        exit 0
    }'
}

is_valid_owner_name() {
    local name="$1"
    [ "$name" = "@" ] && return 0
    [ "$name" = "*" ] && return 0
    local clean="${name%.}"
    [ -n "$clean" ] || return 1
    awk -v s="$clean" 'BEGIN {
        n = split(s, labels, ".")
        for (i = 1; i <= n; i++) {
            l = labels[i]
            if (i == 1 && l == "*") continue
            if (length(l) < 1 || length(l) > 63) exit 1
            if (l !~ /^[A-Za-z0-9_]([A-Za-z0-9_-]*[A-Za-z0-9_])?$/) exit 1
        }
        exit 0
    }'
}

normalize_fqdn_target() {
    local val="$1"
    local domain="${2:-}"
    if [ "$val" = "@" ]; then
        if [ -n "$domain" ]; then
            printf '%s.' "${domain%.}"
        else
            printf '@'
        fi
        return 0
    fi
    case "$val" in
        *.) printf '%s' "$val" ;;
        *.*) printf '%s.' "$val" ;;
        *) printf '%s' "$val" ;;
    esac
}

normalize_owner_in_zone() {
    local owner="$1"
    local domain="${2%.}"
    local owner_no_dot="${owner%.}"

    if [ "$owner" = "@" ] || [ "$owner_no_dot" = "$domain" ]; then
        printf '@'
        return 0
    fi

    case "$owner" in
        *.)
            printf '%s' "$owner"
            ;;
        *."$domain")
            printf '%s.' "$owner"
            ;;
        *)
            printf '%s' "$owner"
            ;;
    esac
}

owner_to_fqdn() {
    local owner="$1"
    local domain="${2%.}"
    local owner_no_dot="${owner%.}"
    if [ "$owner" = "@" ] || [ "$owner_no_dot" = "$domain" ]; then
        printf '%s.' "$domain"
        return 0
    fi
    case "$owner" in
        *.) printf '%s' "$owner" ;;
        *."$domain") printf '%s.' "$owner" ;;
        *.*) printf '%s.' "$owner" ;;
        *) printf '%s.%s.' "$owner" "$domain" ;;
    esac
}

format_soa_email() {
    local email="$1"
    local domain="${2%.}"
    local clean="${email%.}"
    case "$clean" in
        *@*)
            local local_part="${clean%%@*}"
            local mail_dom="${clean#*@}"
            local escaped_local
            escaped_local="$(printf '%s' "$local_part" | sed 's/\./\\./g')"
            printf '%s.%s.' "$escaped_local" "$mail_dom"
            ;;
        *.*)
            printf '%s.' "$clean"
            ;;
        *)
            printf '%s.%s.' "$clean" "$domain"
            ;;
    esac
}

format_txt_rdata() {
    local txt="$1"
    awk -v s="$txt" 'BEGIN {
        gsub(/\\/, "\\\\", s)
        gsub(/"/, "\\\"", s)
        if (length(s) == 0) {
            printf("\"\"")
            exit 0
        }
        out = ""
        pos = 1
        while (pos <= length(s)) {
            chunk = substr(s, pos, 250)
            out = (out == "" ? "" : out " ") "\"" chunk "\""
            pos += 250
        }
        printf("%s", out)
    }'
}

compute_serial() {
    local cfg_serial="$1"
    local existing_file="$2"
    if [ "$cfg_serial" != "auto" ]; then
        is_valid_uint "$cfg_serial" || die "soa.serial debe ser 'auto' o un entero positivo (recibido: '$cfg_serial')."
        printf '%s' "$cfg_serial"
        return 0
    fi
    local today
    today="$(date +%Y%m%d)"
    local serial="${today}01"
    if [ -n "$existing_file" ] && [ -f "$existing_file" ]; then
        local old_serial
        old_serial="$(awk '/; Serial/ { print $1; exit }' "$existing_file" 2>/dev/null || true)"
        if is_valid_uint "$old_serial" && [ "${#old_serial}" -eq 10 ]; then
            local old_day="${old_serial%??}"
            if [ "$old_day" = "$today" ]; then
                local seq=$((10#${old_serial#"$today"} + 1))
                if [ "$seq" -le 99 ]; then
                    serial="$(printf '%s%02d' "$today" "$seq")"
                else
                    serial=$((old_serial + 1))
                fi
            elif [ "$old_serial" -ge "$serial" ]; then
                serial=$((old_serial + 1))
            fi
        fi
    fi
    printf '%s' "$serial"
}

finalize_zone_serial() {
    local zone_file="$1"
    local existing_file="$2"
    [ "$SOA_SERIAL" = "auto" ] || return 0
    [ -n "$existing_file" ] && [ -f "$existing_file" ] || return 0

    local old_serial
    old_serial="$(awk '/; Serial/ { print $1; exit }' "$existing_file" 2>/dev/null || true)"
    is_valid_uint "$old_serial" || return 0

    local test_file="$WORK_DIR/serial_cmp.tmp"
    awk -v s="$old_serial" '/; Serial/ { sub(/[0-9]+/, s) } { print }' "$zone_file" >"$test_file"
    if cmp -s "$test_file" "$existing_file"; then
        cp "$test_file" "$zone_file"
    fi
}

subnet_to_rev_zone() {
    local subnet="$1"
    local ip="${subnet%%/*}"
    local mask="${subnet#*/}"
    is_valid_ipv4 "$ip" || die "Subred inversa inválida: '$subnet'"
    local old_ifs="$IFS"
    IFS='.'
    # shellcheck disable=SC2086
    set -- $ip
    IFS="$old_ifs"
    case "$mask" in
        24) printf '%s.%s.%s.in-addr.arpa' "$3" "$2" "$1" ;;
        16) printf '%s.%s.in-addr.arpa' "$2" "$1" ;;
        8)  printf '%s.in-addr.arpa' "$1" ;;
        *)  die "Las subredes inversas soportadas son /8, /16 o /24 (recibido: '$subnet')." ;;
    esac
}

ip_to_ptr_host_for_rev_zone() {
    local ip="$1"
    local rev_zone="$2"
    local old_ifs="$IFS"
    IFS='.'
    # shellcheck disable=SC2086
    set -- $ip
    IFS="$old_ifs"
    local o1="$1" o2="$2" o3="$3" o4="$4"

    if [ "$rev_zone" = "${o3}.${o2}.${o1}.in-addr.arpa" ]; then
        printf '%s' "$o4"
        return 0
    elif [ "$rev_zone" = "${o2}.${o1}.in-addr.arpa" ]; then
        printf '%s.%s' "$o4" "$o3"
        return 0
    elif [ "$rev_zone" = "${o1}.in-addr.arpa" ]; then
        printf '%s.%s.%s' "$o4" "$o3" "$o2"
        return 0
    fi
    return 1
}

# ------------------------------------------------------------------------------
# Carga de configuración desde IR y generación
# ------------------------------------------------------------------------------
init_defaults() {
    SRV_HOSTNAME="ns1"
    SRV_DEFAULT_TTL="3600"
    SRV_RECURSION="true"
    SRV_FORWARD_MODE="first"
    SRV_DNSSEC="auto"
    SRV_HIDE_VERSION="true"
    SRV_BIND_DIR="/etc/bind"
    SRV_ZONES_SUBDIR="zones"
    SRV_CACHE_DIR="/var/cache/bind"
    SRV_ZONE_TYPE="master"
    SRV_SERVICE_NAME="auto"
    SRV_RATE_LIMIT=""

    SOA_SERIAL="auto"
    SOA_EMAIL="hostmaster"
    SOA_REFRESH="86400"
    SOA_RETRY="7200"
    SOA_EXPIRE="3600000"
    SOA_MINIMUM="3600"
}

append_list_item() {
    local list_file="$WORK_DIR/list_$1"
    printf '%s\n' "$2" >>"$list_file"
}

read_list_or_default() {
    local list_file="$WORK_DIR/list_$1"
    shift
    if [ -f "$list_file" ] && [ -s "$list_file" ]; then
        cat "$list_file"
    else
        local item
        for item in "$@"; do
            printf '%s\n' "$item"
        done
    fi
}

load_ir() {
    local ir_file="$1"
    local line tag a b

    while IFS= read -r line || [ -n "$line" ]; do
        [ -n "$line" ] || continue
        tag="${line%%"$IR_SEP"*}"
        case "$tag" in
            OPT)
                IFS="$IR_SEP" read -r _ a b <<EOF
$line
EOF
                case "$a" in
                    server.hostname) SRV_HOSTNAME="$b" ;;
                    server.default_ttl) SRV_DEFAULT_TTL="$b" ;;
                    server.recursion) SRV_RECURSION="$b" ;;
                    server.forward_mode) SRV_FORWARD_MODE="$b" ;;
                    server.dnssec_validation) SRV_DNSSEC="$b" ;;
                    server.hide_version) SRV_HIDE_VERSION="$b" ;;
                    server.bind_dir) SRV_BIND_DIR="${b%/}" ;;
                    server.zones_subdir) SRV_ZONES_SUBDIR="$b" ;;
                    server.cache_dir) SRV_CACHE_DIR="$b" ;;
                    server.zone_type) SRV_ZONE_TYPE="$b" ;;
                    server.service_name) SRV_SERVICE_NAME="$b" ;;
                    server.rate_limit) SRV_RATE_LIMIT="$b" ;;
                    soa.serial) SOA_SERIAL="$b" ;;
                    soa.email) SOA_EMAIL="$b" ;;
                    soa.refresh) SOA_REFRESH="$b" ;;
                    soa.retry) SOA_RETRY="$b" ;;
                    soa.expire) SOA_EXPIRE="$b" ;;
                    soa.minimum) SOA_MINIMUM="$b" ;;
                    *) die "Opción desconocida en configuración: '$a'" ;;
                esac
                ;;
            OPTLIST)
                IFS="$IR_SEP" read -r _ a b <<EOF
$line
EOF
                case "$a" in
                    server.listen_on|server.listen_on_v6|server.allow_query|server.allow_recursion|server.allow_transfer|server.forwarders)
                        append_list_item "${a#server.}" "$b"
                        ;;
                    *) die "Lista desconocida en configuración: '$a'" ;;
                esac
                ;;
            ZONE)
                printf '%s\n' "$line" >>"$WORK_DIR/zones.ir"
                ;;
            ZONENS)
                printf '%s\n' "$line" >>"$WORK_DIR/zonens.ir"
                ;;
            ZONEREC)
                printf '%s\n' "$line" >>"$WORK_DIR/zonerec.ir"
                ;;
            REVZONE)
                printf '%s\n' "$line" >>"$WORK_DIR/revzones.ir"
                ;;
            REVNS)
                printf '%s\n' "$line" >>"$WORK_DIR/revns.ir"
                ;;
            REVREC)
                printf '%s\n' "$line" >>"$WORK_DIR/revrec.ir"
                ;;
        esac
    done <"$ir_file"
}

# Las rutas del servidor acaban entre comillas en named.conf y en comandos de copia:
# se rechazan comillas, barras invertidas y saltos de línea (podrían inyectar
# directivas en named.conf) y componentes vacíos, "." o ".." (salirse del directorio).
validate_relative_path() {
    local label="$1" path="$2" shown="${3:-$2}" char
    case "/$path/" in
        *//*|*/../*|*/./*) die "$label contiene un componente de ruta inválido (vacío, '.' o '..'): '$shown'" ;;
    esac
    for char in '"' '\' $'\n' $'\r' "$IR_SEP"; do
        case "$path" in
            *"$char"*) die "$label contiene un carácter no permitido (comillas, barra invertida o salto de línea)." ;;
        esac
    done
}

validate_absolute_path() {
    local label="$1" path="$2"
    case "$path" in
        /*) ;;
        *) die "$label debe ser una ruta absoluta (recibido: '$path')." ;;
    esac
    validate_relative_path "$label" "${path#/}" "$path"
}

validate_global_options() {
    SRV_CACHE_DIR="${SRV_CACHE_DIR%/}"
    SRV_ZONES_SUBDIR="${SRV_ZONES_SUBDIR%/}"
    validate_absolute_path server.bind_dir "$SRV_BIND_DIR"
    validate_absolute_path server.cache_dir "$SRV_CACHE_DIR"
    case "$SRV_ZONES_SUBDIR" in
        /*) die "server.zones_subdir debe ser una ruta relativa a server.bind_dir (recibido: '$SRV_ZONES_SUBDIR')." ;;
    esac
    validate_relative_path server.zones_subdir "$SRV_ZONES_SUBDIR"
    is_valid_uint "$SRV_DEFAULT_TTL" && [ "$SRV_DEFAULT_TTL" -gt 0 ] || die "server.default_ttl debe ser entero > 0 (recibido: '$SRV_DEFAULT_TTL')."
    SRV_RECURSION="$(normalize_bool "$SRV_RECURSION")" || die "server.recursion debe ser booleano (true/false)."
    SRV_HIDE_VERSION="$(normalize_bool "$SRV_HIDE_VERSION")" || die "server.hide_version debe ser booleano (true/false)."

    case "$SRV_FORWARD_MODE" in
        first|only) ;;
        *) die "server.forward_mode debe ser 'first' o 'only' (recibido: '$SRV_FORWARD_MODE')." ;;
    esac

    case "$SRV_DNSSEC" in
        auto|yes|no) ;;
        *) die "server.dnssec_validation debe ser 'auto', 'yes' o 'no' (recibido: '$SRV_DNSSEC')." ;;
    esac

    case "$SRV_ZONE_TYPE" in
        master|primary) ;;
        *) die "server.zone_type debe ser 'master' o 'primary' (recibido: '$SRV_ZONE_TYPE')." ;;
    esac

    if [ -n "$SRV_RATE_LIMIT" ]; then
        is_valid_uint "$SRV_RATE_LIMIT" && [ "$SRV_RATE_LIMIT" -gt 0 ] || die "server.rate_limit debe ser entero > 0."
    fi

    is_valid_uint "$SOA_REFRESH" || die "soa.refresh debe ser entero."
    is_valid_uint "$SOA_RETRY" || die "soa.retry debe ser entero."
    is_valid_uint "$SOA_EXPIRE" || die "soa.expire debe ser entero."
    is_valid_uint "$SOA_MINIMUM" || die "soa.minimum debe ser entero."

    local list_name entry
    for list_name in listen_on listen_on_v6 allow_query allow_recursion allow_transfer; do
        if [ -f "$WORK_DIR/list_${list_name}" ]; then
            while IFS= read -r entry || [ -n "$entry" ]; do
                [ -n "$entry" ] || continue
                is_valid_acl_entry "$entry" || die "Entrada inválida en server.${list_name}: '$entry'"
            done <"$WORK_DIR/list_${list_name}"
        fi
    done

    if [ -f "$WORK_DIR/list_forwarders" ]; then
        while IFS= read -r entry || [ -n "$entry" ]; do
            [ -n "$entry" ] || continue
            is_valid_ipv4 "$entry" || is_valid_ipv6 "$entry" || die "Forwarder inválido (debe ser IP): '$entry'"
        done <"$WORK_DIR/list_forwarders"
    fi

    [ -f "$WORK_DIR/zones.ir" ] || [ -f "$WORK_DIR/revzones.ir" ] || die "La configuración no define ninguna zona en 'zones:' ni 'reverse_zones:'."
}

format_acl_block() {
    local indent="$1"
    shift
    local items="$*"
    local out=""
    local item
    for item in $items; do
        out="${out}${indent}${item};"$'\n'
    done
    printf '%s' "$out"
}

generate_named_conf_options() {
    local target="$1"
    local listen_on listen_v6 allow_q allow_rec allow_xfer forwarders

    listen_on="$(read_list_or_default listen_on "any")"
    listen_v6="$(read_list_or_default listen_on_v6 "none")"
    allow_q="$(read_list_or_default allow_query "localhost")"
    allow_rec="$(read_list_or_default allow_recursion "localhost")"
    allow_xfer="$(read_list_or_default allow_transfer "none")"
    forwarders="$(read_list_or_default forwarders)"

    local rec_str="yes"
    [ "$SRV_RECURSION" = "false" ] && rec_str="no"

    {
        printf '// Generado automáticamente por bind9-gen.sh v%s - No editar manualmente\n' "$VERSION"
        printf 'options {\n'
        printf '    directory "%s";\n\n' "$SRV_CACHE_DIR"

        printf '    listen-on port 53 {\n'
        # shellcheck disable=SC2086
        format_acl_block "        " $listen_on
        printf '    };\n\n'

        printf '    listen-on-v6 {\n'
        # shellcheck disable=SC2086
        format_acl_block "        " $listen_v6
        printf '    };\n\n'

        printf '    recursion %s;\n' "$rec_str"
        printf '    allow-query {\n'
        # shellcheck disable=SC2086
        format_acl_block "        " $allow_q
        printf '    };\n'

        if [ "$rec_str" = "yes" ]; then
            printf '    allow-recursion {\n'
            # shellcheck disable=SC2086
            format_acl_block "        " $allow_rec
            printf '    };\n'
        fi

        printf '    allow-transfer {\n'
        # shellcheck disable=SC2086
        format_acl_block "        " $allow_xfer
        printf '    };\n\n'

        if [ -n "$forwarders" ]; then
            printf '    forwarders {\n'
            # shellcheck disable=SC2086
            format_acl_block "        " $forwarders
            printf '    };\n'
            printf '    forward %s;\n\n' "$SRV_FORWARD_MODE"
        fi

        printf '    dnssec-validation %s;\n' "$SRV_DNSSEC"
        printf '    auth-nxdomain no;\n'
        printf '    minimal-responses yes;\n'
        if [ "$SRV_HIDE_VERSION" = "true" ]; then
            printf '    version "not disclosed";\n'
        fi
        if [ -n "$SRV_RATE_LIMIT" ]; then
            printf '\n    rate-limit {\n'
            printf '        responses-per-second %s;\n' "$SRV_RATE_LIMIT"
            printf '    };\n'
        fi
        printf '};\n'
    } >"$target"
}

generate_named_conf() {
    local target="$1"
    {
        printf '// Generado automáticamente por bind9-gen.sh v%s - No editar manualmente\n' "$VERSION"
        printf 'include "%s/named.conf.options";\n' "$SRV_BIND_DIR"
        printf 'include "%s/named.conf.local";\n' "$SRV_BIND_DIR"
    } >"$target"
}

register_auto_ptr() {
    local ip="$1"
    local fqdn="$2"
    local is_apex="$3"
    local rev_zone=""

    if [ -f "$WORK_DIR/explicit_rev_zones.txt" ]; then
        local candidate
        while IFS= read -r candidate || [ -n "$candidate" ]; do
            [ -n "$candidate" ] || continue
            if ip_to_ptr_host_for_rev_zone "$ip" "$candidate" >/dev/null 2>&1; then
                rev_zone="$candidate"
                break
            fi
        done <"$WORK_DIR/explicit_rev_zones.txt"
    fi

    if [ -z "$rev_zone" ]; then
        rev_zone="$(subnet_to_rev_zone "${ip%.*}.0/24")"
    fi

    printf '%s%s%s%s%s%s%s\n' "$rev_zone" "$IR_SEP" "$ip" "$IR_SEP" "$fqdn" "$IR_SEP" "$is_apex" >>"$WORK_DIR/auto_ptrs.ir"
}

process_forward_zones() {
    local stage_bind="$1"
    local zones_dir="$stage_bind/$SRV_ZONES_SUBDIR"
    local local_conf="$stage_bind/named.conf.local"

    [ -f "$WORK_DIR/zones.ir" ] || return 0

    local primary_domain=""
    local seen_domains=""

    local _ z_idx domain z_ttl auto_ptr
    while IFS="$IR_SEP" read -r _ z_idx domain z_ttl auto_ptr || [ -n "$z_idx" ]; do
        domain="${domain%.}"
        [ -n "$domain" ] || die "Zona #$z_idx sin campo 'domain'."
        is_valid_domain "$domain" || die "Nombre de dominio inválido en zona #$z_idx: '$domain'"

        case " $seen_domains " in
            *" $domain "*) die "Dominio duplicado en configuración: '$domain'" ;;
        esac
        seen_domains="$seen_domains $domain"
        [ -n "$primary_domain" ] || primary_domain="$domain"

        if [ -z "$z_ttl" ]; then
            z_ttl="$SRV_DEFAULT_TTL"
        fi
        is_valid_uint "$z_ttl" && [ "$z_ttl" -gt 0 ] || die "TTL inválido en zona '$domain': '$z_ttl'"

        if [ -z "$auto_ptr" ]; then
            auto_ptr="false"
        else
            auto_ptr="$(normalize_bool "$auto_ptr")" || die "auto_ptr inválido en zona '$domain': '$auto_ptr'"
        fi

        # Recopilar NS de la zona
        local ns_file="$WORK_DIR/z_${z_idx}_ns.ir"
        : >"$ns_file"
        if [ -f "$WORK_DIR/zonens.ir" ]; then
            awk -F'\037' -v idx="$z_idx" -v s="\037" '$2 == idx { print $3 s $4 }' "$WORK_DIR/zonens.ir" >"$ns_file"
        fi
        if [ ! -s "$ns_file" ]; then
            printf '%s.%s.%s\n' "$SRV_HOSTNAME" "$domain" "$IR_SEP" >"$ns_file"
        fi

        local first_ns_fqdn=""
        local ns_lines=""
        local glue_a_lines=""
        local seen_ns=""
        local ns_name ns_ip ns_fqdn
        while IFS="$IR_SEP" read -r ns_name ns_ip || [ -n "$ns_name" ]; do
            [ -n "$ns_name" ] || continue
            is_valid_owner_name "$ns_name" || die "Nombre de servidor NS inválido en '$domain': '$ns_name'"
            ns_fqdn="$(owner_to_fqdn "$ns_name" "$domain")"
            [ -n "$first_ns_fqdn" ] || first_ns_fqdn="$ns_fqdn"

            case " $seen_ns " in
                *" $ns_fqdn "*) die "Servidor NS duplicado en '$domain': '$ns_fqdn'" ;;
            esac
            seen_ns="$seen_ns $ns_fqdn"
            ns_lines="${ns_lines}${ns_lines:+$'\n'}$(printf '@       IN      NS      %s\n' "$ns_fqdn")"

            if [ -n "$ns_ip" ]; then
                is_valid_ipv4 "$ns_ip" || die "IP inválida para NS '$ns_name' en '$domain': '$ns_ip'"
                case "$ns_fqdn" in
                    *."$domain".)
                        local rel_ns="${ns_fqdn%."$domain".}"
                        glue_a_lines="${glue_a_lines}${glue_a_lines:+$'\n'}$(printf '%s%s%s%s%s\n' "$rel_ns" "$IR_SEP" "$ns_ip" "$IR_SEP" "$ns_fqdn")"
                        ;;
                    "$domain".)
                        glue_a_lines="${glue_a_lines}${glue_a_lines:+$'\n'}$(printf '@%s%s%s%s\n' "$IR_SEP" "$ns_ip" "$IR_SEP" "$ns_fqdn")"
                        ;;
                esac
            fi
        done <"$ns_file"

        if [ ! -f "$WORK_DIR/default_ns.txt" ]; then
            printf '%s\n' "$first_ns_fqdn" >"$WORK_DIR/default_ns.txt"
        fi

        local rec_out="$WORK_DIR/z_${z_idx}_records.txt"
        local owners_cname="$WORK_DIR/z_${z_idx}_cname_owners.txt"
        local owners_other="$WORK_DIR/z_${z_idx}_other_owners.txt"
        local explicit_a_ips="$WORK_DIR/z_${z_idx}_a_owners.txt"
        : >"$rec_out"
        : >"$owners_cname"
        : >"$owners_other"
        : >"$explicit_a_ips"

        if [ -f "$WORK_DIR/zonerec.ir" ]; then
            local r_z r_name r_type r_val r_prio r_weight r_port r_ttl r_ptr
            while IFS="$IR_SEP" read -r _ r_z r_name r_type r_val r_prio r_weight r_port r_ttl r_ptr || [ -n "$r_z" ]; do
                [ "$r_z" = "$z_idx" ] || continue
                [ -n "$r_name" ] || die "Registro sin 'name' en zona '$domain'."
                [ -n "$r_type" ] || die "Registro '$r_name' sin 'type' en zona '$domain'."
                [ -n "$r_val" ] || die "Registro '$r_name' ($r_type) sin 'value' en zona '$domain'."

                is_valid_owner_name "$r_name" || die "Nombre de registro inválido en '$domain': '$r_name'"
                local norm_owner
                norm_owner="$(normalize_owner_in_zone "$r_name" "$domain")"
                local r_type_up
                r_type_up="$(to_upper "$r_type")"

                local ttl_col=""
                if [ -n "$r_ttl" ]; then
                    is_valid_uint "$r_ttl" && [ "$r_ttl" -gt 0 ] || die "TTL inválido en registro '$r_name' de '$domain': '$r_ttl'"
                    ttl_col="$r_ttl"
                fi

                local rec_ptr="true"
                if [ -n "$r_ptr" ]; then
                    rec_ptr="$(normalize_bool "$r_ptr")" || die "Campo ptr inválido en registro '$r_name' de '$domain': '$r_ptr'"
                fi

                if [ "$r_type_up" = "CNAME" ]; then
                    [ "$norm_owner" != "@" ] || die "No se permite un registro CNAME en la raíz '@' de '$domain' (viola RFC 1034)."
                    if grep -Fxq "$norm_owner" "$owners_cname"; then
                        die "Múltiples registros CNAME para '$norm_owner' en '$domain'."
                    fi
                    if grep -Fxq "$norm_owner" "$owners_other"; then
                        die "Conflicto DNS en '$domain': '$norm_owner' tiene un CNAME y otros registros simultáneamente."
                    fi
                    printf '%s\n' "$norm_owner" >>"$owners_cname"
                else
                    if grep -Fxq "$norm_owner" "$owners_cname"; then
                        die "Conflicto DNS en '$domain': '$norm_owner' ya tiene un registro CNAME."
                    fi
                    printf '%s\n' "$norm_owner" >>"$owners_other"
                fi

                local rdata=""
                case "$r_type_up" in
                    A)
                        is_valid_ipv4 "$r_val" || die "IPv4 inválida en registro '$r_name' de '$domain': '$r_val'"
                        rdata="$r_val"
                        printf '%s|%s\n' "$norm_owner" "$r_val" >>"$explicit_a_ips"
                        if [ "$auto_ptr" = "true" ] && [ "$rec_ptr" = "true" ]; then
                            local is_apex="0"
                            [ "$norm_owner" = "@" ] && is_apex="1"
                            register_auto_ptr "$r_val" "$(owner_to_fqdn "$r_name" "$domain")" "$is_apex"
                        fi
                        ;;
                    AAAA)
                        is_valid_ipv6 "$r_val" || die "IPv6 inválida en registro '$r_name' de '$domain': '$r_val'"
                        rdata="$r_val"
                        ;;
                    CNAME|NS|PTR)
                        is_valid_owner_name "$r_val" || [ "$r_val" = "@" ] || die "Destino inválido para $r_type_up '$r_name' en '$domain': '$r_val'"
                        rdata="$(normalize_fqdn_target "$r_val" "$domain")"
                        ;;
                    MX)
                        [ -n "$r_prio" ] || r_prio="10"
                        is_valid_uint "$r_prio" && [ "$r_prio" -le 65535 ] || die "Prioridad MX inválida en '$r_name' de '$domain': '$r_prio'"
                        is_valid_owner_name "$r_val" || die "Destino MX inválido en '$r_name' de '$domain': '$r_val'"
                        rdata="$(printf '%s %s' "$r_prio" "$(normalize_fqdn_target "$r_val" "$domain")")"
                        ;;
                    SRV)
                        [ -n "$r_prio" ] || r_prio="10"
                        [ -n "$r_weight" ] || r_weight="0"
                        [ -n "$r_port" ] || die "Registro SRV '$r_name' en '$domain' requiere campo 'port'."
                        is_valid_uint "$r_prio" && [ "$r_prio" -le 65535 ] || die "Prioridad SRV inválida: '$r_prio'"
                        is_valid_uint "$r_weight" && [ "$r_weight" -le 65535 ] || die "Peso SRV inválido: '$r_weight'"
                        is_valid_uint "$r_port" && [ "$r_port" -le 65535 ] || die "Puerto SRV inválido: '$r_port'"
                        is_valid_owner_name "$r_val" || die "Destino SRV inválido: '$r_val'"
                        rdata="$(printf '%s %s %s %s' "$r_prio" "$r_weight" "$r_port" "$(normalize_fqdn_target "$r_val" "$domain")")"
                        ;;
                    TXT)
                        rdata="$(format_txt_rdata "$r_val")"
                        ;;
                    *)
                        die "Tipo de registro DNS no soportado en '$domain': '$r_type'"
                        ;;
                esac

                if [ -n "$ttl_col" ]; then
                    printf '%-23s %-7s IN      %-7s %s\n' "$norm_owner" "$ttl_col" "$r_type_up" "$rdata" >>"$rec_out"
                else
                    printf '%-23s IN      %-7s %s\n' "$norm_owner" "$r_type_up" "$rdata" >>"$rec_out"
                fi
            done <"$WORK_DIR/zonerec.ir"
        fi

        local glue_out=""
        if [ -n "$glue_a_lines" ]; then
            local g_owner g_ip g_fqdn
            while IFS="$IR_SEP" read -r g_owner g_ip g_fqdn; do
                [ -n "$g_owner" ] || continue
                if ! grep -Fxq "${g_owner}|${g_ip}" "$explicit_a_ips"; then
                    if grep -Fxq "$g_owner" "$owners_cname"; then
                        die "Conflicto DNS en '$domain': el NS '$g_owner' coincide con un CNAME."
                    fi
                    glue_out="${glue_out}${glue_out:+$'\n'}$(printf '%-23s IN      %-7s %s\n' "$g_owner" "A" "$g_ip")"
                fi
                if [ "$auto_ptr" = "true" ]; then
                    register_auto_ptr "$g_ip" "$g_fqdn" "0"
                fi
            done <<EOF
$glue_a_lines
EOF
        fi

        local live_zone_file="$SRV_BIND_DIR/$SRV_ZONES_SUBDIR/db.$domain"
        local serial
        serial="$(compute_serial "$SOA_SERIAL" "$live_zone_file")"
        local soa_email
        soa_email="$(format_soa_email "$SOA_EMAIL" "$domain")"

        local zone_file="$zones_dir/db.$domain"
        {
            printf '; Generado automáticamente por bind9-gen.sh v%s - No editar manualmente\n' "$VERSION"
            printf '$TTL %s\n' "$z_ttl"
            printf '@       IN      SOA     %s %s (\n' "$first_ns_fqdn" "$soa_email"
            printf '                        %-12s ; Serial\n' "$serial"
            printf '                        %-12s ; Refresh\n' "$SOA_REFRESH"
            printf '                        %-12s ; Retry\n' "$SOA_RETRY"
            printf '                        %-12s ; Expire\n' "$SOA_EXPIRE"
            printf '                        %-12s ) ; Negative Cache TTL\n' "$SOA_MINIMUM"
            printf ';\n; Servidores de nombres (NS)\n'
            printf '%s\n' "$ns_lines" | sed '/^$/d'
            if [ -n "$glue_out" ]; then
                printf ';\n; Registros Glue / NS\n'
                printf '%s\n' "$glue_out" | sed '/^$/d'
            fi
            if [ -s "$rec_out" ]; then
                printf ';\n; Registros de zona\n'
                cat "$rec_out"
            fi
        } >"$zone_file"
        finalize_zone_serial "$zone_file" "$live_zone_file"

        {
            printf 'zone "%s" {\n' "$domain"
            printf '    type %s;\n' "$SRV_ZONE_TYPE"
            printf '    file "%s/%s/db.%s";\n' "$SRV_BIND_DIR" "$SRV_ZONES_SUBDIR" "$domain"
            printf '    allow-update { none; };\n'
            printf '};\n\n'
        } >>"$local_conf"

        printf '%s%s%s\n' "$domain" "$IR_SEP" "$zone_file" >>"$WORK_DIR/generated_zones.ir"
    done <"$WORK_DIR/zones.ir"

    if [ -n "$primary_domain" ]; then
        printf '%s\n' "$primary_domain" >"$WORK_DIR/primary_domain.txt"
    fi
}

collect_explicit_reverse_zones() {
    : >"$WORK_DIR/explicit_rev_zones.txt"
    [ -f "$WORK_DIR/revzones.ir" ] || return 0
    local _ rz_idx subnet rz_ttl
    while IFS="$IR_SEP" read -r _ rz_idx subnet rz_ttl || [ -n "$rz_idx" ]; do
        [ -n "$subnet" ] || die "Zona inversa #$rz_idx sin 'subnet'."
        local rev_name
        rev_name="$(subnet_to_rev_zone "$subnet")"
        if grep -Fxq "$rev_name" "$WORK_DIR/explicit_rev_zones.txt"; then
            die "Zona inversa duplicada para subred '$subnet' ($rev_name)."
        fi
        printf '%s\n' "$rev_name" >>"$WORK_DIR/explicit_rev_zones.txt"
    done <"$WORK_DIR/revzones.ir"
}

process_reverse_zones() {
    local stage_bind="$1"
    local zones_dir="$stage_bind/$SRV_ZONES_SUBDIR"
    local local_conf="$stage_bind/named.conf.local"

    local all_rev_zones="$WORK_DIR/all_rev_zones.txt"
    : >"$all_rev_zones"

    if [ -f "$WORK_DIR/explicit_rev_zones.txt" ]; then
        cat "$WORK_DIR/explicit_rev_zones.txt" >>"$all_rev_zones"
    fi
    if [ -f "$WORK_DIR/auto_ptrs.ir" ]; then
        awk -F'\037' '{ print $1 }' "$WORK_DIR/auto_ptrs.ir" >>"$all_rev_zones"
    fi

    [ -s "$all_rev_zones" ] || return 0

    local unique_rev_zones
    unique_rev_zones="$(awk '!seen[$0]++' "$all_rev_zones")"

    local primary_domain=""
    [ -f "$WORK_DIR/primary_domain.txt" ] && primary_domain="$(cat "$WORK_DIR/primary_domain.txt")"
    local fallback_ns=""
    if [ -f "$WORK_DIR/default_ns.txt" ]; then
        fallback_ns="$(cat "$WORK_DIR/default_ns.txt")"
    elif [ -n "$primary_domain" ]; then
        fallback_ns="${SRV_HOSTNAME}.${primary_domain}."
    fi

    local rev_zone
    while IFS= read -r rev_zone || [ -n "$rev_zone" ]; do
        [ -n "$rev_zone" ] || continue

        local rz_idx="" rz_ttl="$SRV_DEFAULT_TTL"
        if [ -f "$WORK_DIR/revzones.ir" ]; then
            local _ idx subnet ttl
            while IFS="$IR_SEP" read -r _ idx subnet ttl || [ -n "$idx" ]; do
                if [ "$(subnet_to_rev_zone "$subnet")" = "$rev_zone" ]; then
                    rz_idx="$idx"
                    [ -n "$ttl" ] && rz_ttl="$ttl"
                    break
                fi
            done <"$WORK_DIR/revzones.ir"
        fi
        is_valid_uint "$rz_ttl" && [ "$rz_ttl" -gt 0 ] || die "TTL inválido en zona inversa '$rev_zone': '$rz_ttl'"

        local rev_ns_list=""
        local first_ns=""
        if [ -n "$rz_idx" ] && [ -f "$WORK_DIR/revns.ir" ]; then
            local _ idx ns_raw
            while IFS="$IR_SEP" read -r _ idx ns_raw || [ -n "$idx" ]; do
                [ "$idx" = "$rz_idx" ] || continue
                is_valid_owner_name "$ns_raw" || die "NS inválido en zona inversa '$rev_zone': '$ns_raw'"
                local fqdn_ns
                fqdn_ns="$(normalize_fqdn_target "$ns_raw" "$primary_domain")"
                [ -n "$first_ns" ] || first_ns="$fqdn_ns"
                rev_ns_list="${rev_ns_list}${rev_ns_list:+$'\n'}$(printf '@       IN      NS      %s\n' "$fqdn_ns")"
            done <"$WORK_DIR/revns.ir"
        fi
        if [ -z "$rev_ns_list" ]; then
            [ -n "$fallback_ns" ] || die "Zona inversa '$rev_zone' requiere al menos un servidor 'ns'."
            first_ns="$fallback_ns"
            rev_ns_list="$(printf '@       IN      NS      %s\n' "$fallback_ns")"
        fi

        local ptr_entries="$WORK_DIR/rev_${rev_zone}_ptrs.ir"
        : >"$ptr_entries"

        if [ -n "$rz_idx" ] && [ -f "$WORK_DIR/revrec.ir" ]; then
            local _ idx ip val r_ttl
            while IFS="$IR_SEP" read -r _ idx ip val r_ttl || [ -n "$idx" ]; do
                [ "$idx" = "$rz_idx" ] || continue
                is_valid_ipv4 "$ip" || die "IPv4 inválida en zona inversa '$rev_zone': '$ip'"
                local host_part
                host_part="$(ip_to_ptr_host_for_rev_zone "$ip" "$rev_zone")" || die "La IP '$ip' no pertenece a la zona inversa '$rev_zone'."
                [ -n "$val" ] || die "Registro PTR sin 'value' para IP '$ip' en '$rev_zone'."
                is_valid_owner_name "$val" || die "Destino PTR inválido en '$rev_zone': '$val'"
                local fqdn_val
                if [ -n "$primary_domain" ]; then
                    fqdn_val="$(owner_to_fqdn "$val" "$primary_domain")"
                else
                    fqdn_val="$(normalize_fqdn_target "$val")"
                    case "$fqdn_val" in
                        *.) ;;
                        *) die "El destino PTR '$val' debe ser FQDN al no haber dominio principal." ;;
                    esac
                fi
                if [ -n "$r_ttl" ]; then
                    is_valid_uint "$r_ttl" && [ "$r_ttl" -gt 0 ] || die "TTL inválido en PTR '$ip': '$r_ttl'"
                fi
                printf '%s%s%s%s%s%s%s\n' "$ip" "$IR_SEP" "$host_part" "$IR_SEP" "$fqdn_val" "$IR_SEP" "$r_ttl" >>"$ptr_entries"
            done <"$WORK_DIR/revrec.ir"
        fi

        if [ -f "$WORK_DIR/auto_ptrs.ir" ]; then
            local filtered_auto="$WORK_DIR/auto_${rev_zone}.ir"
            awk -F'\037' -v rz="$rev_zone" -v s="\037" '
                $1 == rz {
                    if ($4 == "0") has_named[$2] = 1
                    rows[++n] = $0
                }
                END {
                    for (i = 1; i <= n; i++) {
                        split(rows[i], f, "\037")
                        if (f[4] == "1" && has_named[f[2]]) continue
                        key = f[2] "|" f[3]
                        if (!seen[key]++) print f[2] s f[3]
                    }
                }
            ' "$WORK_DIR/auto_ptrs.ir" >"$filtered_auto"

            local ip fqdn_val
            while IFS="$IR_SEP" read -r ip fqdn_val || [ -n "$ip" ]; do
                [ -n "$ip" ] || continue
                local host_part
                host_part="$(ip_to_ptr_host_for_rev_zone "$ip" "$rev_zone")" || continue
                if ! grep -Fq "${ip}${IR_SEP}${host_part}${IR_SEP}${fqdn_val}${IR_SEP}" "$ptr_entries"; then
                    printf '%s%s%s%s%s%s\n' "$ip" "$IR_SEP" "$host_part" "$IR_SEP" "$fqdn_val" "$IR_SEP" >>"$ptr_entries"
                fi
            done <"$filtered_auto"
        fi

        local live_rev_file="$SRV_BIND_DIR/$SRV_ZONES_SUBDIR/db.$rev_zone"
        local serial
        serial="$(compute_serial "$SOA_SERIAL" "$live_rev_file")"
        local soa_domain="${primary_domain:-${first_ns%.}}"
        local soa_email
        soa_email="$(format_soa_email "$SOA_EMAIL" "$soa_domain")"

        local rev_file="$zones_dir/db.$rev_zone"
        {
            printf '; Generado automáticamente por bind9-gen.sh v%s - No editar manualmente\n' "$VERSION"
            printf '$TTL %s\n' "$rz_ttl"
            printf '@       IN      SOA     %s %s (\n' "$first_ns" "$soa_email"
            printf '                        %-12s ; Serial\n' "$serial"
            printf '                        %-12s ; Refresh\n' "$SOA_REFRESH"
            printf '                        %-12s ; Retry\n' "$SOA_RETRY"
            printf '                        %-12s ; Expire\n' "$SOA_EXPIRE"
            printf '                        %-12s ) ; Negative Cache TTL\n' "$SOA_MINIMUM"
            printf ';\n; Servidores de nombres (NS)\n'
            printf '%s\n' "$rev_ns_list" | sed '/^$/d'
            if [ -s "$ptr_entries" ]; then
                printf ';\n; Registros PTR\n'
                awk -F'\037' '{
                    if ($4 != "") {
                        printf("%-15s %-7s IN      PTR     %s\n", $2, $4, $3)
                    } else {
                        printf("%-15s IN      PTR     %s\n", $2, $3)
                    }
                }' "$ptr_entries"
            fi
        } >"$rev_file"
        finalize_zone_serial "$rev_file" "$live_rev_file"

        {
            printf 'zone "%s" {\n' "$rev_zone"
            printf '    type %s;\n' "$SRV_ZONE_TYPE"
            printf '    file "%s/%s/db.%s";\n' "$SRV_BIND_DIR" "$SRV_ZONES_SUBDIR" "$rev_zone"
            printf '    allow-update { none; };\n'
            printf '};\n\n'
        } >>"$local_conf"

        printf '%s%s%s\n' "$rev_zone" "$IR_SEP" "$rev_file" >>"$WORK_DIR/generated_zones.ir"
    done <<EOF
$unique_rev_zones
EOF
}

generate_all() {
    local stage_bind="$1"
    mkdir -p "$stage_bind/$SRV_ZONES_SUBDIR"

    printf '// Generado automáticamente por bind9-gen.sh v%s - No editar manualmente\n\n' "$VERSION" >"$stage_bind/named.conf.local"
    : >"$WORK_DIR/generated_zones.ir"
    : >"$WORK_DIR/auto_ptrs.ir"

    generate_named_conf "$stage_bind/named.conf"
    generate_named_conf_options "$stage_bind/named.conf.options"
    collect_explicit_reverse_zones
    process_forward_zones "$stage_bind"
    process_reverse_zones "$stage_bind"
}

# ------------------------------------------------------------------------------
# Validación con named-checkconf y named-checkzone
# ------------------------------------------------------------------------------
validate_with_bind() {
    local stage_bind="$1"
    local require_tools="$2"

    local has_checkconf=0 has_checkzone=0
    command -v named-checkconf >/dev/null 2>&1 && has_checkconf=1
    command -v named-checkzone >/dev/null 2>&1 && has_checkzone=1

    if [ "$has_checkconf" -eq 0 ] || [ "$has_checkzone" -eq 0 ]; then
        if [ "$require_tools" -eq 1 ]; then
            die "No se encontraron 'named-checkconf' y/o 'named-checkzone' (instala bind9-utils / bind9). Son obligatorios antes de aplicar cambios."
        fi
        if [ "$SKIP_BIND_CHECK" -eq 1 ]; then
            log_warn "named-checkconf/named-checkzone no encontrados; validación BIND9 omitida (--skip-bind-check)."
            return 0
        fi
        log_warn "named-checkconf/named-checkzone no están instalados en este equipo. Se generó la configuración sin verificación de BIND9."
        return 0
    fi

    local chroot_dir="$WORK_DIR/bind_chroot"
    local rel_bind="${SRV_BIND_DIR#/}"
    local rel_cache="${SRV_CACHE_DIR#/}"
    mkdir -p "$chroot_dir/$rel_bind" "$chroot_dir/$rel_cache"
    cp -R "$stage_bind"/. "$chroot_dir/$rel_bind/"

    log_info "Validando configuración global con named-checkconf -z..."
    local check_out
    if ! check_out="$(named-checkconf -z -t "$chroot_dir" "$SRV_BIND_DIR/named.conf" 2>&1)"; then
        # Sin root no se puede hacer chroot (-t): validar una copia con rutas reescritas
        if ! is_root && printf '%s\n' "$check_out" | awk '/chroot/ { f = 1 } END { exit !f }'; then
            local nr_dir="$WORK_DIR/bind_nonroot" nr_f
            mkdir -p "$nr_dir"
            cp -R "$stage_bind"/. "$nr_dir/"
            for nr_f in "$nr_dir/named.conf" "$nr_dir/named.conf.local"; do
                sed "s#\"$SRV_BIND_DIR/#\"$nr_dir/#g" "$nr_f" >"$nr_f.tmp" && mv "$nr_f.tmp" "$nr_f"
            done
            log_info "Sin permisos de root para chroot: validando con named-checkconf sobre una copia temporal..."
            if ! check_out="$(named-checkconf "$nr_dir/named.conf" 2>&1)"; then
                printf '%s\n' "$check_out" >&2
                die "Error de validación en named-checkconf."
            fi
        else
            printf '%s\n' "$check_out" >&2
            die "Error de validación en named-checkconf."
        fi
    fi
    log_debug "$check_out"
    log_ok "named-checkconf superado correctamente."

    if [ -s "$WORK_DIR/generated_zones.ir" ]; then
        local z_name z_file z_out
        while IFS="$IR_SEP" read -r z_name z_file || [ -n "$z_name" ]; do
            log_info "Validando zona '$z_name' con named-checkzone..."
            if ! z_out="$(named-checkzone "$z_name" "$z_file" 2>&1)"; then
                printf '%s\n' "$z_out" >&2
                die "Error en named-checkzone para la zona '$z_name'."
            fi
            log_debug "$z_out"
        done <"$WORK_DIR/generated_zones.ir"
        log_ok "Todas las zonas validadas con named-checkzone."
    fi
}

# ------------------------------------------------------------------------------
# Diff y Despliegue seguro (--apply) para VMs en producción
# ------------------------------------------------------------------------------
show_diff() {
    local stage_bind="$1"
    local target_bind="$SRV_BIND_DIR"
    local has_diff=0

    if [ ! -d "$target_bind" ]; then
        log_warn "El directorio '$target_bind' no existe todavía en el sistema."
        return 0
    fi

    local f rel sys_f
    for f in "$stage_bind/named.conf.options" "$stage_bind/named.conf.local" "$stage_bind/$SRV_ZONES_SUBDIR"/db.*; do
        [ -e "$f" ] || continue
        rel="${f#"$stage_bind"/}"
        sys_f="$target_bind/$rel"
        if [ ! -f "$sys_f" ]; then
            printf '%s[NUEVO]%s %s\n' "$C_GREEN" "$C_RESET" "$sys_f"
            has_diff=1
        elif ! cmp -s "$f" "$sys_f"; then
            diff -u "$sys_f" "$f" || true
            has_diff=1
        fi
    done

    if [ "$has_diff" -eq 0 ]; then
        log_ok "Sin cambios respecto a $target_bind."
    fi
}

detect_bind_service() {
    if [ "$SRV_SERVICE_NAME" != "auto" ]; then
        printf '%s' "$SRV_SERVICE_NAME"
        return 0
    fi
    if command -v systemctl >/dev/null 2>&1; then
        # awk lee toda la salida: con pipefail, 'grep -q' podía dar falsos negativos (SIGPIPE)
        local units
        units="$(systemctl list-unit-files 2>/dev/null || true)"
        if printf '%s\n' "$units" | awk '$1 == "named.service" { f = 1 } END { exit !f }'; then
            printf 'named'
            return 0
        fi
        if printf '%s\n' "$units" | awk '$1 == "bind9.service" { f = 1 } END { exit !f }'; then
            printf 'bind9'
            return 0
        fi
    fi
    if [ -x /etc/init.d/named ]; then
        printf 'named'
    else
        printf 'bind9'
    fi
}

reload_bind_service() {
    local svc="$1"
    if command -v rndc >/dev/null 2>&1 && rndc status >/dev/null 2>&1; then
        rndc reload
        return $?
    fi
    if command -v systemctl >/dev/null 2>&1; then
        systemctl reload "$svc" 2>/dev/null || systemctl restart "$svc"
        return $?
    fi
    if command -v service >/dev/null 2>&1; then
        service "$svc" reload 2>/dev/null || service "$svc" restart
        return $?
    fi
    die "No se encontró rndc, systemctl ni service para recargar '$svc'."
}

apply_to_system() {
    local stage_bind="$1"
    local target_bind="$SRV_BIND_DIR"

    if [ "$(id -u)" -ne 0 ] && [ ! -w "$target_bind" ] && [ ! -w "$(dirname "$target_bind")" ]; then
        die "El modo --apply requiere permisos de root (sudo) para escribir en '$target_bind'."
    fi

    validate_with_bind "$stage_bind" 1

    local backup_dir=""
    if [ "$NO_BACKUP" -eq 0 ] && [ -d "$target_bind" ]; then
        local ts
        ts="$(date +%Y%m%d-%H%M%S)"
        backup_dir="/var/backups/bind9-$ts"
        mkdir -p "$backup_dir"
        cp -a "$target_bind"/. "$backup_dir/"
        log_info "Backup guardado en $backup_dir"
    fi

    local bind_group=""
    if grep -q '^bind:' /etc/group 2>/dev/null; then
        bind_group="bind"
    elif grep -q '^named:' /etc/group 2>/dev/null; then
        bind_group="named"
    fi

    mkdir -p "$target_bind/$SRV_ZONES_SUBDIR"

    # Limpiar zonas obsoletas previamente gestionadas por bind9-gen.sh
    local old_z base_z
    for old_z in "$target_bind/$SRV_ZONES_SUBDIR"/db.*; do
        [ -f "$old_z" ] || continue
        base_z="$(basename "$old_z")"
        if [ ! -f "$stage_bind/$SRV_ZONES_SUBDIR/$base_z" ] && grep -q 'Generado automáticamente por bind9-gen.sh' "$old_z" 2>/dev/null; then
            rm -f "$old_z"
            log_info "Zona obsoleta eliminada: $old_z"
        fi
    done

    cp "$stage_bind/named.conf.options" "$target_bind/named.conf.options"
    cp "$stage_bind/named.conf.local" "$target_bind/named.conf.local"
    cp "$stage_bind/$SRV_ZONES_SUBDIR"/db.* "$target_bind/$SRV_ZONES_SUBDIR/"

    if [ "$OVERWRITE_MAIN_CONF" -eq 1 ] || [ ! -f "$target_bind/named.conf" ]; then
        cp "$stage_bind/named.conf" "$target_bind/named.conf"
    else
        if ! grep -q 'named\.conf\.options' "$target_bind/named.conf"; then
            log_warn "$target_bind/named.conf no incluye named.conf.options; revísalo o usa --overwrite-main-conf."
        fi
        if ! grep -q 'named\.conf\.local' "$target_bind/named.conf"; then
            log_warn "$target_bind/named.conf no incluye named.conf.local; revísalo o usa --overwrite-main-conf."
        fi
    fi

    chmod 755 "$target_bind" "$target_bind/$SRV_ZONES_SUBDIR"
    chmod 644 "$target_bind/named.conf.options" "$target_bind/named.conf.local" "$target_bind/$SRV_ZONES_SUBDIR"/db.*
    [ -f "$target_bind/named.conf" ] && chmod 644 "$target_bind/named.conf"
    if [ -n "$bind_group" ] && [ "$(id -u)" -eq 0 ]; then
        chown -R "root:$bind_group" "$target_bind/$SRV_ZONES_SUBDIR"
        chgrp "$bind_group" "$target_bind/named.conf.options" "$target_bind/named.conf.local"
    fi
    # RHEL/Rocky con SELinux: restaurar contextos de los archivos copiados
    if command -v restorecon >/dev/null 2>&1; then
        restorecon -R "$target_bind" >/dev/null 2>&1 || true
    fi

    local svc
    svc="$(detect_bind_service)"
    log_info "Verificando configuración activa en $target_bind/named.conf..."
    if ! named-checkconf -z "$target_bind/named.conf"; then
        if [ -n "$backup_dir" ] && [ -d "$backup_dir" ]; then
            log_warn "Fallo post-despliegue; restaurando backup desde $backup_dir..."
            rm -rf "${target_bind:?}/"*
            cp -a "$backup_dir"/. "$target_bind/"
        fi
        die "Error en named-checkconf tras copiar archivos; cambios revertidos."
    fi

    log_info "Recargando servicio DNS ($svc)..."
    if ! reload_bind_service "$svc"; then
        if [ -n "$backup_dir" ] && [ -d "$backup_dir" ]; then
            log_warn "Fallo al recargar '$svc'; restaurando backup desde $backup_dir..."
            rm -rf "${target_bind:?}/"*
            cp -a "$backup_dir"/. "$target_bind/"
            reload_bind_service "$svc" || true
        fi
        die "No se pudo recargar el servicio '$svc'."
    fi

    log_ok "Configuración BIND9 aplicada y servicio '$svc' recargado correctamente."
}

# ------------------------------------------------------------------------------
# Serialización de IR a YAML / JSON y Modo Interactivo
# ------------------------------------------------------------------------------
parse_config_to_ir() {
    local cfg="$1"
    local ir_out="$2"
    case "$(to_lower "$cfg")" in
        *.json)
            parse_json_to_ir "$cfg" "$ir_out"
            ;;
        *)
            parse_yaml_to_ir "$cfg" "$ir_out"
            ;;
    esac
}

write_ir_to_yaml() {
    local ir_file="$1"
    local out_yaml="$2"
    local parent
    parent="$(dirname "$out_yaml")"
    [ "$parent" = "." ] || mkdir -p "$parent"

    awk -F'\037' '
    function yaml_val(v) {
        if (v == "" || v ~ /^[0-9]+$/ || v == "true" || v == "false") return v
        if (v ~ /["\047:#{}\[\],&*!|>%@` ]/ || v ~ /^-/ || v ~ /^\?/) {
            gsub(/\\/, "\\\\", v)
            gsub(/"/, "\\\"", v)
            return "\"" v "\""
        }
        return v
    }

    {
        tag = $1
        if (tag == "OPT") {
            if ($2 ~ /^server\./) {
                k = substr($2, 8)
                srv_order[++n_srv] = k
                srv_val[k] = $3
            } else if ($2 ~ /^soa\./) {
                k = substr($2, 5)
                soa_order[++n_soa] = k
                soa_val[k] = $3
            }
        } else if (tag == "OPTLIST") {
            if ($2 ~ /^server\./) {
                k = substr($2, 8)
                if (!(k in srv_list_seen)) {
                    srv_list_seen[k] = 1
                    srv_list_order[++n_srv_list] = k
                }
                srv_list[k, ++srv_list_cnt[k]] = $3
            }
        } else if (tag == "ZONE") {
            idx = $2
            z_ids[++n_z] = idx
            z_dom[idx] = $3
            z_ttl[idx] = $4
            z_ptr[idx] = $5
        } else if (tag == "ZONENS") {
            idx = $2
            z_ns_cnt[idx]++
            z_ns_name[idx, z_ns_cnt[idx]] = $3
            z_ns_ip[idx, z_ns_cnt[idx]] = $4
        } else if (tag == "ZONEREC") {
            idx = $2
            z_rec_cnt[idx]++
            r = z_rec_cnt[idx]
            zr_name[idx, r] = $3
            zr_type[idx, r] = $4
            zr_val[idx, r] = $5
            zr_prio[idx, r] = $6
            zr_weight[idx, r] = $7
            zr_port[idx, r] = $8
            zr_ttl[idx, r] = $9
            zr_ptr[idx, r] = $10
        } else if (tag == "REVZONE") {
            idx = $2
            rz_ids[++n_rz] = idx
            rz_sub[idx] = $3
            rz_ttl[idx] = $4
        } else if (tag == "REVNS") {
            idx = $2
            rz_ns_cnt[idx]++
            rz_ns_name[idx, rz_ns_cnt[idx]] = $3
        } else if (tag == "REVREC") {
            idx = $2
            rz_rec_cnt[idx]++
            r = rz_rec_cnt[idx]
            rr_ip[idx, r] = $3
            rr_val[idx, r] = $4
            rr_ttl[idx, r] = $5
        }
    }

    END {
        print "# Generado/actualizado por bind9-gen.sh"
        if (n_srv > 0 || n_srv_list > 0) {
            print "server:"
            delete printed_srv
            for (i = 1; i <= n_srv; i++) {
                k = srv_order[i]
                if (!printed_srv[k]++) {
                    printf("  %s: %s\n", k, yaml_val(srv_val[k]))
                }
            }
            for (i = 1; i <= n_srv_list; i++) {
                k = srv_list_order[i]
                printf("  %s:\n", k)
                for (j = 1; j <= srv_list_cnt[k]; j++) {
                    printf("    - %s\n", yaml_val(srv_list[k, j]))
                }
            }
        }
        if (n_soa > 0) {
            print ""
            print "soa:"
            delete printed_soa
            for (i = 1; i <= n_soa; i++) {
                k = soa_order[i]
                if (!printed_soa[k]++) {
                    printf("  %s: %s\n", k, yaml_val(soa_val[k]))
                }
            }
        }
        if (n_z > 0) {
            print ""
            print "zones:"
            for (zi = 1; zi <= n_z; zi++) {
                idx = z_ids[zi]
                printf("  - domain: %s\n", yaml_val(z_dom[idx]))
                if (z_ttl[idx] != "") printf("    ttl: %s\n", z_ttl[idx])
                if (z_ptr[idx] != "") printf("    auto_ptr: %s\n", z_ptr[idx])
                if (z_ns_cnt[idx] > 0) {
                    print "    ns:"
                    for (j = 1; j <= z_ns_cnt[idx]; j++) {
                        if (z_ns_ip[idx, j] != "") {
                            printf("      - name: %s\n", yaml_val(z_ns_name[idx, j]))
                            printf("        ip: %s\n", yaml_val(z_ns_ip[idx, j]))
                        } else {
                            printf("      - %s\n", yaml_val(z_ns_name[idx, j]))
                        }
                    }
                }
                if (z_rec_cnt[idx] > 0) {
                    print "    records:"
                    for (j = 1; j <= z_rec_cnt[idx]; j++) {
                        printf("      - name: %s\n", yaml_val(zr_name[idx, j]))
                        printf("        type: %s\n", yaml_val(zr_type[idx, j]))
                        if (zr_prio[idx, j] != "") printf("        priority: %s\n", zr_prio[idx, j])
                        if (zr_weight[idx, j] != "") printf("        weight: %s\n", zr_weight[idx, j])
                        if (zr_port[idx, j] != "") printf("        port: %s\n", zr_port[idx, j])
                        if (zr_ttl[idx, j] != "") printf("        ttl: %s\n", zr_ttl[idx, j])
                        if (zr_ptr[idx, j] != "") printf("        ptr: %s\n", zr_ptr[idx, j])
                        printf("        value: %s\n", yaml_val(zr_val[idx, j]))
                    }
                }
            }
        }
        if (n_rz > 0) {
            print ""
            print "reverse_zones:"
            for (rzi = 1; rzi <= n_rz; rzi++) {
                idx = rz_ids[rzi]
                printf("  - subnet: %s\n", yaml_val(rz_sub[idx]))
                if (rz_ttl[idx] != "") printf("    ttl: %s\n", rz_ttl[idx])
                if (rz_ns_cnt[idx] > 0) {
                    print "    ns:"
                    for (j = 1; j <= rz_ns_cnt[idx]; j++) {
                        printf("      - %s\n", yaml_val(rz_ns_name[idx, j]))
                    }
                }
                if (rz_rec_cnt[idx] > 0) {
                    print "    records:"
                    for (j = 1; j <= rz_rec_cnt[idx]; j++) {
                        printf("      - ip: %s\n", yaml_val(rr_ip[idx, j]))
                        if (rr_ttl[idx, j] != "") printf("        ttl: %s\n", rr_ttl[idx, j])
                        printf("        value: %s\n", yaml_val(rr_val[idx, j]))
                    }
                }
            }
        }
    }
    ' "$ir_file" >"$out_yaml"
}

write_ir_to_json() {
    local ir_file="$1"
    local out_json="$2"
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$ir_file" "$out_json" <<'PYEOF'
import json, sys

S = "\x1f"
ir_path, out_path = sys.argv[1], sys.argv[2]
data = {"server": {}, "soa": {}, "zones": [], "reverse_zones": []}
zones = {}
revzones = {}

def coerce(v):
    if v == "true":
        return True
    if v == "false":
        return False
    if v.isdigit():
        return int(v)
    return v

with open(ir_path, "r", encoding="utf-8") as f:
    for line in f:
        line = line.rstrip("\n")
        if not line:
            continue
        parts = line.split(S)
        tag = parts[0]
        if tag == "OPT":
            sec, key = parts[1].split(".", 1)
            data[sec][key] = coerce(parts[2])
        elif tag == "OPTLIST":
            sec, key = parts[1].split(".", 1)
            data[sec].setdefault(key, []).append(parts[2])
        elif tag == "ZONE":
            idx = parts[1]
            z = {"domain": parts[2]}
            if parts[3]:
                z["ttl"] = int(parts[3])
            if parts[4]:
                z["auto_ptr"] = coerce(parts[4])
            z["ns"] = []
            z["records"] = []
            zones[idx] = z
            data["zones"].append(z)
        elif tag == "ZONENS":
            z = zones[parts[1]]
            if parts[3]:
                z["ns"].append({"name": parts[2], "ip": parts[3]})
            else:
                z["ns"].append(parts[2])
        elif tag == "ZONEREC":
            z = zones[parts[1]]
            rec = {"name": parts[2], "type": parts[3], "value": parts[4]}
            if parts[5]:
                rec["priority"] = int(parts[5])
            if parts[6]:
                rec["weight"] = int(parts[6])
            if parts[7]:
                rec["port"] = int(parts[7])
            if parts[8]:
                rec["ttl"] = int(parts[8])
            if parts[9]:
                rec["ptr"] = coerce(parts[9])
            z["records"].append(rec)
        elif tag == "REVZONE":
            idx = parts[1]
            rz = {"subnet": parts[2]}
            if parts[3]:
                rz["ttl"] = int(parts[3])
            rz["ns"] = []
            rz["records"] = []
            revzones[idx] = rz
            data["reverse_zones"].append(rz)
        elif tag == "REVNS":
            revzones[parts[1]]["ns"].append(parts[2])
        elif tag == "REVREC":
            rec = {"ip": parts[2], "value": parts[3]}
            if parts[4]:
                rec["ttl"] = int(parts[4])
            revzones[parts[1]]["records"].append(rec)

if not data["reverse_zones"]:
    del data["reverse_zones"]

with open(out_path, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2, ensure_ascii=False)
    f.write("\n")
PYEOF
    else
        die "Guardar en formato .json requiere python3 (usa extensión .yaml para guardar sin dependencias)."
    fi
}

# ------------------------------------------------------------------------------
# Ejecución aislada: los errores del modo interactivo no cierran el asistente
# ------------------------------------------------------------------------------
abs_path() {
    case "$1" in
        /*) printf '%s' "$1" ;;
        *) printf '%s/%s' "$(pwd)" "${1#./}" ;;
    esac
}

is_root() {
    [ "$(id -u 2>/dev/null || printf '1')" = "0" ]
}

child_flags() {
    local f=""
    if [ "$SKIP_BIND_CHECK" -eq 1 ]; then f="$f --skip-bind-check"; fi
    if [ "$NO_BACKUP" -eq 1 ]; then f="$f --no-backup"; fi
    if [ "$OVERWRITE_MAIN_CONF" -eq 1 ]; then f="$f --overwrite-main-conf"; fi
    if [ "$VERBOSE" -eq 1 ]; then f="$f -v"; fi
    if [ "$QUIET" -eq 1 ]; then f="$f -q"; fi
    printf '%s' "$f"
}

# Ejecuta este mismo script en un proceso hijo con los flags globales actuales.
# Un 'die' dentro del hijo solo termina ese proceso: el asistente muestra el
# diagnóstico y vuelve al menú. Con --sudo como primer argumento usa sudo.
run_self() {
    local use_sudo=0
    if [ "${1:-}" = "--sudo" ]; then
        use_sudo=1
        shift
    fi
    if [ -z "$SELF_PATH" ]; then
        log_err "No se puede localizar el propio script para ejecutar la acción de forma aislada."
        return 1
    fi
    # shellcheck disable=SC2046
    set -- "$@" $(child_flags)
    if [ "$use_sudo" -eq 1 ]; then
        sudo "$BASH_BIN" "$SELF_PATH" "$@"
    else
        "$BASH_BIN" "$SELF_PATH" "$@"
    fi
}

# Valida un archivo de configuración generando todo en un proceso hijo
# (sintaxis + reglas DNS/RFC). Devuelve 1 y muestra el error si no es válido.
validate_config_file() {
    local cfg="$1"
    local out="$WORK_DIR/validate.log"
    if [ -z "$SELF_PATH" ]; then
        # Sin ruta al script (p. ej. ejecutado desde stdin): validación en subshell
        (
            WORK_DIR="$WORK_DIR/validate_inline"
            rm -rf "$WORK_DIR"
            mkdir -p "$WORK_DIR"
            init_defaults
            parse_config_to_ir "$cfg" "$WORK_DIR/v.ir"
            load_ir "$WORK_DIR/v.ir"
            validate_global_options
            generate_all "$WORK_DIR/stage"
        )
        return $?
    fi
    if "$BASH_BIN" "$SELF_PATH" -c "$cfg" --lint -q >"$out" 2>&1; then
        return 0
    fi
    if awk '/\[ERR\]|ERROR/ { f = 1 } END { exit !f }' "$out"; then
        awk '/\[ERR\]|ERROR/' "$out" >&2
    else
        cat "$out" >&2
    fi
    return 1
}

# ------------------------------------------------------------------------------
# Serialización segura del estado (IR -> YAML/JSON validado)
# ------------------------------------------------------------------------------
write_ir_to_config_file() {
    local ir_file="$1"
    local target="$2"
    case "$(to_lower "$target")" in
        *.json) write_ir_to_json "$ir_file" "$target" ;;
        *)      write_ir_to_yaml "$ir_file" "$target" ;;
    esac
}

save_ir_to_config() {
    local ir_file="$1"
    local target="$2"
    local cand="$WORK_DIR/candidate_cfg"
    case "$(to_lower "$target")" in
        *.json) cand="$cand.json" ;;
        *)      cand="$cand.yaml" ;;
    esac

    # Validar antes de sobrescribir el archivo real del usuario
    write_ir_to_config_file "$ir_file" "$cand" || return 1
    validate_config_file "$cand" || return 1

    local parent
    parent="$(dirname "$target")"
    if [ ! -d "$parent" ]; then
        mkdir -p "$parent" || return 1
    fi
    cp "$cand" "$target" || return 1
    log_ok "Configuración guardada en '$target'."
    return 0
}

# Guarda el IR editado; si el resultado no es válido descarta el cambio y
# restaura el IR anterior sin cerrar el asistente.
commit_ir_change() {
    local ir_file="$1"
    local target_file="$2"
    local backup="$3"
    if save_ir_to_config "$ir_file" "$target_file"; then
        local fresh="$WORK_DIR/reload.ir"
        if parse_config_to_ir "$target_file" "$fresh"; then
            mv "$fresh" "$ir_file"
        fi
        return 0
    fi
    log_warn "Cambio descartado: la configuración resultante no es válida. '$target_file' no se ha modificado."
    cp "$backup" "$ir_file"
    return 1
}

# ------------------------------------------------------------------------------
# Utilidades del IR (representación intermedia separada por \037)
# ------------------------------------------------------------------------------
ir_join() {
    local out="$1"
    local f
    shift
    for f in "$@"; do
        out="${out}${IR_SEP}${f}"
    done
    printf '%s' "$out"
}

ir_add_opt() {
    printf '%s\n' "$(ir_join OPT "$2" "$3")" >>"$1"
}

ir_add_list() {
    local ir_file="$1"
    local key="$2"
    local item
    shift 2
    for item in "$@"; do
        printf '%s\n' "$(ir_join OPTLIST "$key" "$item")" >>"$ir_file"
    done
}

ir_get_opt() {
    awk -F'\037' -v k="$2" '$1 == "OPT" && $2 == k { v = $3; f = 1 } END { if (f) print v }' "$1"
}

ir_get_list_csv() {
    awk -F'\037' -v k="$2" '$1 == "OPTLIST" && $2 == k { out = (out == "" ? $3 : out ", " $3) } END { print out }' "$1"
}

ir_count() {
    awk -F'\037' -v t="$2" -v idx="${3:-}" '$1 == t && (idx == "" || $2 == idx) { c++ } END { print c + 0 }' "$1"
}

ir_get_nth() {
    awk -F'\037' -v t="$2" -v idx="$3" -v pos="$4" '$1 == t && $2 == idx { if (++n == pos) { print; exit } }' "$1"
}

# Sustituye (o elimina, si la nueva línea es vacía) la N-ésima línea TAG de una zona
ir_replace_nth() {
    local tmp="$WORK_DIR/ir_mod.tmp"
    IR_NEWLINE="$5" awk -F'\037' -v t="$2" -v idx="$3" -v pos="$4" '
        $1 == t && $2 == idx {
            if (++n == pos) {
                if (ENVIRON["IR_NEWLINE"] != "") print ENVIRON["IR_NEWLINE"]
                next
            }
        }
        { print }
    ' "$1" >"$tmp" && mv "$tmp" "$1"
}

# Elimina todas las líneas con alguna de las etiquetas indicadas para un índice
ir_delete_tags_for_idx() {
    local ir_file="$1"
    local idx="$2"
    local tmp="$WORK_DIR/ir_mod.tmp"
    shift 2
    IR_TAGS=" $* " awk -F'\037' -v idx="$idx" '
        index(ENVIRON["IR_TAGS"], " " $1 " ") > 0 && $2 == idx { next }
        { print }
    ' "$ir_file" >"$tmp" && mv "$tmp" "$ir_file"
}

replace_ir_opt() {
    local ir_file="$1"
    local full_key="$2"
    local tmp="$WORK_DIR/ir_mod.tmp"
    IR_NEWVAL="$3" awk -F'\037' -v k="$full_key" -v s="$IR_SEP" '
        $1 == "OPT" && $2 == k {
            if (!done) { print "OPT" s k s ENVIRON["IR_NEWVAL"]; done = 1 }
            next
        }
        { print }
        END { if (!done) print "OPT" s k s ENVIRON["IR_NEWVAL"] }
    ' "$ir_file" >"$tmp" && mv "$tmp" "$ir_file"
}

remove_ir_opt() {
    local tmp="$WORK_DIR/ir_mod.tmp"
    awk -F'\037' -v k="$2" '!($1 == "OPT" && $2 == k)' "$1" >"$tmp" && mv "$tmp" "$1"
}

# Reemplaza una lista conservando su posición en el archivo (diffs mínimos)
replace_ir_optlist() {
    local ir_file="$1"
    local full_key="$2"
    local tmp="$WORK_DIR/ir_mod.tmp"
    IR_ITEMS="$3" awk -F'\037' -v k="$full_key" -v s="$IR_SEP" '
        function emit(    n, i, arr) {
            n = split(ENVIRON["IR_ITEMS"], arr, s)
            for (i = 1; i <= n; i++) if (arr[i] != "") print "OPTLIST" s k s arr[i]
        }
        $1 == "OPTLIST" && $2 == k {
            if (!done) { emit(); done = 1 }
            next
        }
        { print }
        END { if (!done) emit() }
    ' "$ir_file" >"$tmp" && mv "$tmp" "$ir_file"
}

sep_to_csv() {
    printf '%s' "$1" | awk -v RS="$IR_SEP" 'NF { out = (out == "" ? $0 : out ", " $0) } END { print out }'
}

AWK_NORM_OWNER='
function norm_owner(o, d,    lo, ld, n, m) {
    lo = tolower(o)
    ld = tolower(d)
    sub(/\.$/, "", ld)
    if (lo == "@" || lo == ld || lo == ld ".") return "@"
    n = length(lo)
    m = length(ld)
    if (substr(lo, n, 1) == ".") {
        if (n > m + 2 && substr(lo, n - m - 1) == "." ld ".") return substr(lo, 1, n - m - 2)
        return lo
    }
    if (n > m + 1 && substr(lo, n - m) == "." ld) return substr(lo, 1, n - m - 1)
    return lo
}
'

# ¿Existe en la zona otro registro (o un CNAME, si only_cname=1) con el mismo
# propietario? exclude_pos permite ignorar el registro que se está editando.
zone_owner_exists() {
    awk -F'\037' -v idx="$2" -v d="$3" -v ow="$4" -v ex="${5:-0}" -v oc="${6:-0}" "$AWK_NORM_OWNER"'
        $1 == "ZONEREC" && $2 == idx {
            n++
            if (n == ex + 0) next
            if (norm_owner($3, d) != norm_owner(ow, d)) next
            if (oc == 1 && toupper($4) != "CNAME") next
            found = 1
        }
        END { exit !found }
    ' "$1"
}

# ------------------------------------------------------------------------------
# Entrada interactiva
# ------------------------------------------------------------------------------
prompt_read() {
    local prompt_text="$1"
    local default_val="${2:-}"
    local ans=""
    if [ -n "$default_val" ]; then
        printf '%s [%s]: ' "$prompt_text" "$default_val"
    else
        printf '%s: ' "$prompt_text"
    fi
    if ! IFS= read -r ans; then
        return 1
    fi
    if [ -z "$ans" ] && [ -n "$default_val" ]; then
        ans="$default_val"
    fi
    PROMPT_VAL="$ans"
    return 0
}

prompt_yes_no() {
    local prompt_text="$1"
    local default_yn="${2:-s}"
    local hint="s/N"
    [ "$default_yn" = "s" ] && hint="S/n"
    while true; do
        printf '%s [%s]: ' "$prompt_text" "$hint"
        local ans=""
        if ! IFS= read -r ans; then
            return 1
        fi
        [ -n "$ans" ] || ans="$default_yn"
        case "$(to_lower "$ans")" in
            s|si|sí|y|yes|true|1)
                PROMPT_VAL="true"
                return 0
                ;;
            n|no|false|0)
                PROMPT_VAL="false"
                return 0
                ;;
            *)
                log_warn "Responde 's' (sí) o 'n' (no)."
                ;;
        esac
    done
}

bool_to_yn() {
    if [ "$1" = "true" ]; then
        printf 's'
    else
        printf 'n'
    fi
}

trim_spaces() {
    printf '%s' "$1" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

# Lista separada por comas validada elemento a elemento. "-" = lista vacía.
# Resultado en CSV_ITEMS (elementos separados por \037).
prompt_csv_list() {
    local prompt_text="$1"
    local default_csv="$2"
    local validator="$3"
    local err_msg="$4"
    while true; do
        prompt_read "$prompt_text (separados por comas)" "$default_csv" || return 1
        local raw="$PROMPT_VAL"
        local old_ifs="$IFS"
        local ok=1 item trimmed
        CSV_ITEMS=""
        if [ "$(trim_spaces "$raw")" = "-" ]; then
            return 0
        fi
        set -f
        IFS=','
        # shellcheck disable=SC2086
        set -- $raw
        IFS="$old_ifs"
        set +f
        for item in "$@"; do
            trimmed="$(trim_spaces "$item")"
            [ -n "$trimmed" ] || continue
            if ! "$validator" "$trimmed"; then
                log_warn "$err_msg: '$trimmed'"
                ok=0
                break
            fi
            CSV_ITEMS="${CSV_ITEMS}${trimmed}${IR_SEP}"
        done
        if [ "$ok" -eq 1 ]; then
            return 0
        fi
    done
}

# Lista de servidores NS "nombre" o "nombre=IP" separados por comas.
# Resultado en NS_ITEMS (una línea "nombre<SEP>ip" por servidor).
prompt_ns_list() {
    local prompt_text="$1"
    local default_csv="$2"
    local allow_ip="$3"
    while true; do
        prompt_read "$prompt_text" "$default_csv" || return 1
        local raw="$PROMPT_VAL"
        local old_ifs="$IFS"
        local ok=1 item name ip
        NS_ITEMS=""
        set -f
        IFS=','
        # shellcheck disable=SC2086
        set -- $raw
        IFS="$old_ifs"
        set +f
        for item in "$@"; do
            item="$(trim_spaces "$item")"
            [ -n "$item" ] || continue
            name="$(trim_spaces "${item%%=*}")"
            ip=""
            case "$item" in
                *=*) ip="$(trim_spaces "${item#*=}")" ;;
            esac
            if ! is_valid_owner_name "$name" || [ "$name" = "@" ] || [ "$name" = "*" ]; then
                log_warn "Nombre de servidor NS inválido: '$name'"
                ok=0
                break
            fi
            if [ -n "$ip" ]; then
                if [ "$allow_ip" -ne 1 ]; then
                    log_warn "En zonas inversas indica solo el nombre del NS: '$item'"
                    ok=0
                    break
                fi
                if ! is_valid_ipv4 "$ip"; then
                    log_warn "IPv4 inválida para '$name': '$ip'"
                    ok=0
                    break
                fi
            fi
            NS_ITEMS="${NS_ITEMS}${name}${IR_SEP}${ip}
"
        done
        if [ "$ok" -eq 1 ]; then
            if [ -n "$NS_ITEMS" ]; then
                return 0
            fi
            log_warn "Indica al menos un servidor NS."
        fi
    done
}

# ACL por defecto del asistente: localhost, la red detectada (o localnets) y las
# redes de CLIENT_NETS_DEFAULT, sin duplicados. Elementos separados por \037.
default_client_acl() {
    local out="localhost" seen=" localhost " item extra
    local old_ifs="$IFS"
    if [ -n "$DET_CIDR" ]; then
        extra="$DET_CIDR"
    else
        extra="localnets"
    fi
    extra="$extra,$CLIENT_NETS_DEFAULT"
    set -f
    IFS=','
    # shellcheck disable=SC2086
    set -- $extra
    IFS="$old_ifs"
    set +f
    for item in "$@"; do
        item="$(trim_spaces "$item")"
        if [ -z "$item" ]; then
            continue
        fi
        case "$seen" in
            *" $item "*) continue ;;
        esac
        if ! is_valid_acl_entry "$item"; then
            log_warn "Red inválida en BIND9GEN_CLIENT_NETS: '$item' (se ignora)"
            continue
        fi
        seen="$seen$item "
        out="${out}${IR_SEP}${item}"
    done
    printf '%s' "$out"
}

is_valid_forwarder_ip() {
    is_valid_ipv4 "$1" || is_valid_ipv6 "$1"
}

# ------------------------------------------------------------------------------
# Selección de zonas y registros (numeración global: directas 1..F, inversas F+1..)
# ------------------------------------------------------------------------------
select_zone() {
    local ir_file="$1"
    local mode="${2:-any}"
    local text="${3:-Número de zona}"
    local def="${4:-}"
    local list="$WORK_DIR/zone_choices.txt"

    awk -F'\037' -v s="$IR_SEP" '
        $1 == "ZONE" { f[++nf] = $2 s $3 }
        $1 == "REVZONE" { r[++nr] = $2 s $3 }
        END {
            for (i = 1; i <= nf; i++) print i s "fwd" s f[i]
            for (i = 1; i <= nr; i++) print (nf + i) s "rev" s r[i]
        }
    ' "$ir_file" >"$list"

    local count
    count="$(awk -F'\037' -v m="$mode" 'm == "any" || $2 == m { c++ } END { print c + 0 }' "$list")"
    if [ "$count" -eq 0 ]; then
        case "$mode" in
            fwd) log_warn "No hay zonas directas. Crea una primero con la opción 5 del menú." ;;
            rev) log_warn "No hay zonas inversas explícitas." ;;
            *)   log_warn "No hay zonas configuradas." ;;
        esac
        return 1
    fi

    local choice=""
    if [ "$count" -eq 1 ]; then
        choice="$(awk -F'\037' -v m="$mode" 'm == "any" || $2 == m { print $1; exit }' "$list")"
    else
        awk -F'\037' -v m="$mode" '
            m == "any" || $2 == m { printf("  [%s] %s (%s)\n", $1, $4, ($2 == "fwd" ? "directa" : "inversa")) }
        ' "$list"
        prompt_read "$text" "$def" || return 1
        choice="$PROMPT_VAL"
    fi

    local line
    line="$(awk -F'\037' -v m="$mode" -v c="$choice" '(m == "any" || $2 == m) && $1 == c { print; exit }' "$list")"
    if [ -z "$line" ]; then
        log_warn "Zona '$choice' no encontrada."
        return 1
    fi
    local _pos
    IFS="$IR_SEP" read -r _pos SEL_KIND SEL_IDX SEL_NAME <<EOF
$line
EOF
    if [ "$count" -eq 1 ]; then
        printf 'Zona: %s\n' "$SEL_NAME"
    fi
    return 0
}

print_zone_records() {
    local ir_file="$1"
    local kind="$2"
    local idx="$3"
    if [ "$kind" = "fwd" ]; then
        awk -F'\037' -v idx="$idx" '
            $1 == "ZONEREC" && $2 == idx {
                n++
                extra = ""
                if ($6 != "") extra = extra "  prio=" $6
                if ($7 != "") extra = extra "  peso=" $7
                if ($8 != "") extra = extra "  puerto=" $8
                if ($9 != "") extra = extra "  ttl=" $9
                if ($10 != "") extra = extra "  ptr=" $10
                printf("  %3d) %-22s %-6s %s%s\n", n, $3, toupper($4), $5, extra)
            }
        ' "$ir_file"
    else
        awk -F'\037' -v idx="$idx" '
            $1 == "REVREC" && $2 == idx {
                n++
                printf("  %3d) %-22s %-6s %s%s\n", n, $3, "PTR", $4, ($5 != "" ? "  ttl=" $5 : ""))
            }
        ' "$ir_file"
    fi
}

select_record() {
    local ir_file="$1"
    local kind="$2"
    local idx="$3"
    local tag="ZONEREC"
    if [ "$kind" = "rev" ]; then
        tag="REVREC"
    fi
    local n
    n="$(ir_count "$ir_file" "$tag" "$idx")"
    if [ "$n" -eq 0 ]; then
        log_warn "La zona no tiene registros."
        return 1
    fi
    print_zone_records "$ir_file" "$kind" "$idx"
    prompt_read "Número de registro [1-$n]" "" || return 1
    if ! is_valid_uint "$PROMPT_VAL" || [ "$PROMPT_VAL" -lt 1 ] || [ "$PROMPT_VAL" -gt "$n" ]; then
        log_warn "Número de registro no válido: '$PROMPT_VAL'"
        return 1
    fi
    SEL_POS="$PROMPT_VAL"
    return 0
}

print_zone_listing() {
    local ir_file="$1"
    awk -F'\037' '
        function revname(cidr,    parts, o, m) {
            split(cidr, parts, "/")
            split(parts[1], o, ".")
            m = parts[2]
            if (m == 24) return o[3] "." o[2] "." o[1] ".in-addr.arpa"
            if (m == 16) return o[2] "." o[1] ".in-addr.arpa"
            if (m == 8) return o[1] ".in-addr.arpa"
            return "?"
        }
        $1 == "OPT" && $2 == "server.default_ttl" { dttl = $3 }
        $1 == "ZONE" { zf[++nf] = $2; zdom[$2] = $3; zttl[$2] = $4; zptr[$2] = $5 }
        $1 == "ZONENS" { zns[$2] = zns[$2] (zns[$2] == "" ? "" : ", ") $3 ($4 != "" ? " (" $4 ")" : "") }
        $1 == "ZONEREC" { zrc[$2]++; zr[$2, zrc[$2]] = $0 }
        $1 == "REVZONE" { rf[++nr] = $2; rsub[$2] = $3; rttl[$2] = $4 }
        $1 == "REVNS" { rns[$2] = rns[$2] (rns[$2] == "" ? "" : ", ") $3 }
        $1 == "REVREC" { rrc[$2]++; rr[$2, rrc[$2]] = $0 }
        END {
            if (dttl == "") dttl = "3600"
            print ""
            print "=== Zonas y registros ==="
            printf("Zonas directas: %d\n", nf + 0)
            for (i = 1; i <= nf; i++) {
                id = zf[i]
                printf("  [%d] %s  (TTL %s, auto_ptr=%s)\n", i, zdom[id], (zttl[id] == "" ? dttl : zttl[id]), (zptr[id] == "" ? "false" : zptr[id]))
                printf("      NS: %s\n", (zns[id] == "" ? "(por defecto: <hostname>." zdom[id] ")" : zns[id]))
                if (zrc[id] + 0 == 0) print "      (sin registros)"
                for (j = 1; j <= zrc[id]; j++) {
                    split(zr[id, j], f, "\037")
                    extra = ""
                    if (f[6] != "") extra = extra "  prio=" f[6]
                    if (f[7] != "") extra = extra "  peso=" f[7]
                    if (f[8] != "") extra = extra "  puerto=" f[8]
                    if (f[9] != "") extra = extra "  ttl=" f[9]
                    if (f[10] != "") extra = extra "  ptr=" f[10]
                    printf("      %3d) %-22s %-6s %s%s\n", j, f[3], toupper(f[4]), f[5], extra)
                }
            }
            printf("Zonas inversas: %d\n", nr + 0)
            for (i = 1; i <= nr; i++) {
                id = rf[i]
                printf("  [%d] %s -> %s  (TTL %s)\n", nf + i, rsub[id], revname(rsub[id]), (rttl[id] == "" ? dttl : rttl[id]))
                printf("      NS: %s\n", (rns[id] == "" ? "(NS de la primera zona directa)" : rns[id]))
                if (rrc[id] + 0 == 0) print "      (sin registros PTR explícitos)"
                for (j = 1; j <= rrc[id]; j++) {
                    split(rr[id, j], f, "\037")
                    printf("      %3d) %-22s %-6s %s%s\n", j, f[3], "PTR", f[4], (f[5] != "" ? "  ttl=" f[5] : ""))
                }
            }
            print "(Los PTR automáticos de auto_ptr se generan al aplicar y no se listan aquí.)"
        }
    ' "$ir_file"
}

# ------------------------------------------------------------------------------
# Registros: alta, edición y borrado
# ------------------------------------------------------------------------------
# Pide (o edita) los campos de un registro de zona directa con validación DNS.
# Argumentos: ir z_idx dominio excluir_pos [nombre tipo valor prio peso puerto ttl]
# Resultado en REC_NAME REC_TYPE REC_VAL REC_PRIO REC_WEIGHT REC_PORT REC_TTL.
prompt_record_fields() {
    local ir_file="$1"
    local z_idx="$2"
    local domain="$3"
    local exclude="${4:-0}"
    local d_name="${5:-}" d_type="${6:-}" d_val="${7:-}" d_prio="${8:-}"
    local d_weight="${9:-}" d_port="${10:-}" d_ttl="${11:-}"
    local r_name r_type r_val="" r_prio="" r_weight="" r_port="" r_ttl=""

    REC_CANCELLED=0
    while true; do
        if [ -n "$d_name" ]; then
            prompt_read "  Nombre del registro (ej. www, mail, @, *)" "$d_name" || return 1
        else
            prompt_read "  Nombre del registro (ej. www, mail, @, *; Enter para terminar)" "" || return 1
        fi
        r_name="$PROMPT_VAL"
        if [ -z "$r_name" ]; then
            # Solo puede quedar vacío al añadir (al editar se conserva el actual)
            REC_CANCELLED=1
            log_info "Sin más registros."
            return 1
        fi
        is_valid_owner_name "$r_name" && break
        log_warn "Nombre de registro inválido: '$r_name'"
    done

    while true; do
        prompt_read "  Tipo (A, AAAA, CNAME, MX, TXT, SRV, NS, PTR)" "${d_type:-A}" || return 1
        r_type="$(to_upper "$PROMPT_VAL")"
        case "$r_type" in
            A|AAAA|CNAME|MX|TXT|SRV|NS|PTR) break ;;
            *) log_warn "Tipo no soportado: '$r_type'" ;;
        esac
    done

    # Si cambia el tipo, los valores anteriores dejan de servir como sugerencia
    if [ "$r_type" != "$(to_upper "$d_type")" ]; then
        d_val=""
        d_prio=""
        d_weight=""
        d_port=""
    fi

    local norm_owner
    norm_owner="$(normalize_owner_in_zone "$r_name" "$domain")"
    if [ "$r_type" = "CNAME" ]; then
        if [ "$norm_owner" = "@" ]; then
            log_warn "No se permite CNAME en la raíz '@' (RFC 1034)."
            return 1
        fi
        if zone_owner_exists "$ir_file" "$z_idx" "$domain" "$r_name" "$exclude" 0; then
            log_warn "Ya existe un registro para '$norm_owner'; no puede combinarse con CNAME."
            return 1
        fi
    else
        if zone_owner_exists "$ir_file" "$z_idx" "$domain" "$r_name" "$exclude" 1; then
            log_warn "Ya existe un CNAME para '$norm_owner'; no se pueden añadir otros tipos."
            return 1
        fi
    fi

    case "$r_type" in
        A)
            while true; do
                prompt_read "  Dirección IPv4" "$d_val" || return 1
                r_val="$PROMPT_VAL"
                is_valid_ipv4 "$r_val" && break
                log_warn "IPv4 inválida: '$r_val'"
            done
            ;;
        AAAA)
            while true; do
                prompt_read "  Dirección IPv6" "$d_val" || return 1
                r_val="$PROMPT_VAL"
                is_valid_ipv6 "$r_val" && break
                log_warn "IPv6 inválida: '$r_val'"
            done
            ;;
        CNAME|NS|PTR)
            while true; do
                prompt_read "  Destino (hostname o FQDN)" "$d_val" || return 1
                r_val="$PROMPT_VAL"
                if [ -n "$r_val" ] && is_valid_owner_name "$r_val"; then
                    break
                fi
                log_warn "Destino inválido: '$r_val'"
            done
            ;;
        MX)
            while true; do
                prompt_read "  Prioridad MX" "${d_prio:-10}" || return 1
                r_prio="$PROMPT_VAL"
                is_valid_uint "$r_prio" && [ "$r_prio" -le 65535 ] && break
                log_warn "Prioridad inválida (0-65535): '$r_prio'"
            done
            while true; do
                prompt_read "  Servidor de correo destino (ej. mail.$domain)" "$d_val" || return 1
                r_val="$PROMPT_VAL"
                if [ -n "$r_val" ] && is_valid_owner_name "$r_val"; then
                    break
                fi
                log_warn "Destino MX inválido: '$r_val'"
            done
            ;;
        SRV)
            while true; do
                prompt_read "  Prioridad SRV" "${d_prio:-10}" || return 1
                r_prio="$PROMPT_VAL"
                is_valid_uint "$r_prio" && [ "$r_prio" -le 65535 ] && break
                log_warn "Prioridad inválida."
            done
            while true; do
                prompt_read "  Peso SRV" "${d_weight:-5}" || return 1
                r_weight="$PROMPT_VAL"
                is_valid_uint "$r_weight" && [ "$r_weight" -le 65535 ] && break
                log_warn "Peso inválido."
            done
            while true; do
                prompt_read "  Puerto SRV" "$d_port" || return 1
                r_port="$PROMPT_VAL"
                is_valid_uint "$r_port" && [ "$r_port" -le 65535 ] && break
                log_warn "Puerto inválido."
            done
            while true; do
                prompt_read "  Servidor destino SRV" "$d_val" || return 1
                r_val="$PROMPT_VAL"
                if [ -n "$r_val" ] && is_valid_owner_name "$r_val"; then
                    break
                fi
                log_warn "Destino SRV inválido."
            done
            ;;
        TXT)
            while true; do
                prompt_read "  Texto TXT (ej. v=spf1 mx -all)" "$d_val" || return 1
                r_val="$PROMPT_VAL"
                [ -n "$r_val" ] && break
                log_warn "El valor TXT no puede estar vacío."
            done
            ;;
    esac

    while true; do
        if [ -n "$d_ttl" ]; then
            prompt_read "  TTL específico (\"-\" para heredar de la zona)" "$d_ttl" || return 1
        else
            prompt_read "  TTL específico (Enter para heredar de zona)" "" || return 1
        fi
        r_ttl="$PROMPT_VAL"
        if [ "$r_ttl" = "-" ]; then
            r_ttl=""
        fi
        [ -z "$r_ttl" ] && break
        is_valid_uint "$r_ttl" && [ "$r_ttl" -gt 0 ] && break
        log_warn "TTL inválido: '$r_ttl'"
    done

    REC_NAME="$r_name"
    REC_TYPE="$r_type"
    REC_VAL="$r_val"
    REC_PRIO="$r_prio"
    REC_WEIGHT="$r_weight"
    REC_PORT="$r_port"
    REC_TTL="$r_ttl"
    return 0
}

interactive_add_record_to_zone() {
    local ir_file="$1"
    local z_idx="$2"
    local domain="$3"
    prompt_record_fields "$ir_file" "$z_idx" "$domain" 0 || return 1
    printf '%s\n' "$(ir_join ZONEREC "$z_idx" "$REC_NAME" "$REC_TYPE" "$REC_VAL" "$REC_PRIO" "$REC_WEIGHT" "$REC_PORT" "$REC_TTL" "")" >>"$ir_file"
    log_ok "Registro añadido: $REC_NAME ($REC_TYPE -> $REC_VAL)"
    return 0
}

# Pide los campos de un PTR. Argumentos: subred zona_inversa [ip valor ttl preguntar_ttl]
prompt_ptr_fields() {
    local rz_subnet="$1"
    local rev_name="$2"
    local d_ip="${3:-}" d_val="${4:-}" d_ttl="${5:-}" ask_ttl="${6:-0}"
    local p_ip p_val p_ttl=""
    while true; do
        if [ -n "$d_ip" ]; then
            prompt_read "  IPv4 para PTR dentro de $rz_subnet" "$d_ip" || return 1
        else
            prompt_read "  IPv4 para PTR dentro de $rz_subnet (Enter para terminar)" "" || return 1
        fi
        p_ip="$PROMPT_VAL"
        if [ -z "$p_ip" ]; then
            log_info "Sin más registros PTR."
            return 1
        fi
        if is_valid_ipv4 "$p_ip" && ip_to_ptr_host_for_rev_zone "$p_ip" "$rev_name" >/dev/null 2>&1; then
            break
        fi
        log_warn "La IP '$p_ip' no es válida o no pertenece a '$rz_subnet'."
    done
    while true; do
        prompt_read "  Hostname FQDN destino (ej. host.homelab.local)" "$d_val" || return 1
        p_val="$PROMPT_VAL"
        [ -n "$p_val" ] && is_valid_owner_name "$p_val" && break
        log_warn "Hostname inválido."
    done
    if [ "$ask_ttl" -eq 1 ]; then
        while true; do
            if [ -n "$d_ttl" ]; then
                prompt_read "  TTL específico (\"-\" para heredar de la zona)" "$d_ttl" || return 1
            else
                prompt_read "  TTL específico (Enter para heredar de zona)" "" || return 1
            fi
            p_ttl="$PROMPT_VAL"
            if [ "$p_ttl" = "-" ]; then
                p_ttl=""
            fi
            [ -z "$p_ttl" ] && break
            is_valid_uint "$p_ttl" && [ "$p_ttl" -gt 0 ] && break
            log_warn "TTL inválido: '$p_ttl'"
        done
    fi
    PTR_IP="$p_ip"
    PTR_VAL="$p_val"
    PTR_TTL="$p_ttl"
    return 0
}

interactive_edit_record() {
    local ir_file="$1"
    select_zone "$ir_file" any "Número de zona" || return 1
    local kind="$SEL_KIND" idx="$SEL_IDX" zname="$SEL_NAME"
    select_record "$ir_file" "$kind" "$idx" || return 1
    local pos="$SEL_POS"
    local line _t _z
    if [ "$kind" = "fwd" ]; then
        local o_name o_type o_val o_prio o_weight o_port o_ttl o_ptr
        line="$(ir_get_nth "$ir_file" ZONEREC "$idx" "$pos")"
        IFS="$IR_SEP" read -r _t _z o_name o_type o_val o_prio o_weight o_port o_ttl o_ptr <<EOF
$line
EOF
        o_type="$(to_upper "$o_type")"
        printf 'Editando %s %s %s (Enter conserva cada valor actual)\n' "$o_name" "$o_type" "$o_val"
        prompt_record_fields "$ir_file" "$idx" "$zname" "$pos" \
            "$o_name" "$o_type" "$o_val" "$o_prio" "$o_weight" "$o_port" "$o_ttl" || return 1
        ir_replace_nth "$ir_file" ZONEREC "$idx" "$pos" \
            "$(ir_join ZONEREC "$idx" "$REC_NAME" "$REC_TYPE" "$REC_VAL" "$REC_PRIO" "$REC_WEIGHT" "$REC_PORT" "$REC_TTL" "$o_ptr")" || return 1
        log_ok "Registro actualizado: $REC_NAME ($REC_TYPE -> $REC_VAL)"
    else
        local o_ip o_val o_ttl rev_name
        line="$(ir_get_nth "$ir_file" REVREC "$idx" "$pos")"
        IFS="$IR_SEP" read -r _t _z o_ip o_val o_ttl <<EOF
$line
EOF
        rev_name="$(subnet_to_rev_zone "$zname")"
        printf 'Editando PTR %s -> %s (Enter conserva cada valor actual)\n' "$o_ip" "$o_val"
        prompt_ptr_fields "$zname" "$rev_name" "$o_ip" "$o_val" "$o_ttl" 1 || return 1
        ir_replace_nth "$ir_file" REVREC "$idx" "$pos" "$(ir_join REVREC "$idx" "$PTR_IP" "$PTR_VAL" "$PTR_TTL")" || return 1
        log_ok "PTR actualizado: $PTR_IP -> $PTR_VAL"
    fi
    return 0
}

interactive_delete_record() {
    local ir_file="$1"
    select_zone "$ir_file" any "Número de zona" || return 1
    local kind="$SEL_KIND" idx="$SEL_IDX"
    select_record "$ir_file" "$kind" "$idx" || return 1
    local tag="ZONEREC" desc line
    if [ "$kind" = "rev" ]; then
        tag="REVREC"
    fi
    line="$(ir_get_nth "$ir_file" "$tag" "$idx" "$SEL_POS")"
    if [ "$kind" = "fwd" ]; then
        desc="$(printf '%s\n' "$line" | awk -F'\037' '{ print $3 " " toupper($4) " " $5 }')"
    else
        desc="$(printf '%s\n' "$line" | awk -F'\037' '{ print $3 " PTR " $4 }')"
    fi
    prompt_yes_no "¿Eliminar el registro '$desc'?" "n" || return 1
    if [ "$PROMPT_VAL" != "true" ]; then
        log_info "Eliminación cancelada."
        return 1
    fi
    ir_replace_nth "$ir_file" "$tag" "$idx" "$SEL_POS" "" || return 1
    log_ok "Registro eliminado: $desc"
    return 0
}

# ------------------------------------------------------------------------------
# Zonas: alta, edición y borrado
# ------------------------------------------------------------------------------
interactive_add_zone() {
    local ir_file="$1"
    local srv_host="${2:-ns1}"
    local def_ip="${3:-}"
    local allow_cancel="${4:-0}"
    local domain z_ttl auto_ptr ns_name ns_ip

    while true; do
        if [ "$allow_cancel" -eq 1 ]; then
            prompt_read "Nombre de dominio de la zona (ej. homelab.local; Enter para cancelar)" "" || return 1
        else
            prompt_read "Nombre de dominio de la zona (ej. homelab.local)" "" || return 1
        fi
        domain="${PROMPT_VAL%.}"
        if [ -z "$domain" ]; then
            if [ "$allow_cancel" -eq 1 ]; then
                log_info "Alta de zona cancelada."
                return 1
            fi
            log_warn "El dominio es obligatorio."
            continue
        fi
        if ! is_valid_domain "$domain"; then
            log_warn "Dominio inválido: '$domain'"
            continue
        fi
        if awk -F'\037' -v d="$domain" '$1=="ZONE" && tolower($3)==tolower(d) { found=1 } END { exit !found }' "$ir_file"; then
            log_warn "El dominio '$domain' ya existe en la configuración."
            continue
        fi
        break
    done

    while true; do
        prompt_read "TTL por defecto de la zona (segundos)" "3600" || return 1
        z_ttl="$PROMPT_VAL"
        is_valid_uint "$z_ttl" && [ "$z_ttl" -gt 0 ] && break
        log_warn "TTL inválido."
    done

    prompt_yes_no "¿Generar zonas inversas (PTR) automáticamente desde registros A?" "s" || return 1
    auto_ptr="$PROMPT_VAL"

    while true; do
        prompt_read "Servidor de nombres (NS) principal" "${srv_host}.${domain}" || return 1
        ns_name="$PROMPT_VAL"
        is_valid_owner_name "$ns_name" && break
        log_warn "Nombre de NS inválido."
    done

    while true; do
        if [ -n "$def_ip" ]; then
            prompt_read "IP del servidor NS (\"-\" si no quieres registro glue)" "$def_ip" || return 1
        else
            prompt_read "IP del servidor NS (opcional si ya habrá registro A, recomendada)" "" || return 1
        fi
        ns_ip="$PROMPT_VAL"
        if [ "$ns_ip" = "-" ]; then
            ns_ip=""
        fi
        [ -z "$ns_ip" ] && break
        is_valid_ipv4 "$ns_ip" && break
        log_warn "IPv4 inválida: '$ns_ip'"
    done

    local next_idx
    next_idx="$(awk -F'\037' '$1=="ZONE" { if ($2+0 > m) m = $2+0 } END { print m + 1 }' "$ir_file")"

    printf '%s\n' "$(ir_join ZONE "$next_idx" "$domain" "$z_ttl" "$auto_ptr")" >>"$ir_file"
    printf '%s\n' "$(ir_join ZONENS "$next_idx" "$ns_name" "$ns_ip")" >>"$ir_file"

    if prompt_yes_no "¿Quieres añadir registros DNS a '$domain' ahora?" "s"; then
        if [ "$PROMPT_VAL" = "true" ]; then
            while true; do
                interactive_add_record_to_zone "$ir_file" "$next_idx" "$domain" || true
                if [ "${REC_CANCELLED:-0}" -eq 1 ]; then
                    break
                fi
                if ! prompt_yes_no "¿Añadir otro registro a '$domain'?" "s"; then
                    break
                fi
                [ "$PROMPT_VAL" = "true" ] || break
            done
        fi
    fi
    return 0
}

default_reverse_ns() {
    local ir_file="$1"
    local ns
    ns="$(awk -F'\037' '$1 == "ZONENS" && $3 != "" { print $3; exit }' "$ir_file")"
    if [ -z "$ns" ]; then
        local host dom
        host="$(ir_get_opt "$ir_file" server.hostname)"
        dom="$(awk -F'\037' '$1 == "ZONE" { print $3; exit }' "$ir_file")"
        if [ -n "$dom" ]; then
            ns="${host:-ns1}.${dom}"
        else
            ns="ns1.homelab.local"
        fi
    fi
    printf '%s' "$ns"
}

interactive_add_reverse_or_ptr() {
    local ir_file="$1"
    local rz_count
    rz_count="$(ir_count "$ir_file" REVZONE)"

    local rz_idx="" rz_subnet="" changed=0
    if [ "$rz_count" -gt 0 ]; then
        printf '\nZonas inversas existentes:\n'
        awk -F'\037' '$1=="REVZONE" { printf("  [%s] %s\n", $2, $3) }' "$ir_file"
        printf '  [n] Crear nueva zona inversa\n'
        prompt_read "Elige número de zona inversa o 'n' para crear una" "n" || return 1
        if [ "$PROMPT_VAL" != "n" ]; then
            rz_idx="$PROMPT_VAL"
            rz_subnet="$(awk -F'\037' -v idx="$rz_idx" '$1=="REVZONE" && $2==idx { print $3; exit }' "$ir_file")"
            [ -n "$rz_subnet" ] || { log_warn "Zona inversa no encontrada."; return 1; }
        fi
    fi

    if [ -z "$rz_idx" ]; then
        while true; do
            prompt_read "Subred inversa (CIDR /24, /16 o /8, ej. 192.168.50.0/24; Enter para cancelar)" "" || return 1
            rz_subnet="$PROMPT_VAL"
            if [ -z "$rz_subnet" ]; then
                log_info "Alta de zona inversa cancelada."
                return 1
            fi
            if is_valid_cidr "$rz_subnet" && is_valid_ipv4 "${rz_subnet%%/*}"; then
                case "${rz_subnet#*/}" in
                    8|16|24) break ;;
                esac
            fi
            log_warn "Usa una subred IPv4 válida con máscara /8, /16 o /24."
        done
        local rz_ttl ns_name
        while true; do
            prompt_read "TTL de la zona inversa" "3600" || return 1
            rz_ttl="$PROMPT_VAL"
            is_valid_uint "$rz_ttl" && [ "$rz_ttl" -gt 0 ] && break
            log_warn "TTL inválido."
        done
        while true; do
            prompt_read "Servidor NS para la zona inversa" "$(default_reverse_ns "$ir_file")" || return 1
            ns_name="$PROMPT_VAL"
            is_valid_owner_name "$ns_name" && break
            log_warn "Nombre de NS inválido."
        done

        rz_idx="$(awk -F'\037' '$1=="REVZONE" { if ($2+0 > m) m = $2+0 } END { print m + 1 }' "$ir_file")"
        printf '%s\n' "$(ir_join REVZONE "$rz_idx" "$rz_subnet" "$rz_ttl")" >>"$ir_file"
        printf '%s\n' "$(ir_join REVNS "$rz_idx" "$ns_name")" >>"$ir_file"
        changed=1
    fi

    local rev_name
    rev_name="$(subnet_to_rev_zone "$rz_subnet")"

    while true; do
        if ! prompt_ptr_fields "$rz_subnet" "$rev_name"; then
            break
        fi
        printf '%s\n' "$(ir_join REVREC "$rz_idx" "$PTR_IP" "$PTR_VAL" "")" >>"$ir_file"
        changed=1
        log_ok "Registro PTR añadido: $PTR_IP -> $PTR_VAL"
        if ! prompt_yes_no "¿Añadir otro PTR en $rz_subnet?" "n"; then
            break
        fi
        [ "$PROMPT_VAL" = "true" ] || break
    done
    if [ "$changed" -eq 1 ]; then
        return 0
    fi
    return 1
}

interactive_edit_zone() {
    local ir_file="$1"
    select_zone "$ir_file" any "Número de zona" || return 1
    local kind="$SEL_KIND" idx="$SEL_IDX" zname="$SEL_NAME"
    local def_ttl
    def_ttl="$(ir_get_opt "$ir_file" server.default_ttl)"
    def_ttl="${def_ttl:-3600}"
    local tmp="$WORK_DIR/ir_mod.tmp"

    if [ "$kind" = "fwd" ]; then
        local line _t _i z_dom z_ttl z_ptr new_ttl new_ptr cur_ptr cur_ns
        line="$(awk -F'\037' -v idx="$idx" '$1 == "ZONE" && $2 == idx { print; exit }' "$ir_file")"
        IFS="$IR_SEP" read -r _t _i z_dom z_ttl z_ptr <<EOF
$line
EOF
        printf 'Editando zona %s (Enter conserva cada valor actual)\n' "$z_dom"
        while true; do
            prompt_read "TTL por defecto de la zona (segundos)" "${z_ttl:-$def_ttl}" || return 1
            new_ttl="$PROMPT_VAL"
            is_valid_uint "$new_ttl" && [ "$new_ttl" -gt 0 ] && break
            log_warn "TTL inválido."
        done
        cur_ptr="$(normalize_bool "${z_ptr:-false}" || printf 'false')"
        prompt_yes_no "¿Generar PTR automáticos desde los registros A (auto_ptr)?" "$(bool_to_yn "$cur_ptr")" || return 1
        new_ptr="$PROMPT_VAL"

        cur_ns="$(awk -F'\037' -v idx="$idx" '
            $1 == "ZONENS" && $2 == idx {
                item = $3
                if ($4 != "") item = item "=" $4
                out = (out == "" ? item : out ", " item)
            }
            END { print out }
        ' "$ir_file")"
        if [ -z "$cur_ns" ]; then
            local host
            host="$(ir_get_opt "$ir_file" server.hostname)"
            cur_ns="${host:-ns1}.${z_dom}"
        fi
        prompt_ns_list "Servidores NS (nombre o nombre=IP, separados por comas)" "$cur_ns" 1 || return 1

        awk -F'\037' -v idx="$idx" -v s="$IR_SEP" -v ttl="$new_ttl" -v ptr="$new_ptr" '
            $1 == "ZONE" && $2 == idx { print "ZONE" s $2 s $3 s ttl s ptr; next }
            $1 == "ZONENS" && $2 == idx { next }
            { print }
        ' "$ir_file" >"$tmp" && mv "$tmp" "$ir_file"
        local n_name n_ip
        while IFS="$IR_SEP" read -r n_name n_ip; do
            if [ -n "$n_name" ]; then
                printf '%s\n' "$(ir_join ZONENS "$idx" "$n_name" "$n_ip")" >>"$ir_file"
            fi
        done <<EOF
$NS_ITEMS
EOF
        log_ok "Zona '$z_dom' actualizada."
    else
        local line _t _i r_sub r_ttl new_ttl cur_ns
        line="$(awk -F'\037' -v idx="$idx" '$1 == "REVZONE" && $2 == idx { print; exit }' "$ir_file")"
        IFS="$IR_SEP" read -r _t _i r_sub r_ttl <<EOF
$line
EOF
        printf 'Editando zona inversa %s (Enter conserva cada valor actual)\n' "$r_sub"
        while true; do
            prompt_read "TTL de la zona inversa" "${r_ttl:-$def_ttl}" || return 1
            new_ttl="$PROMPT_VAL"
            is_valid_uint "$new_ttl" && [ "$new_ttl" -gt 0 ] && break
            log_warn "TTL inválido."
        done
        cur_ns="$(awk -F'\037' -v idx="$idx" '$1 == "REVNS" && $2 == idx { out = (out == "" ? $3 : out ", " $3) } END { print out }' "$ir_file")"
        prompt_ns_list "Servidores NS (separados por comas)" "${cur_ns:-$(default_reverse_ns "$ir_file")}" 0 || return 1

        awk -F'\037' -v idx="$idx" -v s="$IR_SEP" -v ttl="$new_ttl" '
            $1 == "REVZONE" && $2 == idx { print "REVZONE" s $2 s $3 s ttl; next }
            $1 == "REVNS" && $2 == idx { next }
            { print }
        ' "$ir_file" >"$tmp" && mv "$tmp" "$ir_file"
        local n_name n_ip
        while IFS="$IR_SEP" read -r n_name n_ip; do
            if [ -n "$n_name" ]; then
                printf '%s\n' "$(ir_join REVNS "$idx" "$n_name")" >>"$ir_file"
            fi
        done <<EOF
$NS_ITEMS
EOF
        log_ok "Zona inversa '$r_sub' actualizada."
    fi
    return 0
}

interactive_delete_zone() {
    local ir_file="$1"
    local total
    total=$(( $(ir_count "$ir_file" ZONE) + $(ir_count "$ir_file" REVZONE) ))
    select_zone "$ir_file" any "Número de zona" || return 1
    if [ "$total" -le 1 ]; then
        log_warn "No se puede eliminar '$SEL_NAME': es la única zona y la configuración necesita al menos una."
        return 1
    fi
    local n_rec
    if [ "$SEL_KIND" = "fwd" ]; then
        n_rec="$(ir_count "$ir_file" ZONEREC "$SEL_IDX")"
    else
        n_rec="$(ir_count "$ir_file" REVREC "$SEL_IDX")"
    fi
    prompt_yes_no "¿Eliminar la zona '$SEL_NAME' y sus $n_rec registros?" "n" || return 1
    if [ "$PROMPT_VAL" != "true" ]; then
        log_info "Eliminación cancelada."
        return 1
    fi
    if [ "$SEL_KIND" = "fwd" ]; then
        ir_delete_tags_for_idx "$ir_file" "$SEL_IDX" ZONE ZONENS ZONEREC || return 1
    else
        ir_delete_tags_for_idx "$ir_file" "$SEL_IDX" REVZONE REVNS REVREC || return 1
    fi
    log_ok "Zona '$SEL_NAME' eliminada (sus archivos se borrarán del servidor en el próximo --apply)."
    return 0
}

# ------------------------------------------------------------------------------
# Opciones del servidor (precargadas con los valores actuales)
# ------------------------------------------------------------------------------
interactive_edit_server_advanced() {
    local ir_file="$1"
    local cur k label def

    cur="$(ir_get_list_csv "$ir_file" server.listen_on)"
    prompt_csv_list "Direcciones IPv4 de escucha (listen_on)" "${cur:-any}" is_valid_acl_entry "Entrada inválida" || return 1
    replace_ir_optlist "$ir_file" "server.listen_on" "$CSV_ITEMS"

    cur="$(ir_get_list_csv "$ir_file" server.listen_on_v6)"
    prompt_csv_list "Direcciones IPv6 de escucha (listen_on_v6)" "${cur:-none}" is_valid_acl_entry "Entrada inválida" || return 1
    replace_ir_optlist "$ir_file" "server.listen_on_v6" "$CSV_ITEMS"

    cur="$(ir_get_list_csv "$ir_file" server.allow_transfer)"
    prompt_csv_list "Servidores autorizados a transferir zonas (allow_transfer)" "${cur:-none}" is_valid_acl_entry "Entrada ACL inválida" || return 1
    replace_ir_optlist "$ir_file" "server.allow_transfer" "$CSV_ITEMS"

    cur="$(ir_get_opt "$ir_file" server.rate_limit)"
    while true; do
        prompt_read "Límite de respuestas por segundo (rate_limit, \"-\" = desactivado)" "${cur:--}" || return 1
        if [ "$PROMPT_VAL" = "-" ]; then
            remove_ir_opt "$ir_file" "server.rate_limit"
            break
        fi
        if is_valid_uint "$PROMPT_VAL" && [ "$PROMPT_VAL" -gt 0 ]; then
            replace_ir_opt "$ir_file" "server.rate_limit" "$PROMPT_VAL"
            break
        fi
        log_warn "Debe ser un entero > 0 o '-'."
    done

    cur="$(ir_get_opt "$ir_file" server.dnssec_validation)"
    while true; do
        prompt_read "Validación DNSSEC (auto | yes | no)" "${cur:-auto}" || return 1
        case "$PROMPT_VAL" in
            auto|yes|no) replace_ir_opt "$ir_file" "server.dnssec_validation" "$PROMPT_VAL"; break ;;
            *) log_warn "Debe ser 'auto', 'yes' o 'no'." ;;
        esac
    done

    printf -- '--- Registro SOA ---\n'
    cur="$(ir_get_opt "$ir_file" soa.email)"
    prompt_read "Correo SOA (ej. admin@homelab.local o hostmaster)" "${cur:-hostmaster}" || return 1
    replace_ir_opt "$ir_file" "soa.email" "$PROMPT_VAL"

    cur="$(ir_get_opt "$ir_file" soa.serial)"
    while true; do
        prompt_read "Serial SOA (auto = AAAAMMDDNN, o entero fijo)" "${cur:-auto}" || return 1
        if [ "$PROMPT_VAL" = "auto" ] || is_valid_uint "$PROMPT_VAL"; then
            replace_ir_opt "$ir_file" "soa.serial" "$PROMPT_VAL"
            break
        fi
        log_warn "Debe ser 'auto' o un entero."
    done

    for k in refresh retry expire minimum; do
        case "$k" in
            refresh) label="Refresh (s)"; def="86400" ;;
            retry)   label="Retry (s)"; def="7200" ;;
            expire)  label="Expire (s)"; def="3600000" ;;
            minimum) label="TTL negativo / minimum (s)"; def="3600" ;;
        esac
        cur="$(ir_get_opt "$ir_file" "soa.$k")"
        while true; do
            prompt_read "SOA $label" "${cur:-$def}" || return 1
            if is_valid_uint "$PROMPT_VAL"; then
                replace_ir_opt "$ir_file" "soa.$k" "$PROMPT_VAL"
                break
            fi
            log_warn "Debe ser un entero."
        done
    done
    return 0
}

interactive_edit_server() {
    local ir_file="$1"
    local ask_advanced="${2:-1}"
    local cur cur_bool new_query

    printf '\n--- Opciones del servidor BIND9 ---\n'
    printf '(Enter conserva el valor entre corchetes; "-" deja una lista vacía)\n'

    cur="$(ir_get_list_csv "$ir_file" server.forwarders)"
    prompt_csv_list "Forwarders DNS" "${cur:--}" is_valid_forwarder_ip "IP de forwarder inválida" || return 1
    replace_ir_optlist "$ir_file" "server.forwarders" "$CSV_ITEMS"

    cur="$(ir_get_opt "$ir_file" server.forward_mode)"
    while true; do
        prompt_read "Modo de forward (first | only)" "${cur:-first}" || return 1
        case "$PROMPT_VAL" in
            first|only) replace_ir_opt "$ir_file" "server.forward_mode" "$PROMPT_VAL"; break ;;
            *) log_warn "Debe ser 'first' o 'only'." ;;
        esac
    done

    cur="$(ir_get_list_csv "$ir_file" server.allow_query)"
    prompt_csv_list "Redes permitidas para consultas (allow_query)" "${cur:-localhost}" is_valid_acl_entry "Entrada ACL inválida" || return 1
    replace_ir_optlist "$ir_file" "server.allow_query" "$CSV_ITEMS"
    new_query="$(sep_to_csv "$CSV_ITEMS")"

    cur_bool="$(normalize_bool "$(ir_get_opt "$ir_file" server.recursion)" || printf 'true')"
    prompt_yes_no "¿Habilitar recursión DNS?" "$(bool_to_yn "$cur_bool")" || return 1
    replace_ir_opt "$ir_file" "server.recursion" "$PROMPT_VAL"
    if [ "$PROMPT_VAL" = "true" ]; then
        cur="$(ir_get_list_csv "$ir_file" server.allow_recursion)"
        prompt_csv_list "Redes permitidas para recursión (allow_recursion)" "${cur:-${new_query:-localhost}}" is_valid_acl_entry "Entrada ACL inválida" || return 1
        replace_ir_optlist "$ir_file" "server.allow_recursion" "$CSV_ITEMS"
    fi

    cur_bool="$(normalize_bool "$(ir_get_opt "$ir_file" server.hide_version)" || printf 'true')"
    prompt_yes_no "¿Ocultar versión de BIND9 (seguridad)?" "$(bool_to_yn "$cur_bool")" || return 1
    replace_ir_opt "$ir_file" "server.hide_version" "$PROMPT_VAL"

    if [ "$ask_advanced" -eq 1 ]; then
        prompt_yes_no "¿Editar también opciones avanzadas (listen_on, transferencias, rate_limit, DNSSEC y SOA)?" "n" || return 1
        if [ "$PROMPT_VAL" = "true" ]; then
            interactive_edit_server_advanced "$ir_file" || return 1
        fi
    fi
    log_ok "Opciones de servidor actualizadas."
    return 0
}

print_ir_summary() {
    local ir_file="$1"
    printf '\n=== Resumen actual ===\n'
    awk -F'\037' '
        $1 == "OPT" && $2 == "server.bind_dir" { bind_dir = $3 }
        $1 == "OPTLIST" && $2 == "server.forwarders" { fw = (fw == "" ? $3 : fw ", " $3) }
        $1 == "ZONE" { zo[++nz] = $2; z_dom[$2] = $3; z_ptr[$2] = $5 }
        $1 == "ZONEREC" { z_rcnt[$2]++ }
        $1 == "REVZONE" { ro[++nr] = $2; rz_sub[$2] = $3 }
        $1 == "REVREC" { rz_rcnt[$2]++ }
        END {
            printf("Directorio destino: %s\n", (bind_dir == "" ? "/etc/bind" : bind_dir))
            printf("Forwarders:         %s\n", (fw == "" ? "(ninguno)" : fw))
            printf("Zonas directas:     %d\n", nz + 0)
            for (i = 1; i <= nz; i++) {
                id = zo[i]
                printf("  - [%d] %s (%d registros, auto_ptr=%s)\n", i, z_dom[id], z_rcnt[id] + 0, (z_ptr[id] == "" ? "false" : z_ptr[id]))
            }
            if (nr > 0) {
                printf("Zonas inversas:     %d\n", nr)
                for (i = 1; i <= nr; i++) {
                    id = ro[i]
                    printf("  - [%d] %s (%d registros PTR)\n", nz + i, rz_sub[id], rz_rcnt[id] + 0)
                }
            }
        }
    ' "$ir_file"
}

# ------------------------------------------------------------------------------
# Asistente inicial guiado
# ------------------------------------------------------------------------------
interactive_wizard_new() {
    local target_file="${1:-}"
    WIZARD_DONE=0
    if [ -z "$target_file" ]; then
        prompt_read "Archivo donde guardar la configuración (YAML o JSON)" "dns_config.yaml" || return 1
        target_file="$PROMPT_VAL"
    fi
    if [ -e "$target_file" ]; then
        prompt_yes_no "El archivo '$target_file' ya existe. ¿Sobrescribirlo?" "n" || return 1
        [ "$PROMPT_VAL" = "true" ] || return 1
    fi

    ensure_detected
    detect_bind_layout

    local ir_file="$WORK_DIR/edit.ir"
    : >"$ir_file"

    printf '\n=== Asistente de nueva configuración BIND9 ===\n'
    printf 'Te iré pidiendo todo lo necesario; Enter acepta el valor entre [corchetes].\n'
    printf 'Detectado en este equipo: hostname %s, IP %s, red %s\n' \
        "$DET_HOST" "${DET_IP:-(no detectada)}" "${DET_CIDR:-(no detectada)}"

    local srv_host
    while true; do
        prompt_read "Hostname del servidor DNS" "$DET_HOST" || return 1
        srv_host="${PROMPT_VAL%.}"
        is_valid_domain "$srv_host" && break
        log_warn "Hostname inválido: '$srv_host'"
    done

    ir_add_opt "$ir_file" server.hostname "$srv_host"
    ir_add_opt "$ir_file" server.default_ttl 3600
    ir_add_opt "$ir_file" server.recursion true
    ir_add_opt "$ir_file" server.forward_mode first
    ir_add_opt "$ir_file" server.dnssec_validation auto
    ir_add_opt "$ir_file" server.hide_version true
    ir_add_opt "$ir_file" server.bind_dir "$LAYOUT_BIND_DIR"
    ir_add_opt "$ir_file" server.zones_subdir zones
    ir_add_opt "$ir_file" server.cache_dir "$LAYOUT_CACHE_DIR"
    ir_add_opt "$ir_file" server.zone_type master
    ir_add_opt "$ir_file" server.service_name auto
    ir_add_list "$ir_file" server.listen_on any
    ir_add_list "$ir_file" server.listen_on_v6 none
    ir_add_list "$ir_file" server.allow_transfer none
    ir_add_list "$ir_file" server.forwarders 1.1.1.1 8.8.8.8
    local def_acl
    def_acl="$(default_client_acl)"
    replace_ir_optlist "$ir_file" server.allow_query "$def_acl"
    replace_ir_optlist "$ir_file" server.allow_recursion "$def_acl"

    interactive_edit_server "$ir_file" 0 || return 1

    prompt_read "Correo SOA (ej. admin@homelab.local o hostmaster)" "hostmaster" || return 1
    ir_add_opt "$ir_file" soa.serial auto
    ir_add_opt "$ir_file" soa.email "$PROMPT_VAL"
    ir_add_opt "$ir_file" soa.refresh 86400
    ir_add_opt "$ir_file" soa.retry 7200
    ir_add_opt "$ir_file" soa.expire 3600000
    ir_add_opt "$ir_file" soa.minimum 3600

    # La primera zona es obligatoria; las adicionales se cancelan con Enter
    # sin perder lo ya introducido.
    interactive_add_zone "$ir_file" "$srv_host" "$DET_IP" 0 || return 1
    while true; do
        if ! prompt_yes_no "¿Quieres añadir otra zona directa?" "n"; then
            break
        fi
        [ "$PROMPT_VAL" = "true" ] || break
        interactive_add_zone "$ir_file" "$srv_host" "$DET_IP" 1 || true
    done

    if prompt_yes_no "¿Quieres añadir alguna zona inversa explícita adicional?" "n" && [ "$PROMPT_VAL" = "true" ]; then
        interactive_add_reverse_or_ptr "$ir_file" || true
    fi

    if ! save_ir_to_config "$ir_file" "$target_file"; then
        log_warn "La configuración tiene errores (ver arriba). Se guarda como borrador en '$target_file' para que la corrijas desde el menú."
        write_ir_to_config_file "$ir_file" "$target_file" || return 1
    fi
    CONFIG_FILE="$target_file"
    WIZARD_DONE=1
    return 0
}

# ------------------------------------------------------------------------------
# Acciones de despliegue desde el menú (aisladas: nunca cierran el asistente)
# ------------------------------------------------------------------------------
menu_verify() {
    local cfg="$1"
    if run_self -c "$(abs_path "$cfg")" --verify; then
        log_ok "Servicio y resolución DNS verificados."
        return 0
    fi
    log_warn "Algunas comprobaciones han fallado; revisa los [FAIL] de arriba."
    return 1
}

menu_apply() {
    local target_file="$1"
    local ir_file="$2"
    local ask_confirm="${3:-1}"
    if [ "$ask_confirm" -eq 1 ]; then
        prompt_yes_no "¿Seguro que deseas aplicar la configuración en el sistema?" "n" || return 1
        [ "$PROMPT_VAL" = "true" ] || return 1
    fi

    local sudo_flag="" bind_dir
    bind_dir="$(ir_get_opt "$ir_file" server.bind_dir)"
    bind_dir="${bind_dir:-/etc/bind}"
    if ! is_root && [ ! -w "$bind_dir" ] && [ ! -w "$(dirname "$bind_dir")" ]; then
        log_warn "Aplicar en '$bind_dir' requiere permisos de root."
        if ! command -v sudo >/dev/null 2>&1; then
            log_err "sudo no está disponible: vuelve a abrir el asistente como root."
            return 1
        fi
        prompt_yes_no "¿Re-ejecutar --apply con sudo?" "s" || return 1
        if [ "$PROMPT_VAL" != "true" ]; then
            log_warn "Aplicación cancelada."
            return 1
        fi
        sudo_flag="--sudo"
    fi

    if run_self $sudo_flag -c "$(abs_path "$target_file")" --apply; then
        prompt_yes_no "¿Comprobar ahora el estado del servicio y la resolución (dig)?" "s" || return 0
        if [ "$PROMPT_VAL" = "true" ]; then
            menu_verify "$target_file" || true
        fi
        return 0
    fi
    log_err "La aplicación ha fallado (diagnóstico arriba). El asistente sigue abierto."
    return 1
}

wizard_offer_apply() {
    local cfg="$1"
    local ir_file="$2"
    [ "$SKIP_BIND_CHECK" -eq 0 ] || return 0
    if [ -n "$(missing_bind_tools)" ]; then
        log_warn "BIND9 no está instalado en este equipo: no se puede aplicar todavía."
        log_info "Prepáralo una sola vez con: sudo $(basename "${SELF_PATH:-bind9-gen.sh}") --bootstrap"
        return 0
    fi
    printf '\n'
    prompt_yes_no "¿Aplicar ahora la configuración en el servidor (--apply)?" "s" || return 0
    if [ "$PROMPT_VAL" = "true" ]; then
        menu_apply "$cfg" "$ir_file" 0 || true
    fi
    return 0
}

interactive_tools_hint() {
    [ "$SKIP_BIND_CHECK" -eq 0 ] || return 0
    local missing
    missing="$(missing_bind_tools)"
    [ -n "$missing" ] || return 0
    log_warn "BIND9 no está instalado en este equipo (faltan: $missing)."
    if [ -t 0 ] && [ -t 1 ]; then
        prompt_yes_no "¿Preparar ahora el servidor (instalar BIND9, cortafuegos y servicio)? Solo hace falta una vez" "s" || return 0
        if [ "$PROMPT_VAL" = "true" ]; then
            if is_root; then
                run_self --bootstrap || log_warn "La preparación no se completó; puedes reintentarla con --bootstrap."
            else
                run_self --sudo --bootstrap || log_warn "La preparación no se completó; puedes reintentarla con --bootstrap."
            fi
        fi
    else
        log_info "Prepáralo una sola vez con: sudo $(basename "${SELF_PATH:-bind9-gen.sh}") --bootstrap"
    fi
    return 0
}

# ------------------------------------------------------------------------------
# Menú de gestión
# ------------------------------------------------------------------------------
interactive_menu_existing() {
    local target_file="$1"
    local ir_file="$WORK_DIR/edit.ir"
    local bak="$WORK_DIR/edit.bak"

    if ! parse_config_to_ir "$target_file" "$ir_file"; then
        log_err "No se pudo leer '$target_file'. Corrige el error indicado arriba."
        return 1
    fi
    if ! validate_config_file "$target_file"; then
        log_warn "La configuración actual tiene errores: corrígelos desde el menú antes de aplicar."
    fi

    while true; do
        print_ir_summary "$ir_file"
        printf '\n¿Qué deseas hacer con %s?\n' "$target_file"
        printf '  Zonas y registros\n'
        printf '    1) Listar zonas y registros\n'
        printf '    2) Añadir registro\n'
        printf '    3) Editar registro\n'
        printf '    4) Eliminar registro\n'
        printf '    5) Añadir zona directa\n'
        printf '    6) Añadir zona inversa o registro PTR\n'
        printf '    7) Editar zona (TTL, auto_ptr, NS)\n'
        printf '    8) Eliminar zona\n'
        printf '  Servidor\n'
        printf '    9) Opciones del servidor (forwarders, ACLs, SOA y avanzadas)\n'
        printf '  Despliegue\n'
        printf '   10) Validar configuración (--check)\n'
        printf '   11) Ver diferencias con el sistema (--diff)\n'
        printf '   12) Aplicar en el servidor (--apply)\n'
        printf '   13) Comprobar estado y resolución (dig)\n'
        printf '   14) Generar archivos en una carpeta local (-o)\n'
        printf '    0) Salir\n'

        prompt_read "Selecciona una opción" "0" || break
        local choice="$PROMPT_VAL"
        local edited

        case "$choice" in
            2|3|4|5|6|7|8|9)
                cp "$ir_file" "$bak"
                edited=1
                case "$choice" in
                    2)
                        local z_cnt
                        z_cnt="$(ir_count "$ir_file" ZONE)"
                        if select_zone "$ir_file" fwd "Número de zona [1-$z_cnt]" "1"; then
                            interactive_add_record_to_zone "$ir_file" "$SEL_IDX" "$SEL_NAME" || edited=0
                        else
                            edited=0
                        fi
                        ;;
                    3)  interactive_edit_record "$ir_file" || edited=0 ;;
                    4)  interactive_delete_record "$ir_file" || edited=0 ;;
                    5)
                        local srv_h
                        srv_h="$(ir_get_opt "$ir_file" server.hostname)"
                        ensure_detected
                        interactive_add_zone "$ir_file" "${srv_h:-ns1}" "$DET_IP" 1 || edited=0
                        ;;
                    6)  interactive_add_reverse_or_ptr "$ir_file" || edited=0 ;;
                    7)  interactive_edit_zone "$ir_file" || edited=0 ;;
                    8)  interactive_delete_zone "$ir_file" || edited=0 ;;
                    9)  interactive_edit_server "$ir_file" 1 || edited=0 ;;
                esac
                if [ "$edited" -eq 1 ]; then
                    commit_ir_change "$ir_file" "$target_file" "$bak" || true
                else
                    cp "$bak" "$ir_file"
                fi
                ;;
            1)
                print_zone_listing "$ir_file"
                ;;
            10)
                run_self -c "$target_file" --check || log_warn "La validación ha fallado (diagnóstico arriba). El asistente sigue abierto."
                ;;
            11)
                run_self -c "$target_file" --diff || log_warn "No se pudieron calcular las diferencias (diagnóstico arriba)."
                ;;
            12)
                menu_apply "$target_file" "$ir_file" 1 || true
                ;;
            13)
                menu_verify "$target_file" || true
                ;;
            14)
                prompt_read "Directorio de salida" "$OUTPUT_DIR" || continue
                OUTPUT_DIR="$PROMPT_VAL"
                run_self -c "$target_file" -o "$OUTPUT_DIR" || log_warn "La generación ha fallado (diagnóstico arriba). El asistente sigue abierto."
                ;;
            0)
                break
                ;;
            *)
                log_warn "Opción no válida: '$choice'"
                ;;
        esac
    done
    return 0
}

run_interactive() {
    interactive_tools_hint || true

    if [ -z "$CONFIG_FILE" ]; then
        CONFIG_FILE="$(default_config_path)"
    fi

    printf '=== bind9-gen v%s — Asistente Interactivo ===\n' "$VERSION"
    printf 'Archivo de estado: %s\n' "$CONFIG_FILE"

    if [ -f "$CONFIG_FILE" ]; then
        interactive_menu_existing "$CONFIG_FILE" || true
        return 0
    fi
    if [ -e "$CONFIG_FILE" ]; then
        die "'$CONFIG_FILE' existe pero no es un archivo normal."
    fi

    log_info "Todavía no hay configuración: se inicia el asistente guiado."
    WIZARD_DONE=0
    interactive_wizard_new "$CONFIG_FILE" || true
    if [ "$WIZARD_DONE" -ne 1 ]; then
        log_warn "Asistente cancelado: no se ha guardado ninguna configuración."
        return 0
    fi
    wizard_offer_apply "$CONFIG_FILE" "$WORK_DIR/edit.ir" || true
    interactive_menu_existing "$CONFIG_FILE" || true
    return 0
}


run_pipeline() {
    local cfg="$1"
    local mode="$2"
    local pipe_work
    pipe_work="$(mktemp -d)"
    local prev_work="$WORK_DIR"
    WORK_DIR="$pipe_work"

    init_defaults
    local ir_file="$WORK_DIR/config.ir"
    parse_config_to_ir "$cfg" "$ir_file" || die "No se pudo interpretar '$cfg'."
    load_ir "$ir_file"
    validate_global_options

    local stage_bind="$WORK_DIR/stage_bind"
    generate_all "$stage_bind"

    case "$mode" in
        lint)
            log_ok "Configuración válida (sintaxis y reglas DNS; sin herramientas BIND9)."
            ;;
        check)
            validate_with_bind "$stage_bind" 0
            log_ok "Validación completada sin errores."
            ;;
        diff)
            validate_with_bind "$stage_bind" 0
            show_diff "$stage_bind"
            ;;
        apply)
            apply_to_system "$stage_bind"
            ;;
        generate)
            validate_with_bind "$stage_bind" 0
            mkdir -p "$OUTPUT_DIR"
            rm -rf "${OUTPUT_DIR:?}/$SRV_ZONES_SUBDIR"
            cp -R "$stage_bind"/. "$OUTPUT_DIR/"
            log_ok "Archivos BIND9 generados en: $OUTPUT_DIR"
            if [ "$QUIET" -eq 0 ]; then
                printf '  - %s/named.conf\n' "$OUTPUT_DIR"
                printf '  - %s/named.conf.options\n' "$OUTPUT_DIR"
                printf '  - %s/named.conf.local\n' "$OUTPUT_DIR"
                printf '  - %s/%s/ (%s archivos de zona)\n' "$OUTPUT_DIR" "$SRV_ZONES_SUBDIR" "$(wc -l <"$WORK_DIR/generated_zones.ir" | tr -d ' ')"
            fi
            ;;
    esac

    rm -rf "$pipe_work"
    WORK_DIR="$prev_work"
}

# ------------------------------------------------------------------------------
# Detección del sistema y de la red del host
# ------------------------------------------------------------------------------
DETECTED=0
DET_HOST=""
DET_IP=""
DET_CIDR=""
OS_ID=""
OS_LIKE=""
OS_NAME=""
OS_FAMILY="unknown"
PKG_MGR=""
LAYOUT_BIND_DIR="/etc/bind"
LAYOUT_CACHE_DIR="/var/cache/bind"

sanitize_hostname_label() {
    local h
    h="$(to_lower "${1:-}")"
    h="${h%%.*}"
    h="$(printf '%s' "$h" | tr -c 'a-z0-9-' '-')"
    while [ "${h#-}" != "$h" ]; do
        h="${h#-}"
    done
    while [ "${h%-}" != "$h" ]; do
        h="${h%-}"
    done
    if [ "${#h}" -gt 63 ]; then
        h="$(printf '%s' "$h" | cut -c1-63)"
        while [ "${h%-}" != "$h" ]; do
            h="${h%-}"
        done
    fi
    if [ -z "$h" ]; then
        h="ns1"
    fi
    printf '%s' "$h"
}

detect_hostname() {
    local h=""
    h="$(hostname -s 2>/dev/null || true)"
    if [ -z "$h" ]; then
        h="$(hostname 2>/dev/null || true)"
    fi
    if [ -z "$h" ]; then
        h="$(uname -n 2>/dev/null || true)"
    fi
    sanitize_hostname_label "$h"
}

ipv4_to_int() {
    local old_ifs="$IFS"
    IFS='.'
    # shellcheck disable=SC2086
    set -- $1
    IFS="$old_ifs"
    printf '%s' "$(( (10#$1 << 24) + (10#$2 << 16) + (10#$3 << 8) + 10#$4 ))"
}

int_to_ipv4() {
    local n="$1"
    printf '%s.%s.%s.%s' "$(( (n >> 24) & 255 ))" "$(( (n >> 16) & 255 ))" "$(( (n >> 8) & 255 ))" "$(( n & 255 ))"
}

ipv4_network_cidr() {
    local ip="$1"
    local prefix="$2"
    local n mask
    n="$(ipv4_to_int "$ip")"
    if [ "$prefix" -eq 0 ]; then
        mask=0
    else
        mask=$(( (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF ))
    fi
    printf '%s/%s' "$(int_to_ipv4 $(( n & mask )))" "$prefix"
}

detect_primary_ipv4() {
    local addr=""
    if command -v ip >/dev/null 2>&1; then
        addr="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit } }' || true)"
        if [ -z "$addr" ]; then
            addr="$(ip -4 -o addr show scope global 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "inet") { split($(i + 1), a, "/"); print a[1]; exit } }' || true)"
        fi
    fi
    if [ -z "$addr" ] && command -v hostname >/dev/null 2>&1; then
        addr="$(hostname -I 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $i !~ /^127\./) { print $i; exit } }' || true)"
    fi
    if ! is_valid_ipv4 "$addr"; then
        addr=""
    fi
    printf '%s' "$addr"
}

detect_ipv4_prefix() {
    local addr="$1"
    local prefix=""
    if command -v ip >/dev/null 2>&1; then
        prefix="$(ip -4 -o addr show 2>/dev/null | awk -v a="$addr" '{ for (i = 1; i < NF; i++) if ($i == "inet") { split($(i + 1), p, "/"); if (p[1] == a) { print p[2]; exit } } }' || true)"
    fi
    printf '%s' "$prefix"
}

detect_network() {
    DET_HOST="$(detect_hostname)"
    DET_IP="$(detect_primary_ipv4)"
    DET_CIDR=""
    if [ -n "$DET_IP" ]; then
        local prefix
        prefix="$(detect_ipv4_prefix "$DET_IP")"
        if is_valid_uint "$prefix" && [ "$prefix" -ge 8 ] && [ "$prefix" -le 32 ]; then
            DET_CIDR="$(ipv4_network_cidr "$DET_IP" "$prefix")"
        fi
    fi
    log_debug "Red detectada: hostname=$DET_HOST ip=${DET_IP:-?} red=${DET_CIDR:-?}"
}

ensure_detected() {
    if [ "$DETECTED" -eq 1 ]; then
        return 0
    fi
    detect_network
    DETECTED=1
}

detect_os() {
    local f="${BIND9GEN_OS_RELEASE:-/etc/os-release}"
    OS_ID=""
    OS_LIKE=""
    OS_NAME=""
    if [ -r "$f" ]; then
        OS_ID="$(awk -F= '$1 == "ID" { v = $2; gsub(/"/, "", v); print tolower(v); exit }' "$f" || true)"
        OS_LIKE="$(awk -F= '$1 == "ID_LIKE" { v = $2; gsub(/"/, "", v); print tolower(v); exit }' "$f" || true)"
        OS_NAME="$(awk '/^PRETTY_NAME=/ { sub(/^PRETTY_NAME=/, ""); gsub(/"/, ""); print; exit }' "$f" || true)"
    fi
    case " $OS_ID $OS_LIKE " in
        *" debian "*|*" ubuntu "*)
            OS_FAMILY="debian"
            ;;
        *" rhel "*|*" fedora "*|*" centos "*|*" rocky "*|*" almalinux "*)
            OS_FAMILY="rhel"
            ;;
        *)
            OS_FAMILY="unknown"
            if [ -z "${BIND9GEN_OS_RELEASE:-}" ]; then
                if [ -f /etc/debian_version ]; then
                    OS_FAMILY="debian"
                elif [ -f /etc/redhat-release ]; then
                    OS_FAMILY="rhel"
                fi
            fi
            ;;
    esac

    PKG_MGR=""
    case "$OS_FAMILY" in
        debian)
            if command -v apt-get >/dev/null 2>&1; then
                PKG_MGR="apt-get"
            fi
            ;;
        rhel)
            if command -v dnf >/dev/null 2>&1; then
                PKG_MGR="dnf"
            elif command -v yum >/dev/null 2>&1; then
                PKG_MGR="yum"
            fi
            ;;
    esac
    if [ -z "$PKG_MGR" ]; then
        local pm
        for pm in apt-get dnf yum; do
            if command -v "$pm" >/dev/null 2>&1; then
                PKG_MGR="$pm"
                break
            fi
        done
    fi
    return 0
}

detect_bind_layout() {
    LAYOUT_BIND_DIR="/etc/bind"
    LAYOUT_CACHE_DIR="/var/cache/bind"
    detect_os
    if [ "$OS_FAMILY" = "rhel" ]; then
        LAYOUT_BIND_DIR="/etc/named"
        LAYOUT_CACHE_DIR="/var/named"
    elif [ ! -d /etc/bind ] && [ -d /etc/named ] && [ -f /etc/named.conf ] && [ "$OS_FAMILY" != "debian" ]; then
        LAYOUT_BIND_DIR="/etc/named"
        LAYOUT_CACHE_DIR="/var/named"
    fi
    return 0
}

missing_bind_tools() {
    local out="" t
    for t in named named-checkconf named-checkzone dig; do
        if command -v "$t" >/dev/null 2>&1; then
            continue
        fi
        if [ -x "/usr/sbin/$t" ] || [ -x "/usr/bin/$t" ]; then
            continue
        fi
        out="${out:+$out }$t"
    done
    printf '%s' "$out"
}

default_config_path() {
    if [ -n "${BIND9GEN_CONFIG:-}" ]; then
        printf '%s' "$BIND9GEN_CONFIG"
        return 0
    fi
    local etc_bind="${BIND9GEN_ETC_DIR:-/etc/bind}"
    if is_root; then
        if [ -d "$etc_bind" ]; then
            printf '%s/bind9-gen.yaml' "${etc_bind%/}"
            return 0
        fi
        if [ -z "${BIND9GEN_ETC_DIR:-}" ] && [ -d /etc/named ]; then
            printf '/etc/named/bind9-gen.yaml'
            return 0
        fi
    fi
    printf './dns_config.yaml'
}

confirm() {
    local text="$1"
    local def="${2:-s}"
    if [ "$ASSUME_YES" -eq 1 ]; then
        log_info "$text -> sí (--yes)"
        return 0
    fi
    prompt_yes_no "$text" "$def" || return 1
    [ "$PROMPT_VAL" = "true" ]
}

ensure_root_or_reexec() {
    local what="$1"
    if is_root; then
        return 0
    fi
    local self_name="${SELF_PATH:-bind9-gen.sh}"
    local cmd_hint="sudo $self_name ${ORIG_ARGS[*]+${ORIG_ARGS[*]}}"
    if [ -t 0 ] && [ -n "$SELF_PATH" ] && command -v sudo >/dev/null 2>&1; then
        log_warn "Para $what se necesitan permisos de root."
        if prompt_yes_no "¿Volver a ejecutar el comando con sudo?" "s" && [ "$PROMPT_VAL" = "true" ]; then
            exec sudo "$BASH_BIN" "$SELF_PATH" "${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}"
        fi
    fi
    die "Para $what se necesitan permisos de root. Ejecuta: $cmd_hint"
}

# ------------------------------------------------------------------------------
# Instalación como comando global (--install)
# ------------------------------------------------------------------------------
cmd_install_self() {
    local target="${BIND9GEN_INSTALL_PATH:-/usr/local/bin/bind9-gen}"
    [ -n "$SELF_PATH" ] || die "No se puede localizar este script para instalarlo (ejecútalo desde un archivo)."
    if [ "$SELF_PATH" = "$target" ]; then
        log_ok "bind9-gen ya está instalado en $target."
        return 0
    fi
    local dir
    dir="$(dirname "$target")"
    mkdir -p "$dir" 2>/dev/null || true
    if [ ! -d "$dir" ] || [ ! -w "$dir" ] || { [ -e "$target" ] && [ ! -w "$target" ]; }; then
        ensure_root_or_reexec "instalar el comando en '$target'"
        mkdir -p "$dir"
    fi
    if ! install -m 0755 "$SELF_PATH" "$target" 2>/dev/null; then
        cp "$SELF_PATH" "$target" || die "No se pudo copiar el script a '$target'."
        chmod 0755 "$target" || die "No se pudieron ajustar los permisos de '$target'."
    fi
    log_ok "Instalado como comando global: $target"
    log_info "A partir de ahora configura el DNS con: sudo $(basename "$target")"
}

# ------------------------------------------------------------------------------
# Preparación única del servidor (--bootstrap)
# ------------------------------------------------------------------------------
install_bind_packages() {
    case "$PKG_MGR" in
        apt-get)
            DEBIAN_FRONTEND=noninteractive apt-get update -q || return 1
            if DEBIAN_FRONTEND=noninteractive apt-get install -y -q bind9 bind9-utils dnsutils; then
                return 0
            fi
            log_warn "Reintentando con el paquete bind9-dnsutils..."
            DEBIAN_FRONTEND=noninteractive apt-get install -y -q bind9 bind9-utils bind9-dnsutils
            ;;
        dnf|yum)
            "$PKG_MGR" install -y bind bind-utils
            ;;
        *)
            return 1
            ;;
    esac
}

bind_packages_for() {
    case "$1" in
        apt-get) printf 'bind9 bind9-utils dnsutils' ;;
        dnf|yum) printf 'bind bind-utils' ;;
        *) printf '' ;;
    esac
}

bootstrap_packages() {
    local missing
    missing="$(missing_bind_tools)"
    if [ -z "$missing" ]; then
        log_ok "BIND9 y sus utilidades ya están instalados (named, named-checkconf, named-checkzone, dig)."
        return 0
    fi
    log_warn "Faltan herramientas de BIND9: $missing"
    [ -n "$PKG_MGR" ] || die "No se encontró apt-get, dnf ni yum: instala BIND9 manualmente y vuelve a ejecutar --bootstrap."
    local pkgs
    pkgs="$(bind_packages_for "$PKG_MGR")"
    if ! confirm "¿Instalar ahora los paquetes ($pkgs) con $PKG_MGR?" "s"; then
        log_warn "Instalación de paquetes omitida: no podrás validar ni aplicar hasta instalarlos."
        return 0
    fi
    log_info "Instalando $pkgs con $PKG_MGR..."
    install_bind_packages || die "Falló la instalación de paquetes con $PKG_MGR."
    missing="$(missing_bind_tools)"
    [ -z "$missing" ] || die "Siguen faltando herramientas tras la instalación: $missing"
    log_ok "Paquetes de BIND9 instalados correctamente."
}

bootstrap_rhel_main_conf() {
    local main_conf="/etc/named.conf"
    local dir="/etc/named"
    if [ -f "$main_conf" ] && grep -q "$dir/named.conf.local" "$main_conf" 2>/dev/null; then
        log_ok "$main_conf ya incluye la configuración gestionada por bind9-gen."
        return 0
    fi
    if ! confirm "¿Configurar $main_conf para que cargue $dir/named.conf.options y $dir/named.conf.local (se guarda copia del original)?" "s"; then
        log_warn "$main_conf no se ha modificado: named no cargará las zonas generadas hasta que lo incluyas."
        return 0
    fi
    mkdir -p "$dir/zones"
    if [ -f "$main_conf" ] && [ ! -f "$main_conf.bind9-gen.orig" ]; then
        cp -p "$main_conf" "$main_conf.bind9-gen.orig"
        log_info "Copia del original guardada en $main_conf.bind9-gen.orig"
    fi
    if [ ! -f "$dir/named.conf.options" ]; then
        {
            printf '// Marcador inicial creado por bind9-gen.sh --bootstrap (se reemplaza en --apply)\n'
            printf 'options {\n'
            printf '    directory "/var/named";\n'
            printf '    listen-on port 53 { any; };\n'
            printf '    allow-query { localhost; };\n'
            printf '    recursion yes;\n'
            printf '    allow-recursion { localhost; };\n'
            printf '};\n'
        } >"$dir/named.conf.options"
    fi
    if [ ! -f "$dir/named.conf.local" ]; then
        printf '// Zonas gestionadas por bind9-gen.sh (se reemplaza en --apply)\n' >"$dir/named.conf.local"
    fi
    {
        printf '// Gestionado por bind9-gen.sh --bootstrap (original: %s.bind9-gen.orig)\n' "$main_conf"
        printf 'include "%s/named.conf.options";\n' "$dir"
        printf 'include "%s/named.conf.local";\n' "$dir"
    } >"$main_conf"
    chown root:named "$main_conf" "$dir/named.conf.options" "$dir/named.conf.local" 2>/dev/null || true
    chmod 0640 "$main_conf" 2>/dev/null || true
    chmod 0644 "$dir/named.conf.options" "$dir/named.conf.local" 2>/dev/null || true
    if command -v restorecon >/dev/null 2>&1; then
        restorecon -R "$main_conf" "$dir" >/dev/null 2>&1 || true
    fi
    log_ok "$main_conf ahora incluye $dir/named.conf.options y $dir/named.conf.local."
}

bootstrap_firewall() {
    local ufw_state="" fwd_state=""
    if command -v ufw >/dev/null 2>&1; then
        ufw_state="$(LC_ALL=C ufw status 2>/dev/null | awk 'tolower($0) ~ /^status: active/ { print "active"; exit }' || true)"
    fi
    if [ "$ufw_state" = "active" ]; then
        log_info "Cortafuegos ufw activo."
        if confirm "¿Abrir el puerto 53 (tcp y udp) en ufw?" "s"; then
            if ufw allow 53/tcp && ufw allow 53/udp; then
                log_ok "ufw: permitidos 53/tcp y 53/udp."
            else
                log_warn "No se pudieron añadir las reglas de ufw para el puerto 53."
            fi
        fi
        return 0
    fi
    if command -v firewall-cmd >/dev/null 2>&1; then
        fwd_state="$(firewall-cmd --state 2>/dev/null || true)"
    fi
    if [ "$fwd_state" = "running" ]; then
        log_info "Cortafuegos firewalld activo."
        if confirm "¿Abrir el puerto 53 (tcp y udp) en firewalld?" "s"; then
            if firewall-cmd --permanent --add-port=53/tcp && firewall-cmd --permanent --add-port=53/udp && firewall-cmd --reload; then
                log_ok "firewalld: permitidos 53/tcp y 53/udp."
            else
                log_warn "No se pudieron añadir las reglas de firewalld para el puerto 53."
            fi
        fi
        return 0
    fi
    log_info "No hay cortafuegos activo (ufw/firewalld): no es necesario abrir puertos."
}

systemctl_usable() {
    command -v systemctl >/dev/null 2>&1 || return 1
    systemctl list-unit-files >/dev/null 2>&1
}

bootstrap_service() {
    SRV_SERVICE_NAME="auto"
    local svc
    svc="$(detect_bind_service)"
    if ! systemctl_usable; then
        log_warn "systemctl no está disponible: arranca '$svc' manualmente si hace falta."
        return 0
    fi
    local enabled active
    enabled="$(systemctl is-enabled "$svc" 2>/dev/null || true)"
    active="$(systemctl is-active "$svc" 2>/dev/null || true)"
    if [ "$enabled" = "enabled" ] && [ "$active" = "active" ]; then
        log_ok "Servicio '$svc' ya habilitado y activo."
        return 0
    fi
    log_info "Habilitando y arrancando el servicio '$svc'..."
    if systemctl enable --now "$svc"; then
        log_ok "Servicio '$svc' habilitado (systemctl enable) y activo."
    else
        log_warn "No se pudo habilitar/arrancar '$svc'. Revisa: journalctl -u $svc"
    fi
    return 0
}

cmd_bootstrap() {
    printf '\n=== Preparación única del servidor (bootstrap) ===\n'
    init_defaults
    detect_os
    log_info "Sistema detectado: ${OS_NAME:-desconocido} (familia: $OS_FAMILY, gestor de paquetes: ${PKG_MGR:-ninguno})"
    bootstrap_packages
    if [ "$OS_FAMILY" = "rhel" ]; then
        bootstrap_rhel_main_conf
    fi
    bootstrap_firewall
    bootstrap_service
    log_ok "Preparación completada. Solo es necesario hacerla una vez en esta máquina."
    return 0
}

# ------------------------------------------------------------------------------
# Verificación en vivo (--verify): servicio, puertos y resolución con dig
# ------------------------------------------------------------------------------
VERIFY_OK=0
VERIFY_FAIL=0

verify_ok() {
    VERIFY_OK=$((VERIFY_OK + 1))
    printf '  %s[OK]%s   %s\n' "$C_GREEN" "$C_RESET" "$*"
}

verify_fail() {
    VERIFY_FAIL=$((VERIFY_FAIL + 1))
    printf '  %s[FAIL]%s %s\n' "$C_RED" "$C_RESET" "$*"
}

verify_skip() {
    printf '  [SKIP] %s\n' "$*"
}

dig_short() {
    { dig @"$VERIFY_SERVER" +short +time=2 +tries=1 "$@" </dev/null 2>/dev/null || true; } | awk '!/^;;/ && NF > 0'
}

one_line() {
    if [ -z "$1" ]; then
        printf '(sin respuesta)'
    else
        printf '%s' "$1" | awk 'NF > 0 { out = (out == "" ? $0 : out " | " $0) } END { printf("%s", out) }'
    fi
}

named_process_running() {
    if command -v pgrep >/dev/null 2>&1; then
        if pgrep -x named >/dev/null 2>&1; then
            return 0
        fi
    fi
    local c comm
    for c in /proc/[0-9]*/comm; do
        [ -r "$c" ] || continue
        comm="$(cat "$c" 2>/dev/null || true)"
        if [ "$comm" = "named" ]; then
            return 0
        fi
    done
    return 1
}

verify_service() {
    local svc="$1"
    if systemctl_usable; then
        local active enabled
        active="$(systemctl is-active "$svc" 2>/dev/null || true)"
        enabled="$(systemctl is-enabled "$svc" 2>/dev/null || true)"
        if [ "$active" = "active" ]; then
            verify_ok "Servicio '$svc' activo"
        else
            verify_fail "Servicio '$svc' no activo (estado: ${active:-desconocido}). Revisa: journalctl -u $svc"
        fi
        case "$enabled" in
            enabled|alias|static)
                verify_ok "Servicio '$svc' habilitado al arranque ($enabled)"
                ;;
            *)
                verify_fail "Servicio '$svc' no habilitado al arranque (${enabled:-desconocido}). Ejecuta: sudo systemctl enable $svc"
                ;;
        esac
    else
        if named_process_running; then
            verify_ok "Proceso named en ejecución (sin systemd)"
        else
            verify_fail "No hay ningún proceso named en ejecución"
        fi
    fi
}

verify_ports() {
    local lines=""
    if command -v ss >/dev/null 2>&1; then
        lines="$(ss -lntu 2>/dev/null | awk 'NR > 1 && $5 ~ /[:.]53$/ && $5 !~ /^127\.0\.0\.5[34][:%]/ { print tolower($1) "  " $5 }' | awk '!seen[$0]++' || true)"
    elif command -v netstat >/dev/null 2>&1; then
        lines="$(netstat -lntu 2>/dev/null | awk '$4 ~ /[:.]53$/ && $4 !~ /^127\.0\.0\.5[34][:%]/ { print tolower($1) "  " $4 }' | awk '!seen[$0]++' || true)"
    else
        lines="$(awk 'FNR > 1 {
                split($2, a, ":")
                if (toupper(a[2]) == "0035" && a[1] != "3500007F" && a[1] != "3600007F") {
                    p = (FILENAME ~ /udp/ ? "udp" : "tcp")
                    print p "  " FILENAME
                }
            }' /proc/net/tcp /proc/net/udp /proc/net/tcp6 /proc/net/udp6 2>/dev/null | awk '!seen[$0]++' || true)"
    fi
    if [ -n "$lines" ]; then
        printf '%s\n' "$lines" | awk '{ print "    " $0 }'
    fi
    if printf '%s\n' "$lines" | awk '/^tcp/ { f = 1 } END { exit !f }'; then
        verify_ok "TCP/53 en escucha"
    else
        verify_fail "Ningún proceso escucha en TCP/53"
    fi
    if printf '%s\n' "$lines" | awk '/^udp/ { f = 1 } END { exit !f }'; then
        verify_ok "UDP/53 en escucha"
    else
        verify_fail "Ningún proceso escucha en UDP/53"
    fi
}

verify_wait_ready() {
    local probe="" i=0
    if [ -f "$WORK_DIR/zones.ir" ]; then
        probe="$(awk -F'\037' 'NF >= 3 { print $3; exit }' "$WORK_DIR/zones.ir" || true)"
    fi
    if [ -z "$probe" ] && [ -f "$WORK_DIR/revzones.ir" ]; then
        local first_subnet
        first_subnet="$(awk -F'\037' 'NF >= 3 { print $3; exit }' "$WORK_DIR/revzones.ir" || true)"
        if [ -n "$first_subnet" ]; then
            probe="$(subnet_to_rev_zone "$first_subnet" 2>/dev/null || true)"
        fi
    fi
    if [ -z "$probe" ]; then
        return 0
    fi
    while [ "$i" -lt 5 ]; do
        if [ -n "$(dig_short "${probe%.}" SOA)" ]; then
            return 0
        fi
        i=$((i + 1))
        sleep 1
    done
    return 0
}

owner_query_fqdn() {
    local name="$1"
    local domain="${2%.}"
    local n
    n="$(normalize_owner_in_zone "$name" "$domain")"
    case "$n" in
        @) printf '%s.' "$domain" ;;
        *.) printf '%s' "$n" ;;
        *) printf '%s.%s.' "$n" "$domain" ;;
    esac
}

target_fqdn() {
    local val="$1"
    local domain="${2%.}"
    local t
    t="$(normalize_fqdn_target "$val" "$domain")"
    case "$t" in
        *.) printf '%s' "$t" ;;
        *) printf '%s.%s.' "$t" "$domain" ;;
    esac
}

answer_matches() {
    local t="$1"
    local expected="$2"
    local ans="$3"
    [ -n "$ans" ] || return 1
    printf '%s\n' "$ans" | EXPECTED="$expected" awk -v t="$t" '
        function ip6norm(a,    pos, left, right, nl, nr, L, R, out, i, g, k, has) {
            a = tolower(a)
            pos = index(a, "::")
            has = (pos > 0)
            if (has) {
                left = substr(a, 1, pos - 1)
                right = substr(a, pos + 2)
            } else {
                left = a
                right = ""
            }
            nl = (left == "") ? 0 : split(left, L, ":")
            nr = (right == "") ? 0 : split(right, R, ":")
            out = ""
            k = 0
            for (i = 1; i <= nl; i++) {
                g = L[i]; sub(/^0+/, "", g); if (g == "") g = "0"
                out = out (k++ ? ":" : "") g
            }
            if (has) {
                for (i = 0; i < 8 - nl - nr; i++) out = out (k++ ? ":" : "") "0"
            }
            for (i = 1; i <= nr; i++) {
                g = R[i]; sub(/^0+/, "", g); if (g == "") g = "0"
                out = out (k++ ? ":" : "") g
            }
            return out
        }
        function txtnorm(s) {
            gsub(/" "/, "", s)
            sub(/^"/, "", s)
            sub(/"$/, "", s)
            gsub(/\\"/, "\"", s)
            return s
        }
        BEGIN { e = ENVIRON["EXPECTED"] }
        {
            if (t == "AAAA") {
                if (ip6norm($0) == ip6norm(e)) found = 1
            } else if (t == "TXT") {
                if (txtnorm($0) == e) found = 1
            } else if (tolower($0) == tolower(e)) {
                found = 1
            }
        }
        END { exit !found }
    '
}

check_answer() {
    local qname="$1"
    local t="$2"
    local expected="$3"
    local ans="$4"
    if answer_matches "$t" "$expected" "$ans"; then
        verify_ok "$qname $t -> $expected"
    else
        verify_fail "$qname $t: esperado '$expected', obtenido '$(one_line "$ans")'"
    fi
}

verify_record() {
    local domain="$1" name="$2" type="$3" val="$4" prio="$5" weight="$6" port="$7"
    local t qname expected
    t="$(to_upper "$type")"
    qname="$(owner_query_fqdn "$name" "$domain")"
    case "$t" in
        A|AAAA|TXT)
            expected="$val"
            ;;
        CNAME|PTR)
            expected="$(target_fqdn "$val" "$domain")"
            ;;
        NS)
            if [ "$(normalize_owner_in_zone "$name" "$domain")" != "@" ]; then
                verify_skip "$qname NS (delegación de subzona; no se comprueba)"
                return 0
            fi
            expected="$(target_fqdn "$val" "$domain")"
            ;;
        MX)
            expected="${prio:-10} $(target_fqdn "$val" "$domain")"
            ;;
        SRV)
            expected="${prio:-10} ${weight:-0} ${port} $(target_fqdn "$val" "$domain")"
            ;;
        *)
            verify_skip "$qname $t (tipo no comprobado)"
            return 0
            ;;
    esac
    check_answer "$qname" "$t" "$expected" "$(dig_short "$qname" "$t")"
}

verify_forward_zones() {
    local ptr_file="$WORK_DIR/verify_ptr.txt"
    [ -f "$ptr_file" ] || : >"$ptr_file"
    : >"$WORK_DIR/verify_primary.txt"
    [ -f "$WORK_DIR/zones.ir" ] || return 0

    local primary=""
    local _ z_idx domain z_ttl auto_ptr
    while IFS="$IR_SEP" read -r _ z_idx domain z_ttl auto_ptr || [ -n "$z_idx" ]; do
        [ -n "$domain" ] || continue
        domain="${domain%.}"
        if [ -z "$primary" ]; then
            primary="$domain"
        fi
        auto_ptr="$(normalize_bool "${auto_ptr:-false}" || printf 'false')"
        printf '  Zona %s\n' "$domain"

        local soa
        soa="$(dig_short "$domain" SOA)"
        if [ -n "$soa" ]; then
            verify_ok "$domain SOA (serial $(printf '%s\n' "$soa" | awk 'NR == 1 { print $3 }'))"
        else
            verify_fail "$domain SOA sin respuesta: la zona no está cargada o el servidor no responde"
        fi

        local ns_file="$WORK_DIR/verify_ns_${z_idx}.txt"
        : >"$ns_file"
        if [ -f "$WORK_DIR/zonens.ir" ]; then
            awk -F'\037' -v idx="$z_idx" -v s="$IR_SEP" '$2 == idx { print $3 s $4 }' "$WORK_DIR/zonens.ir" >"$ns_file"
        fi
        if [ ! -s "$ns_file" ]; then
            printf '%s.%s%s\n' "$SRV_HOSTNAME" "$domain" "$IR_SEP" >"$ns_file"
        fi

        local ns_answer ns_name ns_ip ns_fqdn
        ns_answer="$(dig_short "$domain" NS)"
        while IFS="$IR_SEP" read -r ns_name ns_ip || [ -n "$ns_name" ]; do
            [ -n "$ns_name" ] || continue
            ns_fqdn="$(owner_to_fqdn "$ns_name" "$domain")"
            check_answer "$domain." NS "$ns_fqdn" "$ns_answer"
            if [ -n "$ns_ip" ]; then
                case "$ns_fqdn" in
                    *."$domain".|"$domain".)
                        check_answer "$ns_fqdn" A "$ns_ip" "$(dig_short "$ns_fqdn" A)"
                        if [ "$auto_ptr" = "true" ]; then
                            printf '%s|%s\n' "$ns_ip" "$ns_fqdn" >>"$ptr_file"
                        fi
                        ;;
                esac
            fi
        done <"$ns_file"

        if [ -f "$WORK_DIR/zonerec.ir" ]; then
            local rec_file="$WORK_DIR/verify_rec_${z_idx}.txt"
            awk -F'\037' -v idx="$z_idx" '$2 == idx' "$WORK_DIR/zonerec.ir" >"$rec_file"
            local r_z r_name r_type r_val r_prio r_weight r_port r_ttl r_ptr rp
            while IFS="$IR_SEP" read -r _ r_z r_name r_type r_val r_prio r_weight r_port r_ttl r_ptr || [ -n "$r_z" ]; do
                [ -n "$r_name" ] || continue
                verify_record "$domain" "$r_name" "$r_type" "$r_val" "$r_prio" "$r_weight" "$r_port"
                if [ "$(to_upper "$r_type")" = "A" ] && [ "$auto_ptr" = "true" ]; then
                    rp="$(normalize_bool "${r_ptr:-true}" || printf 'true')"
                    if [ "$rp" = "true" ]; then
                        printf '%s|%s\n' "$r_val" "$(owner_to_fqdn "$r_name" "$domain")" >>"$ptr_file"
                    fi
                fi
            done <"$rec_file"
        fi
    done <"$WORK_DIR/zones.ir"

    printf '%s\n' "$primary" >"$WORK_DIR/verify_primary.txt"
}

ptr_matches() {
    local ip="$1"
    local ans="$2"
    local exp_file="$3"
    [ -n "$ans" ] || return 1
    ANS="$ans" awk -F'|' -v ip="$ip" '
        BEGIN {
            n = split(tolower(ENVIRON["ANS"]), a, "\n")
            for (i = 1; i <= n; i++) if (a[i] != "") got[a[i]] = 1
        }
        $1 == ip && (tolower($2) in got) { found = 1 }
        END { exit !found }
    ' "$exp_file"
}

verify_reverse_zones() {
    local ptr_file="$WORK_DIR/verify_ptr.txt"
    [ -f "$ptr_file" ] || : >"$ptr_file"
    local primary=""
    if [ -f "$WORK_DIR/verify_primary.txt" ]; then
        primary="$(awk 'NF > 0 { print; exit }' "$WORK_DIR/verify_primary.txt" || true)"
    fi

    if [ -f "$WORK_DIR/revzones.ir" ]; then
        local _ rz_idx subnet rz_ttl rev
        while IFS="$IR_SEP" read -r _ rz_idx subnet rz_ttl || [ -n "$rz_idx" ]; do
            [ -n "$subnet" ] || continue
            rev="$(subnet_to_rev_zone "$subnet")"
            printf '  Zona inversa %s (%s)\n' "$rev" "$subnet"
            if [ -n "$(dig_short "$rev" SOA)" ]; then
                verify_ok "$rev SOA"
            else
                verify_fail "$rev SOA sin respuesta: la zona inversa no está cargada"
            fi
            if [ -f "$WORK_DIR/revrec.ir" ]; then
                local rr_file="$WORK_DIR/verify_revrec_${rz_idx}.txt"
                awk -F'\037' -v idx="$rz_idx" '$2 == idx' "$WORK_DIR/revrec.ir" >"$rr_file"
                local idx ip val r_ttl fq
                while IFS="$IR_SEP" read -r _ idx ip val r_ttl || [ -n "$idx" ]; do
                    [ -n "$ip" ] || continue
                    if [ -n "$primary" ]; then
                        fq="$(owner_to_fqdn "$val" "$primary")"
                    else
                        fq="$(normalize_fqdn_target "$val")"
                    fi
                    printf '%s|%s\n' "$ip" "$fq" >>"$ptr_file"
                done <"$rr_file"
            fi
        done <"$WORK_DIR/revzones.ir"
    fi

    [ -s "$ptr_file" ] || return 0
    printf '  Registros PTR (resolución inversa)\n'
    local ips_file="$WORK_DIR/verify_ptr_ips.txt"
    awk -F'|' 'NF >= 2 && !seen[$1]++ { print $1 }' "$ptr_file" >"$ips_file"
    local ip expected ans
    while IFS= read -r ip || [ -n "$ip" ]; do
        [ -n "$ip" ] || continue
        expected="$(awk -F'|' -v ip="$ip" '$1 == ip && !seen[$2]++ { out = (out == "" ? $2 : out " o " $2) } END { print out }' "$ptr_file")"
        ans="$(dig_short -x "$ip")"
        if ptr_matches "$ip" "$ans" "$ptr_file"; then
            verify_ok "-x $ip PTR -> $(printf '%s\n' "$ans" | awk 'NF > 0 { print; exit }')"
        else
            verify_fail "-x $ip PTR: esperado '$expected', obtenido '$(one_line "$ans")'"
        fi
    done <"$ips_file"
}

cmd_verify() {
    local cfg="$1"
    init_defaults
    local ir_file="$WORK_DIR/verify.ir"
    parse_config_to_ir "$cfg" "$ir_file" || die "No se pudo interpretar '$cfg'."
    load_ir "$ir_file"
    validate_global_options

    VERIFY_OK=0
    VERIFY_FAIL=0
    : >"$WORK_DIR/verify_ptr.txt"

    printf '=== Comprobación en vivo del servidor DNS (%s) ===\n' "$cfg"
    printf '\n[Servicio]\n'
    verify_service "$(detect_bind_service)"
    printf '\n[Puertos en escucha]\n'
    verify_ports
    printf '\n[Resolución: dig @%s]\n' "$VERIFY_SERVER"
    if command -v dig >/dev/null 2>&1; then
        verify_wait_ready
        verify_forward_zones
        verify_reverse_zones
    else
        verify_fail "dig no está instalado (paquete dnsutils / bind-utils; ejecuta --bootstrap)"
    fi
    printf '\nResultado: %d OK, %d FAIL\n' "$VERIFY_OK" "$VERIFY_FAIL"
    if [ "$VERIFY_FAIL" -gt 0 ]; then
        return 1
    fi
    return 0
}

# ------------------------------------------------------------------------------
# Parseo de argumentos y flujo principal
# ------------------------------------------------------------------------------
ORIG_ARGS=()

next_step_hint() {
    local installed="${BIND9GEN_INSTALL_PATH:-/usr/local/bin/bind9-gen}"
    if [ -x "$installed" ]; then
        printf 'sudo %s' "$(basename "$installed")"
    elif [ -n "$SELF_PATH" ]; then
        printf 'sudo %s' "$SELF_PATH"
    else
        printf 'sudo ./bind9-gen.sh'
    fi
}

main() {
    local init_target=""
    ORIG_ARGS=("$@")
    if [ "$#" -eq 0 ]; then
        MODE="interactive"
        MODE_EXPLICIT=1
    fi

    while [ "$#" -gt 0 ]; do
        case "$1" in
            -i|--interactive)
                MODE="interactive"
                MODE_EXPLICIT=1
                shift
                ;;
            -c|--config)
                [ "$#" -ge 2 ] || die "Falta el argumento para $1"
                CONFIG_FILE="$2"
                shift 2
                ;;
            -o|--output)
                [ "$#" -ge 2 ] || die "Falta el argumento para $1"
                OUTPUT_DIR="$2"
                shift 2
                ;;
            --check)
                MODE="check"
                MODE_EXPLICIT=1
                shift
                ;;
            --diff)
                MODE="diff"
                MODE_EXPLICIT=1
                shift
                ;;
            --apply)
                MODE="apply"
                MODE_EXPLICIT=1
                shift
                ;;
            --verify)
                MODE="verify"
                MODE_EXPLICIT=1
                shift
                ;;
            --lint)
                MODE="lint"
                MODE_EXPLICIT=1
                shift
                ;;
            --init)
                MODE="init"
                MODE_EXPLICIT=1
                if [ "$#" -ge 2 ] && [ "${2#-}" = "$2" ]; then
                    init_target="$2"
                    shift 2
                else
                    shift
                fi
                ;;
            --install)
                DO_INSTALL=1
                shift
                ;;
            --bootstrap)
                DO_BOOTSTRAP=1
                shift
                ;;
            -y|--yes)
                ASSUME_YES=1
                shift
                ;;
            --no-backup)
                NO_BACKUP=1
                shift
                ;;
            --overwrite-main-conf)
                OVERWRITE_MAIN_CONF=1
                shift
                ;;
            --skip-bind-check)
                SKIP_BIND_CHECK=1
                shift
                ;;
            -v|--verbose)
                VERBOSE=1
                shift
                ;;
            -q|--quiet)
                QUIET=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            --version)
                printf 'bind9-gen.sh v%s\n' "$VERSION"
                exit 0
                ;;
            *)
                die "Opción desconocida: '$1'. Usa --help para ver las opciones."
                ;;
        esac
    done

    if [ "$DO_INSTALL" -eq 1 ] || [ "$DO_BOOTSTRAP" -eq 1 ]; then
        if [ "$DO_BOOTSTRAP" -eq 1 ]; then
            ensure_root_or_reexec "preparar el servidor (--bootstrap)"
        fi
        if [ "$DO_INSTALL" -eq 1 ]; then
            cmd_install_self
        fi
        if [ "$DO_BOOTSTRAP" -eq 1 ]; then
            cmd_bootstrap
        fi
        if [ "$MODE_EXPLICIT" -eq 0 ]; then
            printf '\n'
            log_info "Siguiente paso (configuración del DNS, asistente interactivo): $(next_step_hint)"
            exit 0
        fi
    fi

    if [ "$MODE" = "init" ]; then
        cmd_init "$init_target"
        exit 0
    fi

    WORK_DIR="$(mktemp -d)"

    if [ "$MODE" = "interactive" ]; then
        run_interactive
        exit 0
    fi

    if [ -z "$CONFIG_FILE" ]; then
        CONFIG_FILE="$(default_config_path)"
        if [ ! -f "$CONFIG_FILE" ]; then
            # El archivo por defecto depende de ser root: la pista debe usar el mismo modo
            local hint_cmd
            hint_cmd="$(basename "${SELF_PATH:-bind9-gen.sh}")"
            if is_root; then
                hint_cmd="sudo $hint_cmd"
            else
                hint_cmd="$hint_cmd -i"
            fi
            die "No se indicó -c y no existe el archivo de estado por defecto '$CONFIG_FILE'. Créalo con el asistente: $hint_cmd"
        fi
        log_info "Usando archivo de estado por defecto: $CONFIG_FILE"
    fi
    [ -f "$CONFIG_FILE" ] || die "No se encuentra el archivo de configuración: '$CONFIG_FILE'"

    if [ "$MODE" = "verify" ]; then
        cmd_verify "$CONFIG_FILE"
        exit 0
    fi

    case "$(to_lower "$CONFIG_FILE")" in
        *.json) log_info "Leyendo configuración JSON: $CONFIG_FILE" ;;
        *)      log_info "Leyendo configuración YAML: $CONFIG_FILE" ;;
    esac

    run_pipeline "$CONFIG_FILE" "$MODE"

    if [ "$MODE" = "apply" ]; then
        log_info "Comprueba el servicio y la resolución con: $(basename "${SELF_PATH:-bind9-gen.sh}") -c $CONFIG_FILE --verify"
    fi
}

main "$@"
