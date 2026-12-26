# Infraestructura compartida de desarrollo

La infraestructura local se divide por responsabilidad en cuatro archivos Compose (`compose.postgres.yaml` para PostgreSQL, exporter y pgAdmin; `compose.redis.yaml` para Redis, exporter y RedisInsight; `compose.nats.yaml` para NATS JetStream, NATS Exporter y Surveyor; `compose.yaml` para observabilidad). **Estado del checkout (2026-12-25, `b54c646`):** solo `compose.yaml` de observabilidad está materializado en este checkout; los archivos `compose.postgres.yaml`, `compose.redis.yaml` y `compose.nats.yaml` no existen, por lo que los comandos que los referencian no son ejecutables todavía. Tampoco está presente `infra/staging/postgres/pg_hba.conf`, referenciado por `prepare-host.sh` y por las secciones de staging. No construyen ni ejecutan `bacekend-plataform`, `bacekend-pasarela` ni los frontends: cada aplicación conserva su binario/imagen, Dockerfile, configuración, secretos y despliegue de VM/VPS independiente.

La configuración está fijada a tags de imagen versionados. PostgreSQL arranca con 200 conexiones máximas, 1 GiB de shared buffers, 4 GiB de cache estimada, work_mem de 8 MiB y workers paralelos acotados; Redis usa 4 hilos I/O, backlog TCP de 4096, hasta 20.000 clientes, memoria limitada por defecto a 2 GiB, AOF cada segundo y política `noeviction` para no expulsar claves de idempotencia; NATS limita conexiones/payload/pending y reserva cuotas explícitas de JetStream. Son valores iniciales conservadores para desarrollo con carga concurrente, ajustables en Compose mediante `PG_MAX_CONNECTIONS`, `PG_SHARED_BUFFERS`, `PG_EFFECTIVE_CACHE_SIZE`, `PG_WORK_MEM` y `PG_MAINTENANCE_WORK_MEM`; `REDIS_MAXMEMORY` controla el límite de Redis (2 GiB por defecto). Con `noeviction`, al alcanzar ese límite Redis rechazará escrituras en lugar de expulsar claves de idempotencia. Mantén el pool total de conexiones de los binarios por debajo del límite de PostgreSQL sumando todos los procesos/replicas. Los límites de NATS son cuotas máximas, no reservas de RAM/disco. El archivo de preparación genera credenciales aleatorias locales, no las imprime y no sobrescribe `bacekend-plataform/.env`; si el archivo ya existe y contiene los valores generados, puede reconstruir los archivos de servicio. La carpeta `infra/.local/` está ignorada por Git y mantiene los secretos locales con permisos restrictivos. También está excluida del contexto Docker para que nunca entre en imágenes de aplicación. No se crea ni se usa un `.env` en la raíz.

Las direcciones de `192.0.2.0/24` son placeholders reservados para documentación; reemplázalas por valores privados en la configuración local del entorno antes del despliegue. No publiques direcciones internas ni credenciales reales.

## Servicios locales

| Servicio | Dirección local | Persistencia |
|---|---|---|
| PostgreSQL | `127.0.0.1:5432` | volumen `postgres_data` |
| Redis con AOF y contraseña | `127.0.0.1:6379` | volumen `redis_data` |
| NATS con JetStream y autenticación | `127.0.0.1:4222` | volumen `nats_data`; hasta 10.000 conexiones, payload de 1 MiB, pending de 64 MiB, JetStream limitado a 512 MiB RAM y 20 GiB en disco |
| pgAdmin 4 | `127.0.0.1:5050` | volumen `pgadmin_data`; login pgAdmin |
| RedisInsight | solo red interna Compose; sin puerto publicado | volumen `redisinsight_data`; conexión Redis preconfigurada |
| Node Exporter | solo red interna Compose | métricas del host local de desarrollo |
| Prometheus | `127.0.0.1:9091` | Basic Auth, volumen `prometheus_data`, 15 días |
| Alertmanager | `127.0.0.1:9093` (perfil opcional `notifications`) | Agrupa alertas; notifica a Telegram usando secretos locales |
| Grafana | `127.0.0.1:3000` | volumen `grafana_data` |
| OTLP gRPC/HTTP Collector | `127.0.0.1:4317` / `127.0.0.1:4318` | imagen oficial Contrib 0.162.0 fijada en GHCR; exporta a Tempo, Loki y Prometheus |
| Tempo | solo red interna Compose; acceso desde Grafana/Collector | volumen `tempo_data`, 7 días |
| Loki | solo red interna Compose; acceso desde Grafana/Collector | volumen `loki_data`, 7 días |
| Exporters de PostgreSQL, Redis, NATS y NATS Surveyor | solo red interna Compose; scrape autenticado cuando corresponde | sin estado propio |

Las credenciales locales están en `bacekend-plataform/.env`, ignorado por Git, y los hashes/archivos de servicio en `infra/.local/secrets/`. Los cuatro archivos usan ese `.env` explícito para interpolar el stack; no se crea un `.env` raíz. Puedes iniciar un componente por separado con su archivo, por ejemplo `docker compose --env-file bacekend-plataform/.env -f compose.redis.yaml up -d`. Para iniciar el stack completo, carga los cuatro archivos con el mismo proyecto y en este orden: `docker compose --env-file bacekend-plataform/.env -f compose.postgres.yaml -f compose.redis.yaml -f compose.nats.yaml -f compose.yaml`. Cada backend conserva su `.env` independiente, aunque repita credenciales compartidas de PostgreSQL, Redis o NATS.

| Interfaz | Usuario | Contraseña | Autenticación |
|---|---|---|---|
| Grafana | `GRAFANA_ADMIN_USER` | `GRAFANA_ADMIN_PASSWORD` | Nativa Grafana |
| pgAdmin 4 | `PGADMIN_DEFAULT_EMAIL` | `PGADMIN_DEFAULT_PASSWORD` | Nativa pgAdmin; se usa el correo como usuario |
| Prometheus | `PROMETHEUS_ADMIN_USER` | `PROMETHEUS_ADMIN_PASSWORD` | Basic Auth nativa; hash bcrypt local |
| NATS Surveyor | `NATS_SURVEYOR_USER` / `NATS_SURVEYOR_HTTP_USER` | `NATS_SURVEYOR_PASSWORD` / `NATS_SURVEYOR_HTTP_PASSWORD` | Credencial NATS de sistema y Basic Auth del endpoint de métricas |

