# NATS nativo compartido con JetStream

> **Estado del checkout (2026-12-25, `b54c646`):** el único stream versionado aquí es `streams/ensambria.json`; `streams/pay-core.json`, referenciado en esta guía y en `install-native.sh`, no existe en el checkout. Los comandos/procedimientos que dependen de ese archivo no son ejecutables sin aportarlo o ajustar la política.

Esta unidad instala NATS Server como servicio `systemd`, sin Docker, clúster,
rutas ni réplica. Es un broker compartido para varias aplicaciones y backends;
cada workload se identifica con su propio certificado mTLS, usuario ACL, subject
namespace y stream. JetStream queda activo en una sola VM Ubuntu 24.04 de 2 vCPU,
3.7 GiB RAM disponibles y 96 GiB de almacenamiento.

## Recursos y disponibilidad

- JetStream memory store: máximo `512MB`.
- JetStream file store: máximo `65GB`.
- Servicio NATS: `MemoryMax=2G`.
- El límite de 65 GB deja margen para sistema, logs y operación; el instalador
  exige al menos 80 GiB libres en el filesystem de `/var`.
- El máximo global no determina la retención de las aplicaciones. Se usa un
  stream por aplicación o bounded context, con subjects de propiedad explícita,
  almacenamiento `file`, `Limits` y límites propios de edad, bytes, mensaje,
  consumidores y ventana de deduplicación. La suma de sus topes no debe superar
  los 65 GiB globales. Los streams llenos rechazan publicaciones nuevas para
  dejar el Outbox pendiente, en vez de descartar mensajes anteriores.
- La política vigente de pay-core está versionada en
  [streams/pay-core.json](./streams/pay-core.json): `Limits`, `file`, una
  réplica, 30 días o 8 GiB (el límite que se alcance primero), 1 MiB por mensaje,
  64 consumers y ventana de deduplicación de 2 minutos. Al llenar el límite de
  bytes, NATS rechaza la publicación nueva (`DiscardNew`); el Outbox del
  productor debe conservarla pendiente para reintento. No se descartan mensajes
  antiguos para admitir los nuevos. La expiración por edad elimina mensajes
  pasados 30 días y por ello marca el máximo de replay desde JetStream.
- `pay-core` es solo el stream de esa aplicación; ningún otro producto publica
  bajo `pay-core.>`. Cada otra aplicación obtiene un stream propio, namespace
  sin solapamiento, presupuesto explícito de retención y certificados/ACL
  separados por workload. No se habilita un stream wildcard compartido entre
  productos. El refresh de ACL no depende de CN ni subjects de un único producto.
- La asignación de bytes es un presupuesto de staging por stream, no una
  estimación de capacidad ni un compromiso de producción. El owner de cada
  aplicación documenta la necesidad de replay y la retención del Outbox antes
  de asignar su cuota. La suma de cuotas no excede 52 GiB para reservar 13 GiB
  del máximo global como margen operativo. Si el Outbox ya fue eliminado cuando
  vence la ventana JetStream, no se promete recuperación automática del evento.
- Los permisos de workload solo permiten sus subjects de publicación y
  consumo; no incluyen administración de streams, borrado ni purge. La
  administración usa identidad temporal de mTLS con acciones JetStream
  específicas y se retira al acabar la operación.
- Al ser un nodo único, `replicas=1` no ofrece alta disponibilidad. Una caída
  de VM detiene la mensajería hasta recuperar el nodo. El volumen JetStream
  debe protegerse con respaldos operativos probados; no hay failover de nodo.

## Seguridad

- Clientes usan TLS mutuo y NATS mapea la identidad del certificado a un usuario.
- NATS usa un listener TLS para DNS de Tailscale y la IP privada del VPC. Como
  NATS Server tiene un listener cliente, este escucha en `0.0.0.0`; un servicio
  `systemd` agrega al firewall del host una regla solo para `10.0.0.0/16`, y el
  security group mantiene `4222` exclusivamente privado. Tailscale conserva
  sus ACL y requiere certificado cliente válido. La combinación deja el puerto
  inaccesible desde la IP pública.
- El endpoint de monitorización NATS `8222` solo escucha en loopback.
- El exporter sirve HTTPS con autenticación Basic por usuario y contraseña
  bcrypt. El broker conserva solo el hash; la contraseña de scraping reside en
  un `password_file` protegido en Prometheus. Restringir además el puerto
  `7777` en firewall/ACL de red al Prometheus autorizado.
- `node_exporter` (`9100`) y `process-exporter` (`9256`) también sirven HTTPS
  con Basic Auth y certificados separados. Sus puertos solo deben aceptar
  conexiones desde el Prometheus autorizado.
- `process-exporter` publica únicamente grupos de procesos incluidos en su
  allowlist; no exporta argumentos, PID ni procesos no configurados.
