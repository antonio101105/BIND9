# bind9-gen — Generador IaC declarativo para BIND9

Herramienta en **Bash puro** (Bash 3.2+ y `awk` POSIX, sin dependencias externas para YAML) para montar, configurar y administrar un servidor **BIND9** completo: genera, valida y despliega `named.conf.options`, `named.conf.local` y las zonas directas e inversas a partir de un único archivo declarativo **YAML o JSON**.

Pensado para **máquinas virtuales** (Debian/Ubuntu y RHEL/Rocky con `systemd`), con un **asistente interactivo** que lo pregunta todo (no hace falta abrir ni editar ningún archivo) y un entorno de **pruebas E2E en Docker** contra un BIND9 real.

---

## Despliegue en una VM limpia (un solo paso)

**1. Preparación única de la máquina** (instala el comando y BIND9; solo se hace una vez):
```bash
git clone https://github.com/antonio101105/BIND9.git && cd BIND9 && sudo ./bind9-gen.sh --install --bootstrap
```
- `--install` copia el script a `/usr/local/bin/bind9-gen`.
- `--bootstrap` detecta la distribución y el gestor de paquetes (`apt` / `dnf` / `yum`), instala lo que falte (`bind9 bind9-utils dnsutils` en Debian/Ubuntu, `bind bind-utils` en RHEL/Rocky), ofrece abrir `53/tcp` y `53/udp` si `ufw` o `firewalld` están activos y deja el servicio (`named` / `bind9`) habilitado y arrancado. Si todo está ya instalado, no cambia nada.

**2. Configuración del DNS** (tantas veces como quieras):
```bash
sudo bind9-gen
```
La primera vez se abre el **asistente guiado**: detecta el hostname, la IPv4 principal y la subred del equipo y las propone como valores por defecto (hostname, IP del NS, `allow_query`, `allow_recursion`). En `allow_query` y `allow_recursion` propone `localhost`, la subred detectada y además `10.0.0.0/16`, la red de los clientes que llegan a través del router del laboratorio (configurable con `BIND9GEN_CLIENT_NETS`). Pregunta forwarders, ACLs, correo SOA, dominio, registros y zonas inversas, guarda el estado en `/etc/bind/bind9-gen.yaml` y ofrece **aplicar** y **comprobar la resolución con `dig`** al terminar. Las siguientes veces abre directamente el **menú de gestión**.

---

## Asistente y menú de gestión

Si se ejecuta sin `-c`, se usa un **archivo de estado por defecto**:

| Situación | Archivo de estado |
|---|---|
| Ejecutado como root y existe `/etc/bind` | `/etc/bind/bind9-gen.yaml` |
| En cualquier otro caso | `./dns_config.yaml` |

Si el archivo existe se abre el menú; si no, el asistente inicial. Con `-c archivo` (o `-i -c archivo`) se trabaja sobre otro archivo.

Opciones del menú (cada cambio se valida con todas las reglas DNS/RFC antes de guardarse; si no es válido se descarta y el archivo no se modifica):

| Opción | Acción |
|---|---|
| `1` | Listar zonas directas, inversas y todos sus registros con índice numérico |
| `2` | Añadir registro (`A`, `AAAA`, `CNAME`, `MX`, `TXT`, `SRV`, `NS`, `PTR`) a una zona directa |
| `3` | Editar un registro (los valores actuales se proponen por defecto) |
| `4` | Eliminar un registro (con confirmación) |
| `5` | Añadir zona directa |
| `6` | Añadir zona inversa o registro `PTR` |
| `7` | Editar una zona (TTL, `auto_ptr`, servidores NS) |
| `8` | Eliminar una zona completa (con confirmación) |
| `9` | Opciones del servidor con los valores actuales precargados: forwarders, ACLs, recursión y, opcionalmente, `listen_on`, `allow_transfer`, `rate_limit`, DNSSEC y SOA |
| `10` | Validar (`--check`) |
| `11` | Ver diferencias con el sistema (`--diff`) |
| `12` | Aplicar en el servidor (`--apply`); si no eres root, ofrece repetirlo con `sudo` |
| `13` | Comprobar estado y probar resolución (`dig`) |
| `14` | Generar archivos en una carpeta local (`-o`) |
| `0` | Salir |

Los errores de `--check`, `--diff` o `--apply` lanzados desde el menú muestran el diagnóstico y **vuelven al menú** sin cerrar el asistente. Tras cada `--apply` se ofrece la comprobación en vivo.

