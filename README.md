# bind9-gen — Generador IaC declarativo para BIND9

Herramienta en **Bash puro** (sin dependencias externas para YAML) diseñada para generar, validar y desplegar configuraciones completas de **BIND9** (`named.conf.options`, `named.conf.local`, zonas directas e inversas) a partir de un único archivo declarativo **YAML o JSON**.

Pensado para **máquinas virtuales en producción** (Debian/Ubuntu/RHEL con `systemd` y `/etc/bind`), con entorno de **pruebas E2E en Docker** contra un servidor BIND9 real.

---

## Estructura del proyecto

- [`bind9-gen.sh`](bind9-gen.sh) — Script principal (Bash 3.2+ y `awk` POSIX).
- [`examples/dns_config.yaml`](examples/dns_config.yaml) — Ejemplo completo en formato YAML.
- [`examples/dns_config.json`](examples/dns_config.json) — Ejemplo equivalente en formato JSON (usa `jq` o `python3` si está disponible).
- [`docker/Dockerfile.test`](docker/Dockerfile.test) y [`docker/docker-compose.yml`](docker/docker-compose.yml) — Contenedor Debian + BIND9 real para pruebas aisladas.
- [`tests/run_tests.sh`](tests/run_tests.sh) — Batería de pruebas unitarias y funcionales.
- [`tests/test_docker.sh`](tests/test_docker.sh) y [`tests/docker_e2e.sh`](tests/docker_e2e.sh) — Pruebas E2E con `named` activo y consultas reales vía `dig`.

---

## Inicio rápido

### 0. Modo interactivo (crear y editar configuraciones paso a paso)
Ejecuta el script sin argumentos o con `-i` / `--interactive`:
```bash
./bind9-gen.sh
# o directamente sobre un archivo existente para añadir zonas/registros:
./bind9-gen.sh -i -c dns_config.yaml
```
El asistente interactivo permite crear una configuración desde cero, añadir registros (`A`, `AAAA`, `CNAME`, `MX`, `TXT`, `SRV`, `NS`) a zonas existentes, añadir zonas directas o inversas (`PTR`), modificar forwarders/ACLs, validar cada entrada en el acto antes de guardarla en el YAML/JSON y ejecutar `--check`, `--diff` o `--apply` desde el mismo menú.

### 1. Crear una plantilla inicial (modo no interactivo)
```bash
./bind9-gen.sh --init dns_config.yaml
```

### 2. Generar archivos localmente (sin tocar el sistema)
```bash
./bind9-gen.sh -c examples/dns_config.yaml -o ./build
```

### 3. Validar sintaxis y zonas con BIND9
```bash
./bind9-gen.sh -c examples/dns_config.yaml --check
```
*(Si estás en un equipo sin `bind9-utils`, el script avisará o puedes pasar `--skip-bind-check` en generación local; en `--apply` la validación con `named-checkconf` y `named-checkzone` es obligatoria).*

---

## Despliegue en Máquinas Virtuales (Producción)

En la VM con BIND9 instalado (`sudo apt install bind9 bind9-utils dnsutils`):

1. **Previsualizar diferencias** respecto a `/etc/bind`:
   ```bash
   ./bind9-gen.sh -c dns_config.yaml --diff
   ```
2. **Validar, respaldar, aplicar y recargar** de forma segura:
   ```bash
   sudo ./bind9-gen.sh -c dns_config.yaml --apply
   ```

Qué hace `--apply` automáticamente:
1. Valida toda la configuración en un chroot temporal con `named-checkconf -z` y `named-checkzone`.
2. Crea un backup con marca temporal en `/var/backups/bind9-YYYYMMDD-HHMMSS`.
3. Elimina archivos de zona obsoletos que hubieran sido generados previamente por `bind9-gen.sh`.
4. Copia `named.conf.options`, `named.conf.local` y `zones/db.*` con permisos `root:bind` (`0644`/`0755`).
5. Mantiene el serial SOA si la zona no ha cambiado (idempotencia) y lo incrementa (`YYYYMMDDNN`) solo cuando hay cambios reales.
6. Ejecuta `named-checkconf -z` sobre `/etc/bind/named.conf` y recarga con `rndc reload` / `systemctl reload`.
7. Si falla la verificación o la recarga, **revierte automáticamente** desde el backup.

---

## Pruebas con Docker (BIND9 real + `dig`)

Con el daemon de Docker en ejecución:
```bash
./tests/test_docker.sh
```
Este comando construye una imagen `debian:12` con `bind9`, `bind9-utils` y `dnsutils`, ejecuta las pruebas unitarias, aplica `examples/dns_config.yaml` con `--apply`, arranca `named` y verifica con `dig` registros `A`, `AAAA`, `CNAME`, `MX`, `TXT`, `SRV` y `PTR` inversos.

Para ejecutar solo las pruebas locales sin Docker:
```bash
./tests/run_tests.sh
```

---

## Esquema de configuración (`dns_config.yaml`)

- **`server`**: `hostname`, `default_ttl`, `listen_on`, `listen_on_v6`, `recursion`, `allow_query`, `allow_recursion`, `allow_transfer`, `forwarders`, `forward_mode` (`first` | `only`), `dnssec_validation` (`auto` | `yes` | `no`), `hide_version`, `rate_limit`, `bind_dir` (`/etc/bind`), `zones_subdir` (`zones`), `cache_dir` (`/var/cache/bind`), `zone_type` (`master` | `primary`), `service_name` (`auto` | `bind9` | `named`).
- **`soa`**: `serial` (`auto` o entero), `email`, `refresh`, `retry`, `expire`, `minimum`.
- **`zones`**: Lista de zonas directas con `domain`, `ttl`, `auto_ptr` (`true`/`false`), `ns` (nombre + IP opcional para registro glue automático) y `records` (`A`, `AAAA`, `CNAME`, `MX`, `TXT`, `SRV`, `NS`, `PTR`, con `ttl` y `ptr` opcionales por registro).
- **`reverse_zones`**: Zonas inversas explícitas (`/8`, `/16` o `/24`) con `subnet`, `ttl`, `ns` y `records` (`ip`, `value`, `ttl`). Si `auto_ptr: true` coincide con una subred declarada, los registros se combinan automáticamente sin duplicados.