Los valores secretos se generan y consultan localmente en `bacekend-plataform/.env`; no se imprimen en esta guía ni se versionan. NATS Surveyor es un exporter de métricas, no un panel web: sus datos se consultan en Grafana con el usuario/contraseña de Grafana. RedisInsight no tiene una cuenta local configurable equivalente a pgAdmin; por eso su interfaz no se publica al host y queda accesible solo desde la red privada de Compose. La administración de logs y trazas se realiza desde Grafana; Loki y Tempo no publican sus puertos al host.

Para registrar PostgreSQL desde el pgAdmin de Compose, usa `postgres` como host y `5432` como puerto; completa la base, el usuario y la contraseña con `POSTGRES_DB`, `POSTGRES_USER` y `POSTGRES_PASSWORD` de `bacekend-plataform/.env`. El nombre visible, por ejemplo `Payvia local`, va en la pestaña General. No uses `127.0.0.1` como host desde pgAdmin en Docker: dentro de ese contenedor apunta al propio pgAdmin. Para un cliente PostgreSQL instalado directamente en el host, el host publicado sí es `127.0.0.1:5432`.

Los paneles de Grafana cubren aplicaciones (RPS, p50/p95/p99, 5xx, solicitudes en curso), PostgreSQL, dependencias compartidas (Redis/NATS), recursos del host y pipeline de observabilidad (scrapes, logs y trazas). Las reglas Prometheus cubren disponibilidad, proporción de errores, latencia HTTP p95, saturación HTTP, recursos del host y disponibilidad de Collector/Loki/Tempo. Alertmanager envía las alertas `warning` y `critical` al chat Telegram configurado. Los targets `platform.yml` y `pasarela.yml` son para desarrollo local: usan `host.docker.internal:9090` y `host.docker.internal:9091`, respectivamente. En la VM de aplicación, las plantillas de producción usan métricas loopback `127.0.0.1:19090` y `127.0.0.1:19091`; si Prometheus está en otro host, habilita scrape remoto con `0.0.0.0` en esos puertos, bearer token de al menos 32 caracteres y firewall limitado al scraper privado.

Prometheus y Grafana requieren autenticación propia. Loki, Tempo y RedisInsight permanecen en redes privadas de Compose, sin puertos del host publicados. Usa Grafana para consultar logs y trazas; no configures una publicación directa de esos endpoints en el Nginx de entrada a Internet. Ningún puerto administrativo se expone públicamente.

Loki y Tempo son APIs, no consolas web, y sus puertos no están publicados al host. Grafana (`http://localhost:3000`) consulta ambos servicios por la red interna de Compose y es la interfaz para explorar logs y trazas. RedisInsight tampoco tiene un puerto publicado; en este Compose local se mantiene accesible únicamente desde su red interna.

## Preparar y validar

El plan y la matriz requisito→integración→prueba para completar la instrumentación de ambos binarios, los enlaces Loki↔Tempo y Alertmanager con Telegram están en [OBSERVABILITY_IMPLEMENTATION.md](OBSERVABILITY_IMPLEMENTATION.md). Ese documento distingue lo ya configurado de lo pendiente; no implica que la entrega de alertas externas o Sentry Cloud esté validada.

Requisitos: Docker Engine con el plugin Compose, Bash y OpenSSL. `infra/prepare-dev-secrets.sh` usa Docker para generar hashes bcrypt sin imprimir contraseñas. Para el backend Rust: Rust/Cargo del toolchain fijado por el repositorio.

```bash
./infra/prepare-dev-secrets.sh
docker compose --env-file bacekend-plataform/.env -f compose.postgres.yaml up -d --wait
docker compose --env-file bacekend-plataform/.env -f compose.redis.yaml up -d --wait
docker compose --env-file bacekend-plataform/.env -f compose.nats.yaml up -d --wait
```

Cada comando inicia el servicio, su exporter y su interfaz administrativa asociada. Para iniciar además la autenticación administrativa compartida y la pila de observabilidad, valida y levanta los cuatro archivos (si ya iniciaste los componentes por separado, Compose los conserva bajo el mismo proyecto y añade el resto de servicios):

```bash
docker compose --env-file bacekend-plataform/.env -f compose.postgres.yaml -f compose.redis.yaml -f compose.nats.yaml -f compose.yaml config --quiet
docker compose --env-file bacekend-plataform/.env -f compose.postgres.yaml -f compose.redis.yaml -f compose.nats.yaml -f compose.yaml up -d --wait
```

Los servicios tienen volúmenes persistentes. No se ejecuta automáticamente como parte de los cambios de código. Para detener el stack completo sin borrar datos, usa los mismos dos archivos:

```bash
docker compose --env-file bacekend-plataform/.env -f compose.postgres.yaml -f compose.redis.yaml -f compose.nats.yaml -f compose.yaml down
```

No uses `docker compose down -v` salvo que quieras borrar todos los datos locales. Las pruebas de reinicio deben documentar antes el servicio afectado y solo apuntar a esta composición de desarrollo, nunca a producción.

El script genera usuarios/contraseñas administrativas, credenciales de NATS Surveyor, hashes para Prometheus/proxy y los secretos ya existentes. También crea vacíos los archivos locales de Telegram si aún no existen y les asigna permisos `0600`; no reemplaza los archivos que ya hayas completado. `PLATFORM_METRICS_TOKEN` se configura en plataforma como `APP_METRICS_BEARER_TOKEN`; `PASARELA_METRICS_TOKEN` se configura en pasarela con ese mismo nombre. Nunca van en los archivos de targets. Los targets usan direcciones alcanzables desde Docker.

Telegram está configurado como receptor de alertas de Alertmanager. Completa localmente `infra/.local/secrets/telegram_bot_token` con el token del bot y `infra/.local/secrets/telegram_chat_id` con el ID del chat. No guardes esos valores en `.env`, el repositorio ni los pases como argumentos de comandos. Ambos archivos deben conservar permisos `0600`. Inicia el perfil opcional después de configurar ambos archivos:

```bash
docker compose --env-file bacekend-plataform/.env -f compose.postgres.yaml -f compose.redis.yaml -f compose.nats.yaml -f compose.yaml --profile notifications up -d --wait alertmanager
```

Prometheus ya tiene configurado el destino `alertmanager:9093`; mientras el perfil `notifications` no esté iniciado, las reglas se siguen evaluando pero no se entregan avisos. Revisa `http://localhost:9093` en el entorno local y valida la entrega real solo con credenciales autorizadas.