En las altas, dejar vacío el nombre (dominio de una zona adicional, registro, subred inversa o IP del `PTR`) y pulsar Enter cancela o termina esa alta sin perder lo ya introducido.

---

## Comprobación en vivo (`--verify`)

```bash
sudo bind9-gen --verify          # usa el archivo de estado por defecto
./bind9-gen.sh -c dns_config.yaml --verify
```
Muestra el estado del servicio (`named` / `bind9`), los puertos 53 en escucha y lanza `dig @127.0.0.1` sobre todos los registros configurados (directos, glue de NS y `PTR` inversos, incluidos los generados con `auto_ptr`), marcando cada uno como `OK` o `FAIL`. Devuelve código `1` si algo falla.

---

## Uso no interactivo

### Crear una plantilla inicial
```bash
./bind9-gen.sh --init dns_config.yaml
```

### Generar archivos localmente (sin tocar el sistema)
```bash
./bind9-gen.sh -c examples/dns_config.yaml -o ./build
```

### Validar sintaxis y zonas con BIND9
```bash
./bind9-gen.sh -c examples/dns_config.yaml --check
```
*(Sin `bind9-utils` el script avisa; en generación local puedes pasar `--skip-bind-check`. En `--apply` la validación con `named-checkconf` y `named-checkzone` es obligatoria).*

### Previsualizar y aplicar en el servidor
```bash
./bind9-gen.sh -c dns_config.yaml --diff
sudo ./bind9-gen.sh -c dns_config.yaml --apply
```

Qué hace `--apply` automáticamente:
1. Valida toda la configuración en un chroot temporal con `named-checkconf -z` y `named-checkzone`.
2. Crea un backup con marca temporal en `/var/backups/bind9-YYYYMMDD-HHMMSS`.
3. Elimina archivos de zona obsoletos que hubieran sido generados previamente por `bind9-gen.sh`.
4. Copia `named.conf.options`, `named.conf.local` y `zones/db.*` con permisos `root:bind` (`0644`/`0755`).
5. Mantiene el serial SOA si la zona no ha cambiado (idempotencia) y lo incrementa (`YYYYMMDDNN`) solo cuando hay cambios reales.
6. Ejecuta `named-checkconf -z` sobre el `named.conf` activo y recarga con `rndc reload` / `systemctl reload`.
7. Si falla la verificación o la recarga, **revierte automáticamente** desde el backup.

---

## Opciones de línea de comandos

| Opción | Descripción |
|---|---|
| `-i`, `--interactive` | Asistente/menú interactivo (también sin argumentos) |
| `-c`, `--config <archivo>` | Archivo YAML o JSON (sin `-c`: archivo de estado por defecto) |
| `-o`, `--output <dir>` | Directorio de salida local (por defecto `./out`) |
| `--check` | Genera en temporal y valida con BIND9 sin escribir |
| `--diff` | Diferencias entre lo generado y el sistema |
| `--apply` | Valida, hace backup, despliega y recarga (requiere root) |
| `--verify` | Estado del servicio, puertos y resolución con `dig` (OK/FAIL) |
| `--init [archivo]` | Crea una plantilla `dns_config.yaml` |
| `--install` | Instala el script como `/usr/local/bin/bind9-gen` |
| `--bootstrap` | Preparación única: paquetes BIND9, cortafuegos y servicio |
| `-y`, `--yes` | Responde "sí" a las preguntas de `--install` / `--bootstrap` |
| `--no-backup` | No crear backup en `--apply` (no recomendado) |
| `--overwrite-main-conf` | Sobrescribir también el `named.conf` principal en `--apply` |
| `--skip-bind-check` | Permite generar sin `named-checkconf` / `named-checkzone` |
| `-v`, `--verbose` / `-q`, `--quiet` | Más / menos salida |
| `-h`, `--help` / `--version` | Ayuda / versión |

`--install` y `--bootstrap` pueden combinarse; sin otra acción terminan indicando el siguiente paso (`sudo bind9-gen`). Si se lanzan sin ser root desde una terminal, ofrecen repetirse con `sudo`.

### Variables de entorno (avanzado)

