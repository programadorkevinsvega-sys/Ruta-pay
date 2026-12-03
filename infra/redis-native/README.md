# Redis nativo de pay-core

Esta unidad instala Redis exclusivamente como caché efímera con TTL. Redis no
es fuente de verdad, no conserva persistencia de negocio y no se usa como
canal de mensajería.

## Observabilidad requerida

La instalación Redis/exporter debe proporcionar:

- Redis Exporter con conexión TLS/mTLS y ACL de solo lectura operativa.
- Métricas para memoria, evictions, latencia, conexiones, comandos, errores,
  hit ratio, CPU y saturación.
- `node_exporter` para CPU, memoria, load average, filesystem, I/O de disco,
  red e identidad del host.
- `process-exporter` con allowlist para medir CPU y memoria residente de los
  procesos del host; el Top 10 representa solo los grupos autorizados.
- Configuración de scrape para Prometheus.
- Reglas de alerta operativas para caída, memoria, evictions, conexiones,
  rechazos y fallos de scrape.
- Dashboard Grafana de Redis, host, procesos y métricas HTTP de aplicaciones
  que ya estén instrumentadas y scrapeadas por su owner.
- Reglas de scrape para Prometheus y dashboard de Grafana para instalar en sus
  servicios propietarios.
- Reconexión mediante reinicio del servicio cuando falle Redis o cambien la
  ACL/TLS; Redis sigue siendo caché y las aplicaciones deben recuperarse.

Los exporters no reciben permisos administrativos ni acceso a los datos de
negocio. El usuario de métricas usa una ACL separada y solo puede ejecutar
comandos necesarios para `INFO`, salud, configuración no sensible, clientes,
slowlog, latencia y cluster.

### Métricas Multi-App y ownership

| Fuente | Métricas | Labels requeridos |
|---|---|---|
| Redis exporter | Memoria, evictions, latencia, conexiones, comandos, errores, hit ratio y CPU de Redis | `app=redis`, `service=redis`, `environment`, `host` |
| node_exporter | CPU, memoria, load, filesystem, I/O de disco, red e identidad del servidor | `app=redis`, `service=node-exporter`, `environment`, `host` |
| process-exporter | `namedprocess_namegroup_cpu_seconds_total` y `namedprocess_namegroup_memory_bytes` para grupos permitidos | `app=redis`, `service=process-exporter`, `environment`, `host` |
| Servicios HTTP propietarios | `http_requests_total`, `http_request_duration_seconds_bucket`, `process_cpu_seconds_total` y `process_resident_memory_bytes` cuando se instrumenten | `app` y `service`; el servicio dueño configura su scrape |

`environment` y `host` deben ser valores estables, de baja cardinalidad y
configurados por entorno; no se usan IDs de usuario, tenant, petición ni
identificadores aleatorios. Los cuatro labels se asignan explícitamente en
cada job del scrape.

Las métricas HTTP de negocio no pertenecen a Redis ni a sus exporters. El
dashboard solo las consulta: aparecerán cuando los servicios propietarios
instrumenten esos nombres y publiquen sus targets en el Prometheus autorizado.
No se generan series artificiales ni se añaden targets HTTP sin endpoints
reales y ownership definido.

## Configuración

El instalador requiere `.env` con permisos `0600` y propietario root. Use
`.env.example` solo como modelo; los valores reales se obtienen del entorno
autorizado o AWS Secrets Manager.

La ampliación conserva AWS IAM Roles Anywhere y la obtención de la ACL desde
AWS Secrets Manager. Mantener separadas estas identidades:

- `identity.crt`/`identity.key`: identidad IAM Roles Anywhere para AWS.
- `server.crt`/`server.key`: identidad TLS del servidor Redis.
- `exporter-client/client.crt`/`client.key`: identidad mTLS cliente del Redis
  exporter hacia Redis.
- `metrics/{redis-exporter,node-exporter,process-exporter}.crt` y `.key`:
  certificados HTTPS de servidor, independientes para cada exporter.

Provisionar las tres parejas de certificados HTTPS y tres archivos de
autenticación bcrypt, root-owned con modo `0600`, antes de instalar:
`/etc/pay-core/credentials/redis/metrics-auth/{redis-exporter,node-exporter,process-exporter}-auth.env`.
Los archivos `.example` de este directorio solo describen el formato; no
contienen credenciales instalables. El archivo CA debe confiar en las
identidades HTTPS de los exporters.
La clave IAM Roles Anywhere permanece `root:root` con modo `0600`; el usuario
Redis no recibe acceso a esa identidad. `server.key` y la clave mTLS cliente
del exporter tienen permisos separados, limitados a los procesos propietarios.

Las reglas de Prometheus y el dashboard son artefactos versionados. Deben
instalarse en el Prometheus/Grafana propietario; no se habilita un servidor
Prometheus dentro de esta unidad Redis.

Los endpoints de Redis exporter, node_exporter y process-exporter sirven
scrape por HTTPS con Basic Auth y certificados separados. Provisionar
identidades/certificados y archivos de contraseña de Prometheus por fuera del
repositorio; limitar los puertos de exporters en firewall/ACL al Prometheus
autorizado. Los SAN de servidor deben cubrir el DNS configurado para la VM y
la IP de escucha.
Los `password_file` de Prometheus apuntan a rutas del servidor Prometheus y
deben contener la contraseña original correspondiente; solo sus hashes bcrypt
se instalan en la VM Redis.

El secreto Redis de AWS Secrets Manager debe incluir `exporter_password` como
cadena hexadecimal de 64 caracteres. El usuario de exportación es fijo y
distinto del usuario de caché; el refresco lo representa como un mapa JSON del
exporter bajo la URI `rediss://` que este target raspa. La rotación reinicia
Redis y el exporter; los refrescos sin cambios no reinician Redis.