Al regenerar `infra/.local/secrets/nats-server.conf`, aplica la configuración al NATS local con `docker compose --env-file bacekend-plataform/.env -f compose.nats.yaml up -d --force-recreate nats`. Esto interrumpe temporalmente las conexiones NATS y hace que los clientes se reconecten; conserva el volumen JetStream y solo apunta al stack local de desarrollo.

Para validar la configuración completa sin iniciar contenedores, ejecuta `docker compose --env-file bacekend-plataform/.env -f compose.postgres.yaml -f compose.redis.yaml -f compose.nats.yaml -f compose.yaml config --quiet`. Cada componente se puede validar por separado con su archivo, por ejemplo `docker compose --env-file bacekend-plataform/.env -f compose.redis.yaml config --quiet`. La verificación completa de ingestión, reglas, dashboards, alertas y degradación requiere levantar la infraestructura y ejecutar pruebas de integración en un entorno aislado.

Tras editar una configuración montada de Collector o Tempo, `docker compose --env-file bacekend-plataform/.env -f compose.postgres.yaml -f compose.redis.yaml -f compose.nats.yaml -f compose.yaml restart otel-collector tempo` reinicia únicamente esos dos servicios para que relean sus archivos, sin borrar sus volúmenes ni reiniciar PostgreSQL, Redis o NATS. La configuración actual usa el esquema de Collector 0.162 (`telemetry.metrics.readers`) y la ruta de retención de Tempo 3 (`backend_scheduler.provider.compaction`).

Para comprobar degradación del exportador OTLP exclusivamente en desarrollo: `docker compose --env-file bacekend-plataform/.env -f compose.postgres.yaml -f compose.redis.yaml -f compose.nats.yaml -f compose.yaml stop otel-collector`, hacer una solicitud a la aplicación local y confirmar su respuesta, luego ejecutar el mismo comando con `start otel-collector` y comprobar que vuelve a recibir telemetría. El experimento detiene y arranca solo el Collector; no borra datos ni detiene PostgreSQL, Redis o NATS. No ejecutar contra producción.

## Sentry Cloud

Sentry es un destino externo y no forma parte de este Compose local. Configura los nombres exactos por servicio: `SENTRY_DSN` en `bacekend-plataform/.env` y `GATEWAY_SENTRY_DSN` en `bacekend-pasarela/.env`. No compartas el DSN entre servicios salvo que así lo decidas en Sentry. El script de preparación deja comentada la clave de plataforma para que la completes después; agrega el DSN de pasarela cuando tengas uno válido. Ambos aceptan opcionalmente `SENTRY_TRACES_SAMPLE_RATE` entre `0` y `1`; omite la variable mientras no elijas una tasa y nunca dejes definido un DSN vacío. La política de selección del proyecto, redacción y evidencia de recepción de plataforma está en [ADR-0007](../bacekend-plataform/docs/adr/ADR-0007-destino-sentry.md); el estado de aceptación de la Fase 1 está en [su documento de cierre](../bacekend-plataform/docs/phase-1/acceptance.md). No pongas el DSN en archivos versionados ni en esta guía.

## Requisitos de producción

Los Compose raíz son exclusivamente para desarrollo. La infraestructura de staging y producción (PostgreSQL primario/réplica, Redis, NATS y observabilidad) la despliega y opera pay-core fuera de este repositorio; este repositorio solo documenta el contrato de conexión en [`CONNECT-SERVICE.md`](CONNECT-SERVICE.md). Ningún contenedor de aplicación ni frontend se agrega a esos archivos.

| Componente | VM / IP privada | Puertos privados previstos |
|---|---|---|
| Aplicaciones, frontends, Prometheus, Grafana, Loki, Tempo y Collector | `192.0.2.70` | Backend HTTP `18080`/`18081`, métricas `19090`/`19091`, Grafana `3000`, OTLP loopback `4317`/`4318` |
| PostgreSQL y su exporter | `192.0.2.142` | PostgreSQL TLS `5432`, métricas `9187` |
| Redis y su exporter | `192.0.2.65` | Redis TLS `6379`, métricas `9121` |
| NATS JetStream y su exporter | `192.0.2.97` | NATS TLS `4222`, métricas `7777` |

El tráfico de las aplicaciones a PostgreSQL, Redis y NATS usa TLS con verificación de certificados y mTLS. Los clientes usan `postgres.tail4eafc5.ts.net`, `redis.tail4eafc5.ts.net` y `nats-stream.tail4eafc5.ts.net`; los certificados de servidor validan esos DNS SAN y no requieren IP SAN. mTLS se combina con la autorización propia del servicio (rol PostgreSQL, ACL Redis o usuario/permisos NATS). Las VMs futuras autorizadas por las ACL de Tailscale pueden conectarse sin agregar sus IP a una allowlist por cliente. Certificados, claves privadas y contraseñas nunca se generan en Git ni se reutilizan entre entornos.

Prometheus, ejecutándose en la VM `192.0.2.70`, consulta los dos endpoints de métricas de aplicaciones y los exporters de las tres VM de datos por la red privada. Los exporters no se publican a Internet: el firewall de cada VM de datos permite `9187`, `9121` o `7777` solo desde `192.0.2.70`. PostgreSQL, Redis y NATS solo aceptan conexiones de aplicación desde los hosts autorizados. Grafana se publica únicamente en `192.0.2.70:3000` para que la VM Nginx pueda acceder por la red privada; el firewall debe permitir ese puerto únicamente desde la IP privada correcta de Nginx y Nginx termina HTTPS para los usuarios. No se publica Prometheus, Alertmanager, Loki, Tempo ni OTLP al exterior.

La IP de Nginx se dejó fuera de los archivos porque el valor recibido, `10.02.82`, no identifica inequívocamente una IPv4 completa. Confirma su IP privada antes de aplicar la regla de firewall entre Nginx y Grafana. El archivo Compose no reemplaza ni instala el firewall, Nginx, certificados, cuentas, backups o políticas de retención. Deben definirse y verificarse antes de aceptar producción.

La matriz de integración de esta configuración productiva es:

| Frontera | Configuración prevista | Verificación y límites |
|---|---|---|
| Frontend → Nginx → BFF HTTP | Los frontends continúan consumiendo REST por el dominio HTTPS; Nginx en la VM separada enruta a `192.0.2.70:18080`/`18081`. | No se cambia el contrato web ni se exponen IP privadas de datos al navegador. El IP de Nginx debe confirmarse para el firewall. |
| BFF → gRPC | El tráfico gRPC permanece en loopback dentro de la VM de aplicaciones; no se publica a otras VM. | Sin cambios de contrato ni acceso a almacenes desde el BFF. |
| Aplicaciones → PostgreSQL | Staging usa `postgres.tail4eafc5.ts.net:5432` con TLS `verify-full`; `pg_hba.conf` exige certificado cliente cuyo CN corresponde al rol. | Comprobar DNS SAN, CA, mTLS, autenticación, permisos de roles y conectividad desde la VM app antes de desplegar. |
| Aplicaciones → Redis | Staging usa `rediss://redis.tail4eafc5.ts.net:6379`; cliente Rust presenta CA, certificado y clave, Redis exige mTLS y ACL. | Probar handshake, rechazo sin identidad y operaciones reales con ACL mínima antes de aceptar el despliegue. |
| Aplicaciones → NATS JetStream | Staging usa `nats-stream.tail4eafc5.ts.net:4222` y TLS `verify_and_map`; el CN del certificado cliente se mapea a un usuario con permisos limitados por subject. | Probar autenticación, publicación, consumo, redelivery y reconexión; certificados sin usuario mapeado o subject no permitido deben rechazarse. |
| Exporters → PostgreSQL/Redis | Certificados clientes y roles/ACL separados; los exporters PostgreSQL y Redis presentan identidad propia. | Validar handshake y acceso de solo lectura con servicios reales; los certificados y permisos deben rotarse por separado de las aplicaciones. |
| Prometheus → aplicaciones/exporters | Bearer auth para `192.0.2.70:19090`/`19091`; scrape HTTP privado a exporters en `.142:9187`, `.65:9121`, `.97:7777`. | Firewall permite únicamente la VM Prometheus; verificar targets `UP` y métricas reales. Los exporters no tienen TLS ni auth HTTP en esta configuración y requieren firewall estricto. |
| Cambios visibles/realtime | Esta topología no escribe ni cambia estados de negocio; no añade Outbox, eventos, rutas, cursor, WebSocket ni invalidaciones TanStack Query. | N/A: no se introduce un cambio de estado persistido ni un contrato realtime. |
| Secretos/operación | Los `.env.example` de staging contienen solo configuración no secreta. Los scripts `prepare-host.sh` instalan archivos de configuración y crean carpetas; Redis genera contraseñas aleatorias locales con modo `0600` y una ACL derivada, sin imprimir secretos. | La carga/rotación desde Vault, entrega de certificados reales, backups, restauración, firewall y aceptación de mTLS todavía requieren ejecución operativa; los scripts no reinician servicios. |

### PostgreSQL de staging

`infra/staging/postgres/` es independiente de `infra/production/postgres/`. PostgreSQL requiere TLS con certificado de cliente (`hostssl ... cert`); publica 5432 en las interfaces privada y Tailscale del servidor (`10.0.2.142`, `100.86.36.108`). Los clientes deben conectarse al FQDN `postgres.tail4eafc5.ts.net`, no fijar la IP del servidor; el certificado de servidor valida ese DNS SAN. `pg_hba.conf` permite clientes de la red IPv4 de Tailscale (`100.64.0.0/10`) con autenticación por certificado y el exporter dentro de su red Docker dedicada. Así futuras VMs autorizadas del tailnet no requieren añadir cada IP a PostgreSQL; el certificado cliente debe mapearse al rol de base de datos y la política ACL de Tailscale debe limitar qué nodos alcanzan el puerto. Vault emite/renueva certificados y entrega credenciales mediante KV/Agent, pero no necesita conectarse al plano de datos. El exporter publica 9187 solo en la IP privada, usa identidad TLS propia y el rol de solo monitoreo `postgres_exporter`.

Ejecuta `sudo ./prepare-host.sh` para crear las rutas externas bajo `/etc/payvia/staging/postgres/`, instalar `pg_hba.conf` sin sobrescribir una versión distinta y generar una contraseña bootstrap aleatoria si aún no existe. El script solo prepara archivos y no inicia ni reinicia servicios. Luego ejecuta `cp .env.example .env && chmod 0600 .env`; el ejemplo solo contiene rutas y parámetros operativos. Los certificados emitidos por Vault se instalan en `POSTGRES_TLS_DIR/payvia/staging/server.crt` y `server.key`; las CAs de cliente/servidor se entregan como `POSTGRES_CLIENT_CA_DIR/ca.pem` y `POSTGRES_SERVER_CA_DIR/ca.pem`, y la identidad del exporter en `POSTGRES_EXPORTER_TLS_DIR/postgres-exporter.crt`/`.key`. La CA de clientes se monta por separado en `/run/client-ca`; evita montajes anidados bajo el bind mount de solo lectura `/run/tls`. Antes de iniciar, confirma que la CA cliente valida las identidades y que el certificado servidor contiene `postgres.tail4eafc5.ts.net` y el alias Docker `postgres` como DNS SAN. No requiere IP SAN. El secreto bootstrap queda en un archivo protegido legible por el UID 70 del contenedor PostgreSQL, se monta como secreto y no se reutiliza como identidad de aplicación. La primera inicialización crea el rol de métricas; los scripts de `docker-entrypoint-initdb.d` no vuelven a ejecutarse sobre un volumen ya inicializado. La VM dispone de 2 vCPU, 4 GiB de RAM y 100 GB de disco; los límites iniciales reservan memoria para el sistema y deben revisarse con carga real antes de aumentarlos.

La configuración inicial usa 100 conexiones, 1 GiB de `shared_buffers`, 2 GiB de caché estimada, `work_mem=4MB`, `maintenance_work_mem=256MB` y limita el contenedor a 3 GiB/1.8 CPU con `shm_size=256MB`. El exporter queda limitado a 128 MiB/0.2 CPU. El total de pools de todas las réplicas debe permanecer por debajo de `max_connections`, dejando margen para migraciones, administración y exporter. Revisa latencia, memoria y `pg_stat_activity` con carga representativa antes de ajustar esos valores.

Valida Compose antes de iniciar. El comando `up` puede recrear el servicio y requiere una ventana operativa; no elimina el volumen `postgres_data`:

```bash
docker compose --env-file .env -f compose.yaml config --quiet
docker compose --env-file .env -f compose.yaml up -d --wait
docker compose --env-file .env -f compose.yaml ps
```

Este despliegue no implementa alta disponibilidad ni una política verificada de backup/restauración; TLS/mTLS no sustituye esas capacidades. Es solo para staging.