- El instalador exige una `authorization.conf` administrada en la VM con
  identidades mTLS emitidas y scopes publish/subscribe reales. El ejemplo del
  repositorio es intencionalmente inactivo; no se inventan usuarios, subjects
  ni permisos de aplicación.
- El secreto de autorización admite workloads de distintos productos y
  comprueba deny-by-default y scopes explícitos. Agregar un cliente significa
  emitir y custodiar su clave privada en su propio host y añadir su identidad
  y permisos mínimos al secreto runtime.
- No habilita credenciales compartidas, acceso anónimo ni autorización global.
- El rol IAM `pay-core-staging-nats-vm` lee únicamente los parámetros de
  `/pay-core/staging/nats/*`, los parámetros públicos existentes de step-ca y
  los secretos runtime de autorización/hash. La contraseña original de
  scraping se guarda por separado en
  `pay-core/staging/nats/prometheus-scrape-credentials-v1`, fuera del alcance
  de ese rol.

## Instalación

1. Preparar certificados separados bajo `/etc/pay-core/credentials/nats/`:
   `server.crt`/`server.key`, `exporter.crt`/`exporter.key`,
   `node-exporter.crt`/`node-exporter.key`,
   `process-exporter.crt`/`process-exporter.key` y `ca-bundle.crt`. La identidad
   Roles Anywhere usa `identity.crt`/`identity.key`; cada clave es distinta.
   Los certificados de los tres exporters deben incluir el SAN
   `NATS_EXPORTER_DNS_NAME` y la IP privada configurada para los exporters.
2. Provisionar estos archivos con usuario y hash bcrypt `$2a$`, propietario
   root y modo `0640`:
   `/etc/pay-core/credentials/nats/exporter-auth.env`,
   `/etc/pay-core/credentials/nats/node-exporter-auth.env` y
   `/etc/pay-core/credentials/nats/process-exporter-auth.env`. El original
   aleatorio de cada contraseña se mantiene en el `password_file` configurado
   en Prometheus, nunca en este repositorio. Consultar
   [exporter-auth.env.example](./exporter-auth.env.example),
   [node-exporter-auth.env.example](./node-exporter-auth.env.example) y
   [process-exporter-auth.env.example](./process-exporter-auth.env.example)
   solo como formatos.
3. Crear `/etc/pay-core/nats/authorization.conf` con usuarios y permisos
   estrictos. Revisar [authorization.conf.example](./authorization.conf.example)
   como formato; sustituir todos los marcadores por identidades/subjects
   aprobados y mantener la política fail-closed.
4. Copiar `.env.example` a `.env`, reemplazar todos los marcadores por valores
   reales y protegerlo: propietario root, modo `0600`.
5. Ejecutar:

   ```bash
   sudo -A infra/nats/nats-nativo/install-native.sh
   ```

El instalador obtiene los secretos runtime con el perfil
`pay-core-staging-nats`, descarga versiones fijadas de los releases oficiales, verifica
SHA-256 antes de instalar NATS Server, el NATS CLI, el NATS exporter,
`node_exporter`, `process-exporter` y `step-cli`. Valida la configuración NATS e inicia los servicios
`systemd`; no despliega Prometheus ni Grafana. El manifiesto de stream queda en
`/etc/pay-core/nats/streams/pay-core.json` y se aplica con el procedimiento de
provisión de JetStream de abajo. El scrape TLS y Basic Auth se
valida desde el Prometheus autorizado, no desde el instalador.

### Contrato de retención y provisión de streams

Cada stream durable tiene un owner de aplicación que define: subjects
versionados que posee, consumidores/autorización, ventana máxima de caída y
replay, retención de Outbox, máximo de edad y bytes, máximo de tamaño de mensaje,
consumidores y deduplicación. La política del stream debe cubrir la ventana de
replay acordada; JetStream no reemplaza Outbox/Inbox ni una copia de respaldo.
El modo `Limits` retiene hasta los topes; `DiscardNew` devuelve error ante
presión de bytes y evita perder mensajes existentes. Probar el rechazo de
publicación en staging antes de cambiar la cuota. `deny_delete` impide borrar
mensajes individuales y `deny_purge` impide purgar mensajes del stream. Las ACL
de workload no permiten borrar streams ni llamar a las APIs de administración.

El NATS compartido usa una cuota global de archivos de 65 GiB, con hasta 52 GiB
asignables a streams y 13 GiB de margen. Las cuotas de streams son límites
administrativos; no indican throughput o capacidad, que requiere medición
aprobada. No se cambia el límite global para alojar un nuevo producto: primero
se revisan cuotas asignadas, disco disponible, ventana de replay y owner.

`pay-core` tiene un stream de archivo con retención de hasta 30 días o 8 GiB,
lo que ocurra primero; tamaño máximo de mensaje 1 MiB, 64 consumers, dedupe de
2 minutos, una réplica y política `DiscardNew`. La ventana de 30 días es una
política operativa de staging para replay, no una retención legal ni de datos
de negocio. Antes de producción, cada owner debe aprobar y probar sus valores y
la política correspondiente del Outbox.