| Variable | Uso |
|---|---|
| `BIND9GEN_CONFIG` | Ruta del archivo de estado por defecto (en lugar de la detección automática) |
| `BIND9GEN_ETC_DIR` | Directorio en lugar de `/etc/bind` para el estado por defecto como root |
| `BIND9GEN_INSTALL_PATH` | Destino de `--install` (por defecto `/usr/local/bin/bind9-gen`) |
| `BIND9GEN_OS_RELEASE` | Archivo `os-release` alternativo para la detección de la distribución |
| `BIND9GEN_DNS_SERVER` | Servidor consultado por `--verify` (por defecto `127.0.0.1`) |
| `BIND9GEN_CLIENT_NETS` | Redes que el asistente añade por defecto a `allow_query` y `allow_recursion`, separadas por comas (por defecto `10.0.0.0/16`; `BIND9GEN_CLIENT_NETS=` no añade ninguna) |

---

## Notas para RHEL / Rocky

- `--bootstrap` instala `bind` y `bind-utils` con `dnf` (o `yum`) y abre el puerto 53 en `firewalld`.
- BIND en RHEL lee `/etc/named.conf`. `--bootstrap` guarda el original en `/etc/named.conf.bind9-gen.orig` y lo sustituye por uno que incluye `/etc/named/named.conf.options` y `/etc/named/named.conf.local`, que son los archivos que gestiona `bind9-gen`.
- El asistente propone `bind_dir: /etc/named` y `cache_dir: /var/named`, y el archivo de estado por defecto es `/etc/named/bind9-gen.yaml`. Tras copiar los archivos se aplica `restorecon` si SELinux está disponible.

---

## Pruebas

Pruebas locales (sin Docker): cubren generación, validación, asistente, CRUD interactivo (listar, editar, borrar), precarga de valores, autodetección de red con mocks, errores no fatales, `--verify`, `--install` y `--bootstrap` simulados:
```bash
bash tests/run_tests.sh
```

Pruebas E2E con BIND9 real y `dig` (requiere el daemon de Docker en ejecución):
```bash
./tests/test_docker.sh
```
Construye una imagen `debian:12` con `bind9`, `bind9-utils`, `dnsutils`, `iproute2` y `procps`; ejecuta las pruebas locales; aplica `examples/dns_config.yaml` con `--apply` y verifica con `dig` registros `A`, `AAAA`, `CNAME`, `MX`, `TXT`, `SRV` y `PTR`; después instala el comando (`--install`), comprueba `--bootstrap`, recorre el asistente de primer arranque como root (estado en `/etc/bind/bind9-gen.yaml`), edita y borra registros desde el menú, aplica y termina con `bind9-gen --verify` sin fallos.

---

## Estructura del proyecto

- [`bind9-gen.sh`](bind9-gen.sh) — Script principal.
- [`examples/dns_config.yaml`](examples/dns_config.yaml) — Ejemplo completo en YAML.
- [`examples/dns_config.json`](examples/dns_config.json) — Ejemplo equivalente en JSON (usa `jq` o `python3`).
- [`docker/Dockerfile.test`](docker/Dockerfile.test) y [`docker/docker-compose.yml`](docker/docker-compose.yml) — Contenedor Debian + BIND9 real para pruebas aisladas.
- [`tests/run_tests.sh`](tests/run_tests.sh) — Pruebas unitarias y funcionales.
- [`tests/test_docker.sh`](tests/test_docker.sh) y [`tests/docker_e2e.sh`](tests/docker_e2e.sh) — Pruebas E2E con `named` activo y consultas reales vía `dig`.

---

## Esquema de configuración (`dns_config.yaml`)

- **`server`**: `hostname`, `default_ttl`, `listen_on`, `listen_on_v6`, `recursion`, `allow_query`, `allow_recursion`, `allow_transfer`, `forwarders`, `forward_mode` (`first` | `only`), `dnssec_validation` (`auto` | `yes` | `no`), `hide_version`, `rate_limit`, `bind_dir` (`/etc/bind`), `zones_subdir` (`zones`), `cache_dir` (`/var/cache/bind`), `zone_type` (`master` | `primary`), `service_name` (`auto` | `bind9` | `named`).
- **`soa`**: `serial` (`auto` o entero), `email`, `refresh`, `retry`, `expire`, `minimum`.
- **`zones`**: Lista de zonas directas con `domain`, `ttl`, `auto_ptr` (`true`/`false`), `ns` (nombre + IP opcional para registro glue automático) y `records` (`A`, `AAAA`, `CNAME`, `MX`, `TXT`, `SRV`, `NS`, `PTR`, con `ttl` y `ptr` opcionales por registro).
- **`reverse_zones`**: Zonas inversas explícitas (`/8`, `/16` o `/24`) con `subnet`, `ttl`, `ns` y `records` (`ip`, `value`, `ttl`). Si `auto_ptr: true` coincide con una subred declarada, los registros se combinan automáticamente sin duplicados.