### Redis de staging

`infra/staging/redis/` es independiente de `infra/production/redis/`. Redis exige TLS/mTLS y ACL; publica 6379 en las interfaces privada y Tailscale de su VM (`10.0.2.65`, `100.88.251.53`). Los clientes deben usar `redis.tail4eafc5.ts.net` para validar el DNS SAN del servidor, no fijar su IP. El cliente de datos es la VM de aplicaciones; futuras VMs del tailnet pueden conectarse con su propia identidad mTLS y usuario ACL, sin una allowlist por IP de cliente. La ACL de Tailscale/firewall debe restringir qué nodos alcanzan el puerto. Vault emite/renueva certificados y entrega credenciales, pero no necesita conectarse a Redis. El exporter publica 9121 solo en la IP privada y tiene identidad cliente y credenciales separadas. La cuenta de aplicación no debe tener comandos administrativos o destructivos; healthcheck y exporter usan usuarios ACL independientes.

El AppRole `pki-agent-redis` solo puede leer su contraseña de aplicación desde `apps/platform/data/redis`; Vault Agent la renderiza con modo `0400` en `/etc/payvia/staging/redis/application-credentials/platform-runtime-password`. `sudo ./prepare-host.sh` exige ese archivo protegido y genera las credenciales separadas de `payvia_healthcheck` y `payvia_exporter`, además del ACL con el hash de la contraseña tomada de Vault; nunca genera una segunda contraseña de aplicación. El script no imprime credenciales. Los archivos del healthcheck y exporter se asignan a los UID de sus imágenes para que puedan leerlos sin exponerlos a otros usuarios del host. El exporter 1.91.1 requiere `REDIS_PASSWORD_FILE` como un mapa JSON keyed por la URL efectiva, `rediss://payvia_exporter@redis:6379`; el preparador genera ese archivo protegido. La ACL deshabilita `default`, limita la aplicación a las claves `platform:identity:*` y al canal `payvia:platform:realtime:v1`, y separa los permisos de healthcheck/exporter. Ejecuta `cp .env.example .env && chmod 0600 .env` para crear un archivo sin secretos. No regeneres credenciales como mecanismo de rotación: coordina un cambio de ACL/credenciales con Vault y la aceptación del cliente. El servicio usa AOF con `appendfsync everysec`, política `noeviction` y volumen persistente `redis_data`. La VM se esperaba con 2 vCPU y 4 GiB de RAM, pero la comprobación del 2026-11-13 encontró 1 CPU y aproximadamente 1.9 GiB de RAM. Para esta capacidad observada, Redis se limita a 512 MiB de datos y 768 MiB de memoria de contenedor; el exporter queda en 128 MiB. El volumen Redis estaba vacío al validar esta configuración; revisa consumo, latencia y errores de memoria con carga representativa antes de aumentar los límites o declarar capacidad de producción. El certificado servidor se instala como `REDIS_TLS_DIR/server.crt`/`.key`, la CA de cliente como `REDIS_CLIENT_CA_DIR/ca.pem`, y la CA del servidor en `REDIS_SERVER_CA_DIR/ca.pem`. Los certificados propios de healthcheck/exporter se instalan en sus directorios indicados por `.env.example`. El certificado del servidor debe incluir `redis.tail4eafc5.ts.net` y el alias interno `redis` en DNS SAN.

El contenedor Redis queda limitado a 768 MiB/0.8 CPU y el exporter a 128 MiB/0.2 CPU, respetando los 1 CPU anunciados por Docker y dejando memoria para el sistema operativo. El exporter publica métricas solo por la IP privada; el firewall debe permitir 9121 únicamente desde Prometheus. Valida Compose antes de iniciar:

```bash
docker compose --env-file .env -f compose.yaml config --quiet
docker compose --env-file .env -f compose.yaml up -d --wait
docker compose --env-file .env -f compose.yaml ps
```

La persistencia AOF no equivale a backups restaurables ni alta disponibilidad. Es solo para staging.

### NATS de staging

`infra/staging/nats/` es independiente de `infra/production/nats/`. NATS exige TLS/mTLS (`verify_and_map`) y autorización por usuario; publica 4222 en las interfaces privada y Tailscale de su VM (`10.0.2.97`, `100.121.121.12`). Los clientes deben usar `nats-stream.tail4eafc5.ts.net` para validar el DNS SAN del servidor, no fijar su IP. La VM de aplicaciones es el cliente actual; futuras VMs del tailnet pueden conectarse con certificado y permisos de subjects propios, sin allowlists por IP de cliente. Restringe el alcance de red con ACL de Tailscale/firewall. Vault emite/renueva certificados, pero no necesita conectarse a NATS. El exporter publica 7777 solo en la IP privada. El endpoint de monitoreo 8222 no se publica al host y queda accesible solo dentro de la red Compose. Ejecuta `sudo ./prepare-host.sh` para crear las rutas externas e instalar `auth/authorization.conf` en `/etc/payvia/staging/nats/auth/authorization.conf`; el script no inicia ni reinicia servicios. Luego ejecuta `cp .env.example .env && chmod 0600 .env`. La configuración requiere certificados cliente con CN exacto `platform-runtime` o `pasarela-runtime`, tal como permiten las reglas PKI de Vault y mapea el archivo de autorización. El certificado de servidor y su key se instalan en `NATS_TLS_DIR/payvia/staging/server.crt`/`.key`; la CA cliente en `NATS_TLS_DIR/payvia/staging/client-ca.pem`. `verify_and_map` usa el certificado como identidad, por lo que NATS no requiere contraseñas de cliente.

JetStream persiste en el volumen `nats_data` en la misma ruta `/data` que declara `store_dir`; límites iniciales: 512 MiB en memoria y 20 GiB en disco. La VM dispone de 2 vCPU, 4 GiB de RAM y 100 GB de disco. No borres ni recrees el volumen: contiene los streams y mensajes durables. Antes de iniciar, verifica TLS, archivo de autorización y Compose. La ACL cubre el stream `PAYVIA_PLATFORM_EVENTS` y los subjects `payvia.platform.events.v1.>` usados por plataforma y pasarela; los endpoints JetStream permitidos se limitan a ese stream. Mantén `PLATFORM_EVENT_NAMESPACE` sin definir en staging: el namespace `staging` cambia los subjects/stream de plataforma y no coincide con los subjects fijos de pasarela ni con esta ACL. El stream persistente de aceptación no debe purgarse ni eliminarse durante pruebas.