Crear o revisar un stream requiere certificado/clave de una identidad temporal
administrativa, CA de confianza y endpoint NATS verificado. El instalador no
crea streams ni administra permisos de producto. Aplicar el manifiesto con
`nats stream add --config /etc/pay-core/nats/streams/pay-core.json`; para un
stream existente, comparar con `nats stream info pay-core --json` y usar una
actualización revisada, porque reducir edad o bytes puede eliminar mensajes.
No reutilizar la identidad temporal para las aplicaciones ni dejarla en AWS,
el host o el repositorio.

`nats-certificate-renew.timer` revisa a diario los cinco certificados de NATS
y los renueva cuando quedan 15 días o menos. step-ca firma mediante mTLS usando
cada certificado vigente; las claves privadas no se reemplazan ni abandonan
esta VM. La rotación escribe certificados temporales, valida CA, EKU, CN, SAN y
par clave/certificado, sustituye atómicamente y reinicia el servicio afectado.
Si falla el health check, restaura los certificados anteriores y recupera los
servicios. El instalador fija `step-cli` v0.31.0 y verifica SHA-256.

## Métricas

El servicio `nats-prometheus-exporter` consulta `/varz`, `/connz`, `/subsz`,
`/jsz?consumers=true` y la salud de JetStream, y publica `/metrics` sobre TLS.
Incluye métricas del servidor, tráfico/conexiones, slow consumers, streams,
consumers, almacenamiento, memoria JetStream, mensajes pendientes,
ack-pending, redeliveries y progreso de ACK. `node_exporter` entrega CPU,
memoria, load average, disco, I/O, red e identidad del host. `process-exporter`
entrega métricas CPU/RSS de los grupos de proceso permitidos en
[process-exporter.yml](./process-exporter.yml); el Top 10 solo compara esos
grupos y no afirma ser un inventario de todos los procesos del sistema. Los tres
endpoints requieren Basic Auth además de TLS; las credenciales se validan como
hashes bcrypt `$2a$`.

Instalar los artefactos generados/versionados en el Prometheus/Grafana
autorizado:

- `monitoring/prometheus-nats-scrape.yml`
- `monitoring/prometheus-nats.rules.yml`
- `monitoring/grafana-nats-dashboard.json`

Los tres jobs incluyen labels `app`, `service`, `environment` y `host`; deben
mantenerse estables y de baja cardinalidad. La configuración Prometheus
referencia un `password_file` protegido por exporter que contiene la contraseña
original de scraping. Los puertos `7777`, `9100` y `9256` deben limitarse por
firewall/ACL al Prometheus autorizado.

NATS/JetStream es un broker que no genera `http_requests_total` ni
`http_request_duration_seconds_bucket` de una aplicación de negocio. No se
simulan ni se atribuyen al broker: cada servicio HTTP instrumenta y publica sus
propias métricas con labels `app` y `service`. El dashboard incluye paneles
genéricos para esas series si ya llegan al mismo Prometheus; esta instalación
no inventa sus targets porque cada servicio HTTP debe configurar su scrape en
su despliegue propietario.

Las etiquetas de recursos (nombres/descripciones de streams y consumers) deben
mantenerse libres de información personal o sensible: el exporter puede
exponerlas como labels de métricas.

Los umbrales de 80/90% de almacenamiento y 90% de memory store son alertas
iniciales de capacidad, no SLO/SLA. Deben revisarse con evidencia de carga
antes de producción. No se crean alertas por cada redelivery.

Para inspección local, desde la VM:

```bash
curl --fail http://127.0.0.1:8222/healthz?js-enabled-only=true
curl --fail http://127.0.0.1:8222/varz
curl --fail 'http://127.0.0.1:8222/jsz?streams=true&consumers=true'
```

La consola Prometheus comprueba los targets `pay-core-nats`,
`pay-core-nats-node` y `pay-core-nats-processes`; el dashboard de Grafana
requiere datasource Prometheus. El endpoint de monitorización NATS no debe
publicarse en interfaces externas. Los logs de systemd permanecen en journald;
el envío a Loki no está configurado en esta unidad.

## Validación y estado

Las pruebas estáticas están junto al despliegue. La aceptación en runtime
requiere ejecutar en la VM autorizada: validación `nats-server -t`, health
JetStream, métricas de los tres exporters, scrape Prometheus `UP`, carga de
reglas y dashboard, TLS y Basic Auth positivos/negativos, mTLS NATS
positivo/negativo, autorización por subject, reinicio y recuperación del store.
Las métricas/alertas no se consideran activas hasta comprobar los scrapes
TLS/Basic Auth en Prometheus/Grafana reales.