`deploy-exporter.sh` valida la identidad AWS Roles Anywhere y el certificado
mTLS cliente de Redis exporter antes de delegar al instalador completo. Si
`redis-native.service` está activo, el instalador no reescribe la configuración
Redis y se detiene si detecta una diferencia. El exporter hacia Redis conserva
su ACL de mínimo privilegio y su certificado mTLS, separados de los certificados
HTTPS usados por Prometheus.

### Logs a Loki con Grafana Alloy

El collector de logs es Grafana Alloy nativo, separado de Redis y limitado a
las unidades journal propias de esta instalación: `redis-native.service`, los
servicios y timers de refresco ACL y renovación TLS, y la unidad transitoria
usada por la prueba de redacción. No se recopilan logs globales del host.
Alloy conserva sus posiciones en almacenamiento local persistente y lee
journald con un usuario de sistema dedicado.

Las entradas llevan `service`, `environment`, `host`, `level` y `component`.
Los valores de `component` proceden de una lista fija de unidades; no se
etiquetan usuarios, tenants, solicitudes ni valores extraídos del mensaje. El
collector está configurado para enviar a Loki en modo single-tenant: no envía
`X-Scope-OrgID`. Las aplicaciones propias se distinguen mediante etiquetas
estables, no mediante tenants de Loki ni IDs de clientes.

Esta configuración asume que el Loki autoadministrado acepta solicitudes
single-tenant. El servidor/proxy de Loki no se configura desde este directorio
y debe aplicar su propio control de acceso. El usuario Alloy puede leer el
journal del host mediante `adm` y `systemd-journal`, pero la configuración solo
envía las unidades Redis allowlisted. La canalización redacta campos habituales
de secretos, credenciales en URI, tokens Bearer y firmas/credenciales AWS en
query strings antes de enviar.

`deploy-loki.sh` instala la versión fijada de Alloy, valida el endpoint HTTPS,
la confianza TLS del servidor y una identidad de cliente mTLS independiente;
después instala la configuración y activa `pay-core-redis-alloy.service`.
El endpoint debe ser HTTPS y terminar en `/loki/api/v1/push`.
`LOKI_TLS_CA_FILE` es la CA que valida el certificado del servidor Loki (por
defecto, el bundle del sistema); no se confunde con la CA que valida el
certificado de cliente.

El certificado/clave del collector se reservan para
`/etc/pay-core/credentials/redis/loki-client/client.crt` y
`client.key`. La clave es exclusiva de Alloy y no puede reutilizar
`identity.key` de IAM Roles Anywhere, la clave TLS de Redis ni el certificado
mTLS del exporter. El certificado cliente debe tener uso TLS de cliente y el
SAN DNS `redis-loki-client`, para que el timer existente pueda renovarlo y
reiniciar Alloy. Esta integración no crea ni modifica recursos de AWS.

La prueba `test-loki-delivery.sh` valida la configuración, genera un marcador
aleatorio con valores centinela no secretos a través de journald y consulta el
Loki real para comprobar entrega, etiquetas y redacción, sin encabezado de
tenant. El evento local de prueba permanece sujeto a la retención normal de
journald; los centinelas no son credenciales. La prueba requiere endpoint, CA y
certificado cliente válidos, además de permiso de consulta en Loki.

Promtail alcanzó fin de vida el 2 de marzo de 2026; sus templates se sustituyen
por Alloy y no se instalan. La configuración de Alloy sigue la documentación
oficial de [instalación Linux](https://grafana.com/docs/alloy/latest/set-up/install/linux/),
[`loki.source.journal`](https://grafana.com/docs/alloy/latest/reference/components/loki.source.journal/),
[`loki.process`](https://grafana.com/docs/alloy/latest/reference/components/loki.process/)
y [`loki.write`](https://grafana.com/docs/alloy/latest/reference/components/loki.write/).

## Validación

La aceptación exige comprobar:

1. `redis-native.service` activo y Redis responde `PONG` por TLS.
2. `pay-core-redis-exporter.service` activo y `/metrics` responde sin errores.
3. La instancia publica las métricas esperadas de Redis.
4. node_exporter y process-exporter están activos y publican las métricas
   requeridas por HTTPS; los grupos de proceso respetan la allowlist.
5. Prometheus instala el scrape, autentica TLS/Basic Auth y confirma los tres
   targets como `UP`.
6. Prometheus instala y valida las reglas de alertas.
7. Grafana importa el dashboard y representa métricas Redis, host y procesos.
   Los paneles HTTP solo se aceptan cuando existen series reales de los
   servicios propietarios.
8. Reinicios de Redis y exporters recuperan los targets sin exposición de
   secretos ni bloqueo del camino de caché de las aplicaciones.
9. `deploy-loki.sh` valida el endpoint/identidad mTLS, activa Alloy y la prueba
   de entrega confirma en Loki que el centinela fue redactado y recibido.

## Estados

- Requerido por la guía de observabilidad.
- La configuración declarativa de exporters, scrape, alertas y dashboard se
  mantiene en este directorio. La instalación/verificación runtime de cada
  exporter y la carga en Prometheus/Grafana requieren evidencia de los
  servicios autorizados; no se asumen por la presencia de estos archivos.
- Alloy, las unidades de servicio, la redacción, etiquetas y la prueba de
  entrega están declarados en este directorio. La instalación y la recepción
  real en Loki no están validadas en esta máquina.
- No se requiere tenant de Loki para este uso single-tenant. La activación y
  prueba real siguen pendientes hasta configurar el endpoint/CA del Loki propio
  y emitir el certificado mTLS exclusivo de Alloy. El certificado queda para el
  último paso solicitado; AWS Roles Anywhere y el mTLS Redis existente
  permanecen separados.