El contenedor NATS queda limitado a 1.5 GiB/1.8 CPU y el exporter a 128 MiB/0.2 CPU. El exporter publica 7777 solo por la IP privada y el firewall debe permitirlo únicamente desde Prometheus. El healthcheck confirma el endpoint local de salud; la aceptación de mTLS y autorización debe comprobarse por separado con clientes válidos e inválidos. Valida Compose antes de iniciar:

```bash
docker compose --env-file .env -f compose.yaml config --quiet
docker compose --env-file .env -f compose.yaml up -d --wait
docker compose --env-file .env -f compose.yaml ps
```

### Gestión de secretos

Vault es la autoridad para los secretos sensibles y la PKI operativa de cada entorno. La guía de operación y aceptación está en [Vault de staging](./staging/vault/README.md) y [Vault de producción](./production/vault/README.md). La configuración no sensible permanece en los archivos de configuración y `.env`; no se almacenan secretos, claves privadas ni certificados emitidos en Git.

Cada entorno debe tener una raíz distinta, offline y fuera de Vault. Su Vault conserva la clave privada de su CA intermedia operativa y la cadena firmada, además de secretos de workloads en mounts KV aislados. Los certificados Tailscale usados para acceder a la API de Vault no forman parte de esta PKI. Cada workload obtiene una identidad AppRole propia y permisos limitados a su aplicación. El token de entrega response-wrapped se consume una sola vez; el SecretID interno de PKI dura 30 días y debe permanecer en un archivo protegido para que Agent pueda reautenticarse tras un reinicio. No se comparten tokens, roles ni material criptográfico entre staging, producción, servicios o exporters.

Los Vault Agent de PostgreSQL y NATS ya tienen desplegados hooks de recarga en proceso (`pg_ctl reload` y SIGHUP), ejercitados sin reiniciar esos contenedores. El ciclo futuro de emisión/renovación automática aún debe verificarse cuando Vault Agent vuelva a emitir certificados. El hook Redis está versionado, pero requiere una cuenta ACL exclusiva para `CONFIG SET`; la cuenta debe activarse mediante un bootstrap inicial autorizado antes de habilitar el hook. Una vez activada, las renovaciones no deben reiniciar el contenedor Redis. La aplicación sigue siendo el único cliente directo de PostgreSQL, Redis y NATS; no se instala ni modifica nada en la VM de aplicaciones como parte de esta automatización. La emisión inicial de Vault Agent no prueba por sí sola el ciclo de renovación: se deben verificar hooks, autenticación mTLS posterior y que el timestamp del contenedor de datos no cambie. La rotación de certificados cliente de exporters y la recarga de pools de la aplicación tienen aceptación separada; no deben confundirse con la recarga del certificado servidor.

El flujo de firma offline de la CA intermedia y de configuración de las identidades de emisión está implementado en [sign-pki-intermediate-offline.sh](./vault/sign-pki-intermediate-offline.sh), [configure-pki-issuer.sh](./vault/configure-pki-issuer.sh), [configure-pki-role.sh](./vault/configure-pki-role.sh), [provision-pki-workload.sh](./vault/provision-pki-workload.sh), [unwrap-pki-secret-id.sh](./vault/unwrap-pki-secret-id.sh) y [rotate-pki-workload-secret-id.sh](./vault/rotate-pki-workload-secret-id.sh). El firmante solo opera sobre el CSR y la CA raíz offline; no accede a Vault. Los scripts de configuración Vault requieren el ambiente explícito (`staging` o `production`), TLS verificado y confirmación interactiva de la dirección exacta del Vault. La vigencia máxima seleccionada para hojas es 2160 horas (90 días), con renovación Agent al 75 %; el SecretID interno es reutilizable durante 30 días para recuperación del Agent. Un helper crea reemplazos, pero su instalación y verificación siguen siendo operativas/manuales. Los nombres Tailscale existentes para staging son `postgres.tail4eafc5.ts.net`, `redis.tail4eafc5.ts.net` y `nats-stream.tail4eafc5.ts.net`; el 2026-11-13 se confirmó que resuelven desde la VM de aplicaciones `ubuntu@ip-10-0-2-70` y también desde la VM de Vault `vpsadmin@vps3812890`. Según la aclaración operativa, solo la VM de aplicaciones es cliente directo de PostgreSQL, Redis y NATS: Vault conserva esas credenciales en KV y las entrega mediante su API/Agent, pero no abre conexiones a los planos de datos. La consulta DNS desde Vault fue solo una prueba de resolución y no autoriza agregar su IP a ACL, `pg_hba.conf` o firewall de los servicios. La VM app debe usar endpoints con FQDN y TLS verificado cuando la PKI esté desplegada. No se emiten IP SAN. No están autorizados los reinicios durante la rotación: PostgreSQL, Redis, NATS y los clientes deben demostrar recarga en caliente y reconexión antes de conectarlos al Agent. Los helpers no despliegan Agents ni modifican/reinician servicios. Su uso no implica que la emisión, renovación, recarga o recuperación real haya sido aceptada.

#### Decisión de identidad de servicios de datos productivos

Se exige mTLS en las conexiones de los backends y exporters a PostgreSQL, Redis y NATS de producción. La identidad de la conexión se valida en el servicio receptor y se combina con la autorización de rol/ACL/subjects; una IP privada, contraseña o ACL por sí solas no reemplazan el certificado cliente. Esta decisión cubre únicamente los listeners de datos productivos y sus clientes de aplicación/exporter. No implementa ni adelanta la autenticación mTLS del canal gRPC Plataforma↔Pasarelas, que continúa sujeta a la Fase 5 y a la puerta de cierre de Fase 4 del roadmap.

La matriz de esta configuración es:

| Frontera | Decisión | Criterios de aceptación |
|---|---|---|
| Backend → PostgreSQL | `sslmode=verify-full`, certificado cliente del rol y `pg_hba.conf` con autenticación `cert`; exporter con identidad y rol `pg_monitor` propios. | Rechazo de conexión sin certificado, CA no confiable, certificado vencido, CN/rol distinto o SAN de servidor incorrecto; aceptar solo roles autorizados. Migraciones conservan identidad separada. |
| Backend → Redis | `rediss://`, verificación de CA/nombre, certificado cliente propio y ACL de aplicación; no se permite conexión sin TLS. | Rechazo de cliente sin cert, cert/CA inválidos o ACL insuficiente; operaciones válidas con cuenta restringida; reconexión con el mismo nivel de autenticación. |
| Exporters → PostgreSQL/Redis | Certificado distinto por exporter, permisos de solo lectura y endpoint de métricas limitado a Prometheus por firewall. | Scrape real autenticado; rechazar cert/rol/ACL inválido y mantener no accesibles los exporters desde Internet. |
| Backend → NATS JetStream | TLS `verify_and_map` mapea SAN DNS a identidad NATS individual; permisos mínimos por subjects. | Rechazo de cert, CA o identidad no mapeada y subject no permitido; publicación, consumo, redelivery y reconexión con identidad autorizada. |
| Frontend → Nginx → BFF, BFF → gRPC | Sin cambios: esta decisión no agrega acceso de navegador a almacenes ni autentica el canal gRPC entre backends. | N/A: no se altera contrato, ruta ni estado de dominio; gRPC mTLS permanece en Fase 5. |
| Estado visible / realtime | No se modifica estado de negocio ni contratos de eventos, WebSocket, cursor o TanStack Query. | N/A: no hay mutación persistida visible que requiera Outbox/JetStream/realtime adicional. |

Las pruebas criptográficas de aceptación se deben ejecutar en staging con las identidades reales de servicio y sin exponer secretos. Incluyen identidad válida, ausencia de certificado, CA/SAN/validez incorrectos, privilegios insuficientes, acceso mediante FQDN, recarga TLS en caliente y nuevas conexiones autenticadas. La red de cliente se limita al tailnet mediante ACL de Tailscale/firewall, no por una lista de IP de VMs; la autorización de datos se mantiene por identidad de certificado y rol/ACL/subjects. Los hooks de recarga del certificado servidor de PostgreSQL, Redis y NATS se ejecutaron en sus VMs de staging con certificados ya emitidos por Vault Agent; la salud se mantuvo y el `StartedAt` no cambió durante cada recarga. El bootstrap de la nueva identidad ACL de Redis sí requirió y recibió autorización para una recreación inicial únicamente del servicio Redis; su volumen persistente se conservó. Esto valida la recarga en proceso, no la emisión nueva ni el futuro evento automático del umbral de renovación. La prueba completa desde la identidad real de aplicación —incluidos rechazos de certificados/roles inválidos— y la recarga de pools siguen pendientes; la VM de aplicaciones no se modificó.

### Política TLS y rotación

PostgreSQL fija `ssl_min_protocol_version=TLSv1.2` y `ssl_max_protocol_version=TLSv1.3`; Redis permite únicamente `TLSv1.2 TLSv1.3`; NATS fija `min_version: "1.2"` y su runtime Go negocia la versión más alta compatible, TLS 1.3. Los clientes Rust usan Rustls/OpenSSL con TLS 1.3 preferido y TLS 1.2 como único fallback permitido por esta política. No se habilita modo TLS inseguro ni se omite validación de CA, vigencia o nombre/IP SAN. URLs PostgreSQL usan `sslmode=verify-full`, Redis usa `rediss://`, y los clientes NATS reciben CA y certificado/clave de cliente. La feature Redis habilitada excluye expresamente `tls-rustls-insecure`.

Reutiliza la CA step-ca compartida y ya operativa; no instales una segunda CA ni crees AWS Private CA. Cada identidad de Ruta-pay debe tener su propio CSR, clave privada local y certificado, emitido por el flujo de step-ca existente. No reutilices claves, certificados cliente ni credenciales de otros sistemas. Los roles compartidos de Vault prohíben IP SAN; para staging, las aplicaciones deben conectar por los FQDN de Tailscale documentados en [Vault staging](./staging/vault/README.md#service-pki-and-secret-lifecycle), y validar el DNS SAN del servidor. PostgreSQL y Redis también requieren sus alias DNS locales de Compose para los exporters. Emite certificados cliente separados por workload/rol con EKU y permisos mínimos; configura CN/mapping de PostgreSQL si se usa `clientcert=verify-full`. Las rutas TLS de servidor se montan como directorios de solo lectura para que la rotación atómica de archivos sea visible dentro del contenedor. Renueva con un periodo de solapamiento: instala el certificado y cadena nuevos, valida cadena/SAN y clave antes de aplicarlos, conserva la CA anterior durante la transición y retírala solo al confirmar que ningún consumidor usa certificados anteriores.

- PostgreSQL lee certificado, clave y CA al iniciar y al recargar configuración; `pg_ctl reload`/SIGHUP actualiza nuevas conexiones sin cerrar las existentes.
- Redis expone `tls-cert-file` y `tls-key-file` como parámetros `MODIFIABLE_CONFIG` con callback `applyTlsCfg` en el código oficial Redis 8.0; la imagen staging está fijada a `redis:8.10.2-alpine`. En staging se verificó la recarga `CONFIG SET` autenticada con el usuario técnico `payvia_tls_rotator`, limitado a `PING` y `CONFIG SET`; el hook pasó una comprobación TLS nueva y el contenedor conservó su `StartedAt`. El hook solo lo ejecuta Vault Agent tras validar e instalar el certificado; nunca usar un usuario de aplicación para cambiar estas rutas.
- NATS documenta configuración TLS recargable mediante SIGHUP; el cambio aplica validación atómica y conserva las conexiones existentes. La aceptación debe probarlo en la versión fijada `2.15.1`.

Los pools de aplicación son duraderos por proceso (`PgPool`, `ConnectionManager` de Redis y el cliente NATS compartido): no se crea una conexión TLS por request. La dependencia Redis usa Rustls sin la feature insegura; valida cadena y hostname contra la CA configurada y negocia TLS 1.3 primero, con TLS 1.2 como fallback. Mantén las sesiones establecidas, abre conexiones nuevas gradualmente y drena las antiguas antes de revocar o dejar expirar el certificado viejo. La topología aquí especifica una instancia por VM y no configura réplicas/failover. La recarga automática de certificados cliente en procesos ya iniciados no queda resuelta por cargar PEM desde archivos al arranque. La rotación sin interrupción requiere un mecanismo de recarga que renueve/reemplace pools/conexiones, o un despliegue solapado de réplicas; no se afirma que esté automatizada ni validada. Para garantizar ese requisito en producción hay que definir y probar capacidad de réplica, health/readiness y drenaje antes de revocar el certificado anterior.

La aceptación criptográfica pendiente debe demostrar handshake válido y rechazo de CA desconocida, certificado expirado, identidad/SAN incorrectos y certificados de cliente no autorizados, además de recarga con conexiones existentes y apertura de nuevas conexiones tras rotación. No se han generado certificados ni ejecutado estas pruebas en las VM.

#### Matriz de gestión Vault por servicio

| Servicio | Identidad y secreto previstos | Restricción o trabajo pendiente |
|---|---|---|
| PostgreSQL | Certificados de servidor, runtime, migración y exporter emitidos por la intermedia del entorno; secretos bootstrap y credenciales que sigan siendo necesarios en KV v2. | El plugin PostgreSQL de Vault admite certificado y clave de cliente. La autenticación `cert` de PostgreSQL vincula el certificado al rol, por lo que la rotación debe preservar esa identidad y separar runtime, migración y exporter. |
| Redis | Certificados de servidor y clientes emitidos por la intermedia; ACL distintas por aplicación, healthcheck, exporter y el usuario técnico de recarga; sus credenciales se entregan desde KV v2. | El plugin Redis de Vault documenta TLS de servidor (`tls`/`insecure_tls`), pero no certificado ni clave de cliente. Redis mantiene `tls-auth-clients yes`; no se rebajará mTLS para habilitar el plugin. El usuario técnico de recarga ya permite rotar el certificado servidor en proceso; la rotación de contraseñas ACL de aplicación y de certificados cliente en consumidores sigue siendo independiente y no está automatizada por este hook. |
| NATS JetStream | Certificados de servidor y clientes emitidos por la intermedia; `verify_and_map` vincula la identidad del certificado con el usuario NATS y sus permisos mínimos por subjects. | Se debe renderizar/recargar de forma controlada cualquier configuración de autorización sensible y probar renovación y conexiones nuevas. La asignación de identidad NATS no se sustituye por contraseñas compartidas. |
| Aplicaciones y observabilidad | Secretos de aplicación, tokens de métricas y credenciales de operadores de servicio en KV v2 por aplicación y entorno; Agent los entrega en archivos con permisos mínimos. | Cada consumidor debe poder leer archivos de secretos o tener un cambio de configuración equivalente. No se debe declarar rotación automática mientras el proceso dependa de valores antiguos en su entorno, pools o conexiones. |

El API oficial del [plugin Redis de Vault](https://developer.hashicorp.com/vault/api-docs/secret/databases/redis) no documenta parámetros de certificado/clave de cliente; el [plugin PostgreSQL](https://developer.hashicorp.com/vault/api-docs/secret/databases/postgresql) sí documenta `tls_certificate` y `private_key`. Vault Agent puede refrescar secretos y certificados mediante [plantillas](https://developer.hashicorp.com/vault/docs/agent-and-proxy/agent/template), pero una plantilla no sustituye la recarga real del proceso consumidor.

La automatización no está aceptada todavía: Vault de staging aún no se ha desplegado ni bootstrappeado, por lo que no existe un CSR intermedio generado por esa instancia. No se han firmado/importado cadenas, configurado roles PKI de servicio, ni desplegado Vault Agent en VMs de datos/aplicaciones. La configuración de producción conserva direcciones de documentación y tampoco tiene una cadena firmada ni consumidores conectados a Vault. No se han cambiado servicios remotos ni se han reiniciado VMs.

Los exporters de PostgreSQL, Redis y NATS publican métricas HTTP sin TLS en la red privada. No contienen credenciales de negocio en sus respuestas, pero exponen información operativa: el firewall permite sus puertos solamente desde Prometheus (`192.0.2.70`) y no desde Internet. Los dos endpoints de métricas de aplicación usan bearer tokens. La VM de aplicaciones debe tener reglas de firewall equivalentes para limitar `19090`/`19091` a Prometheus y `3000` a Nginx.

La configuración de producción de observabilidad reutiliza las configuraciones versionadas de Collector, Loki, Tempo, datasources, dashboards y reglas; Loki/Tempo usan almacenamiento local de una sola réplica y retención inicial de siete días, Prometheus conserva quince días. Esto no configura HA, backups, cifrado de discos, SLO ni capacidad suficiente: dimensiona almacenamiento y memoria, respalda y prueba restauración antes del servicio productivo. El acceso de usuarios debe pasar por Nginx con HTTPS; Prometheus, Alertmanager y los puertos OTLP no se publican en el host.

Los frontends se compilan y despliegan separadamente. Sus `.env.example` actuales configuran únicamente proxy de desarrollo; en producción el navegador usa el dominio HTTPS y Nginx enruta a los backends en `.70`. No se incluyen credenciales ni endpoints privados de datos en bundles frontend.

Ruta-pay consume la CA step-ca compartida y el patrón existente de IAM Roles Anywhere para VMs
externas a AWS. La CA y su operación se mantienen fuera de este repositorio. Ruta-pay crea y
mantiene sus propios roles/perfiles IAM, permisos, referencias de Secrets Manager/Parameter Store
y certificados por servicio. Para EC2, los certificados mTLS siguen siendo propios de cada workload;
la identidad AWS usa el mecanismo asignado a esa instancia y cuenta, sin access keys permanentes.
La emisión y renovación de certificados de PostgreSQL, Redis, NATS y los backends siguen el flujo
operativo existente de step-ca y se verifican en el entorno propietario antes de habilitar cada
integración.

## Límites actuales

El Collector acepta OTLP traces/metrics/logs. La biblioteca `crates/observability` usa el [appender oficial de OpenTelemetry para `tracing`](https://docs.rs/opentelemetry-appender-tracing/0.33.0/opentelemetry_appender_tracing/) y exporta spans/logs por lotes OTLP cuando `OTEL_EXPORTER_OTLP_ENDPOINT` está configurado; los logs JSON en stdout siguen activos como destino local de respaldo. La aplicación no está agregada como contenedor; se ejecuta como binario nativo en el host y se conecta a PostgreSQL/Redis/NATS por `127.0.0.1`; su target Prometheus local usa `platform.yml`. Los límites configurados evitan crecimiento ilimitado de conexiones/mensajes, pero el throughput real debe medirse con el benchmark de la aplicación y dimensionarse según RAM, CPU y almacenamiento disponibles. La imagen del Collector usa la distribución oficial publicada en [GHCR](https://opentelemetry.io/docs/collector/install/docker/), ya que el tag fijado no estaba disponible en Docker Hub. La recepción real por Loki, Tempo y Prometheus se valida en [la aceptación de Fase 1](../bacekend-plataform/docs/phase-1/acceptance.md); Sentry Cloud requiere un DSN de proyecto separado y no forma parte de este Compose.
