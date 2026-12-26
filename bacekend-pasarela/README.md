<div align="center">

# Ruta-pay

**Orquestador de pagos multi-pasarela en Rust.**
Backend de pasarelas: adapters técnicos independientes para Wompi, Bold y proveedores futuros.

![Rust](https://img.shields.io/badge/Rust-2024-orange?logo=rust)
![PostgreSQL](https://img.shields.io/badge/PostgreSQL-15+-blue?logo=postgresql)
![Redis](https://img.shields.io/badge/Redis-idempotencia-red?logo=redis)
![NATS](https://img.shields.io/badge/NATS-JetStream-green)
![React](https://img.shields.io/badge/React-TypeScript-61dafb?logo=react)
![Estado](https://img.shields.io/badge/estado-en%20desarrollo-yellow)

</div>

## Backend de Pasarelas Payvia

> **Estado del checkout (2026-12-25, `b54c646`):** este backend es parcial. Existen el runtime HTTP de callbacks Wompi, la verificación de checksum, la consulta de transacción, el worker durable de reconciliación, `webhooks.rs` y el cliente de entitlements. No existen los crates completos `gateway_wompi`/`gateway_bold`/`gateway_credentials`, ni la creación saliente de cobros, ni los grants gRPC completos. Las cuentas Wompi se cargan desde configuración estática; el flujo de credenciales tenant y la validación Sandbox siguen pendientes.

## Propósito

Este backend es el plano de ejecución técnica de las integraciones de pago con proveedores externos. Es un backend desplegable independiente, organizado internamente como monolito modular Rust. Cada proveedor vive en su módulo/crate (`gateway_wompi`, `gateway_bold`, `gateway_<provider>`); el módulo transversal `gateway_credentials` es el único dueño de los secretos de cuentas tenant. Añadir un proveedor requiere implementar su contrato técnico, registrar el módulo y superar la suite común de conformidad, sin editar adapters existentes.

Este backend no es dueño del registro de tenant, usuarios, planes, precios, suscripciones, cobros SaaS de Payvia, cuotas ni autorización comercial. La autoridad de esos datos y decisiones es [`bacekend-plataform`](../bacekend-plataform/README.md).

## Responsabilidades

- Implementar APIs de proveedor, autenticación, traducción y normalización de requests/responses.
- Administrar adaptadores separados y capacidades verificadas; `gateway_credentials` almacena credenciales de cuenta tenant y cada adapter declara su configuración requerida.
- Crear/consultar/ejecutar acciones financieras técnicas que solicite la plataforma bajo una autorización válida.
- Recibir callbacks/webhooks públicos de proveedores; el módulo Wompi implementa la verificación checksum oficial, validación de ambiente/referencia/monto y publicación durable a plataforma. La integración Sandbox sigue pendiente.
- Aplicar idempotencia técnica al protocolo/callback, registrar intentos y producir eventos versionados verificados.
- Comunicar eventos de proveedor y resultados de reconciliación mediante envelopes HMAC firmados y JetStream durable; no decidir planes, cuotas ni estados de cuenta de plataforma.
- Mantener el servicio interno de credenciales con cifrado envelope, rotación, revocación y acceso restringido al adapter del proveedor correspondiente.
- Exponer health/readiness, métricas de proveedor, logs diagnósticos y trazas sin secretos ni payloads sensibles.

## Características

- Un crate independiente por proveedor (`gateway_wompi`, `gateway_bold`, `gateway_<provider>`), con capacidades declaradas y verificadas.
- Clientes HTTP/adapters, autenticación de requests, mapeo de respuestas y errores específicos del proveedor.
- Gestión cifrada de credenciales por cuenta y entorno bajo autorización de plataforma.
- Webhook Wompi público: recepción limitada de bytes, checksum oficial con propiedades dinámicas, validación de entorno, normalización e idempotencia durable aguas abajo.
- Cliente de consulta Wompi por ID de transacción y worker durable de reconciliación que consume órdenes firmadas y entrega resultados firmados por JetStream. La ejecución saliente de cobros aún no está implementada.

## Arquitectura y flujo técnico

El backend es un monolito modular Rust separado del backend de plataforma. Plataforma es el único caller de las operaciones protegidas: valida negocio y permisos, después envía por gRPC autenticado una concesión firmada, breve y ligada al comando. Pasarelas valida identidad de servicio, firma, tenant, entorno, cuenta, operación e importe aplicable antes de contactar al proveedor.

En callbacks, el proveedor llama el endpoint público del adapter correspondiente. El módulo conserva los bytes/headers requeridos por el protocolo, valida autenticidad y anti-replay antes de interpretar el evento, persiste el resultado técnico con Outbox y publica un evento durable. Plataforma asocia ese evento a tenant/cuenta y decide el estado de negocio. El frontend no se conecta a este backend.

## Stack y requisitos

Stack objetivo: Rust/Tokio, `tonic`/`prost`, clientes HTTP async, PostgreSQL/SQLx, NATS JetStream/Outbox, Redis solo cuando se justifique con TTL, OpenTelemetry y Sentry. Cada integración real requiere cuenta elegible y credenciales del sandbox oficial del proveedor.

El paquete binario ya inicia un servidor HTTP Axum y un worker durable JetStream. El módulo `wompi` verifica callbacks y consulta transacciones; `webhooks` expone `POST /v1/webhooks/wompi/{account_reference}`. Esto es un slice de callback/reconciliación, no un adapter de cobro completo: no crea transacciones/cargos, no incluye aún el almacén cifrado de credenciales ni aceptación Sandbox.

## API de servicio y callbacks

No hay API pública de tenant para iniciar cobros en este backend. Se habilita el callback público Wompi `POST /v1/webhooks/wompi/{account_reference}`; el endpoint verifica el checksum definido por Wompi y solo responde 204 después del ACK durable de JetStream. No expone operaciones de cobro ni acepta eventos normalizados arbitrarios desde plataforma.

La autenticación del webhook entrante depende de la pasarela: se verifica el método oficial sobre el contenido y headers requeridos, ventana de tiempo/anti-replay y cuenta/ambiente. Por ejemplo, no se debe reemplazar un checksum de un proveedor por HMAC-SHA256 solo para uniformar la implementación. Un webhook verificado se entrega por evento durable a plataforma; no constituye por sí mismo el estado comercial final.

## Normalización de métodos de pago

El adapter traduce las respuestas verificadas al contrato común de plataforma: `payment_method.type=card|pse|crypto` con `details` tipado. PSE puede reportar código/nombre del banco y referencia permitida; el adapter cripto puede reportar activo y monto de settlement decimal como string, además de IDs de orden/transacción disponibles. La red y el transaction ID on-chain son opcionales. Los importes nunca usan punto flotante y el callback completo no cruza a plataforma.

Cada protocolo conserva su autenticación propia. Binance Pay documenta una firma de API HMAC-SHA512 (distinta de la firma saliente HMAC-SHA256 de Payvia) y datos de orden como moneda, importe decimal `totalFee`, `transactionId` y estado. Seguir su [documentación oficial de firma](https://developers.binance.com/en/docs/products/binance-pay-merchant/api-common) y [consulta de órdenes](https://developers.binance.com/en/docs/products/binance-pay-merchant/api-order-query); confirmar capacidades concretas con el sandbox antes de declarar soporte.

## Tiempo real y webhooks salientes

Este backend no abre WebSockets para los usuarios ni envía los webhooks de negocio a los servidores de comercios. Publica el resultado técnico verificado hacia plataforma por Outbox/NATS JetStream; plataforma procesa la transición y su módulo `realtime` notifica a los clientes vía BFF. La entrega de eventos salientes al comercio y la firma `X-Payvia-Signature` pertenecen al backend de plataforma.

La arquitectura objetivo requiere que plataforma remita altas, rotaciones y revocaciones de credenciales tenant al módulo `gateway_credentials` por gRPC/mTLS y grants ligados a operación. Ese almacén cifrado aún no está implementado. **Desfase actual:** el proceso carga al iniciar una lista estática `wompi_accounts` desde `GATEWAY_WOMPI_ACCOUNTS_JSON`, configurada fuera de AWS y de Git; sus entradas incluyen `tenant_id`, `event_secret` y `private_key`. Es un bootstrap transitorio requerido por callbacks y reconciliación, no el flujo del panel ni el diseño objetivo. `GATEWAY_APP_SECRET_ID` contiene únicamente secretos operativos de firma/verificación entre servicios y un token opcional de métricas; no admite registros ni credenciales de tenants. No se envían secretos por NATS ni se escriben en eventos/logs. En producción, el certificado cliente NATS se mapea al usuario autorizado mediante su SAN DNS (`verify_and_map`); no se usa una contraseña NATS compartida. `PAYVIA_REQUIRE_MTLS=true` fuerza el fallo cerrado si faltan CA, certificado o clave. En desarrollo se conservan usuario y contraseña. La identidad/grants completos por comando gRPC siguen pendientes de su fase de implementación.

### Matriz de identidad NATS de producción

| Frontera | Diseño | Evidencia pendiente |
|---|---|---|
| Gateway → NATS JetStream | TLS con CA de servidor y certificado cliente; el servidor mapea el SAN DNS al usuario NATS y sus permisos. | Probar cert válido/no mapeado, CA/SAN/validez inválidos, subject no autorizado, publicación/consumo y reconexión ante reinicio con NATS real aislado. |
| NATS → callbacks / persistencia de gateway | Se conserva Outbox/JetStream y la ruta actual; la configuración de identidad no cambia tablas, eventos ni estado de dominio. | N/A: no se añade mutación ni evento; la aceptación de mTLS del transporte requiere los tests reales de arriba antes de declarar producción. |
| HTTP → BFF → gRPC y frontend | Sin cambios; los frontends no acceden a NATS ni a este backend directamente. | N/A para esta configuración; la identidad/grants gRPC completa sigue pendiente de sus criterios de fase. |
| Rotación del certificado cliente | Las opciones/certificado se cargan al construir la conexión del proceso. | La renovación y sustitución en caliente de conexiones no está automatizada ni probada; usar solapamiento de certificados y despliegue solapado hasta que exista recarga validada. |

## Instalación

El binario puede iniciarse con `cargo run -p bacekend-pasarela` cuando se hayan configurado sus variables de aplicación. En desarrollo se requieren `GATEWAY_NATS_USER` y `GATEWAY_NATS_PASSWORD`; en staging/producción la identidad puede derivarse del certificado, por lo que configura `PAYVIA_REQUIRE_MTLS=true`, las rutas TLS y un NATS `authorization.conf` cuyo usuario tenga el SAN DNS del certificado. El bootstrap carga el JSON de cuentas Wompi desde `GATEWAY_WOMPI_ACCOUNTS_JSON`, una variable de configuración protegida fuera de AWS y Git. Cada registro contiene `account_reference`, `tenant_id`, `environment`, `event_secret` y `private_key`; se trata de una limitación transitoria hasta implementar y aceptar `gateway_credentials`. `GATEWAY_APP_SECRET_ID` se reserva para claves operativas de servicio; los payloads con `wompi_accounts` se rechazan. No versionar ni loguear esos valores. La observabilidad acepta `GATEWAY_SENTRY_DSN` y opcionalmente `SENTRY_TRACES_SAMPLE_RATE` (`0` a `1`); omite el DSN hasta tener uno válido y no definas la variable vacía. Para desarrollo puedes guardar secretos en `bacekend-pasarela/.env` (ignorado por Git) y exportarlos al proceso al iniciar el binario. El inicio verificable del proceso no equivale a aceptar cobros en producción: falta operar el adapter saliente y ejecutar aceptación contra Wompi Sandbox con credenciales válidas.

El binario no carga `.env` automáticamente. Desde la raíz del repositorio, exporta el archivo local antes de iniciarlo:

```bash
set -a
source bacekend-pasarela/.env
set +a
cargo run -p bacekend-pasarela
```

La lista completa de variables del binario está en [`.env.example`](.env.example). Para producción, instala una copia privada como `bacekend-pasarela/.env`, configura permisos `0600` y reemplaza los valores requeridos con credenciales del entorno y del sandbox/producción oficial de Wompi que corresponda. La plantilla usa HTTP `0.0.0.0:18081` y métricas loopback `127.0.0.1:19091`, puertos comprobados como libres en la VM de aplicación `192.0.2.123` el 2026-11-08. Los servicios existentes usan, entre otros, los puertos `3000–3002`; Ruta-pay no los reutiliza. Restringe el tráfico HTTP entrante de pasarela a través del firewall y del proxy de confianza. Si se requiere scrape remoto, enlaza métricas a `0.0.0.0:19091` y permite acceso solo desde el scraper autenticado. La asignación conjunta de puertos y el enrutamiento del frontend de Ruta-pay están descritos en la [guía de despliegue de plataforma](../bacekend-plataform/deploy/README.md). Las claves HMAC y credenciales de NATS deben coincidir con la configuración coordinada de plataforma; no uses los ejemplos de desarrollo ni registres secretos en Git. Sentry se habilita cuando agregues un DSN válido como `GATEWAY_SENTRY_DSN`.

### Contrato de arranque NATS

`GATEWAY_ENV` tiene prioridad sobre `APP_ENV`; si ambas faltan, se usa `development`. Los valores aceptados son `development`, `test`, `staging` y `production`, sin distinguir mayúsculas. `staging` y `production` requieren `PAYVIA_REQUIRE_MTLS=true`; otros valores para esa variable se rechazan.

Con mTLS habilitado, el gateway normaliza la URL de NATS a `tls://` y requiere CA, certificado cliente y clave privada. Sin mTLS, conserva `tls://` si se configuró explícitamente y mantiene `nats://` para conexiones sin TLS. En los entornos sin identidad mapeada por certificado, el usuario y la contraseña de NATS deben configurarse juntos; la contraseña requiere al menos 32 bytes. Este cambio solo afecta la configuración de conexión: no modifica eventos, Outbox ni consumidores, y no cambia `GATEWAY_WOMPI_ACCOUNTS_JSON` ni carga credenciales de proveedores de tenants desde AWS.

| Frontera | Decisión de este cambio |
|---|---|
| PostgreSQL / migraciones | No hay estado persistido ni migraciones nuevas. |
| HTTP / BFF / gRPC | No cambian endpoints, contratos ni frontends; es configuración de arranque. |
| Redis | No se usa en esta ruta de configuración. |
| NATS JetStream / Outbox | Cambian autenticación, TLS y esquema de URL del cliente existente; no cambia el flujo durable ni su esquema. |
| Realtime | No cambia estado persistido visible ni el contrato realtime. |

## Límite de negocio

Plataforma autentica/autoriza al tenant, decide plan, scopes, límites y elegibilidad, y solo entonces llama por gRPC autenticado a `ExecuteAuthorizedGatewayOperation` con una concesión firmada, breve y ligada al comando. El contexto incluye identidad de servicio, tenant, entorno, cuenta proveedor, operación/capacidad, importe/moneda si aplica, `jti`, vigencia e IDs de correlación. Este backend verifica firma, claims y correspondencia con el comando antes de llamar al proveedor. Una concesión ausente, alterada, expirada o con scope/tenant/monto distinto produce rechazo cerrado; no hay bypass por cache Redis ni permisos locales. Plataforma y pasarelas no hacen callbacks RPC circulares dentro de una operación.

Este servicio no modifica el catálogo o estado de tenants y no crea una segunda política de autorización. Sus validaciones locales se limitan a verificar la concesión de plataforma y la seguridad del protocolo y consistencia técnica (firma, formato, idempotencia de callbacks, límites de request, capacidades del adapter). No inventa métodos, monedas, fees ni garantías que el proveedor no documente.

Los webhooks entrantes no están preautorizados por el comercio: primero se verifica la firma oficial del proveedor. Luego se guarda durablemente y se publica el evento verificado con contexto de cuenta/entorno en Outbox/JetStream. Si no puede resolverse el vínculo, el evento se conserva en estado no procesado para revisión/reintento seguro; el backend plataforma valida la asociación, autorización y reglas de negocio y cambia el estado autoritativo.

## Módulos por pasarela

Cada proveedor posee adapter, contratos/mapeos, descriptor de capacidades, verificador de webhook, clasificación de errores y pruebas de conformidad/sandbox. `gateway_credentials` es propietario del ciphertext, metadata mínima y ciclo de vida de las credenciales; cada adapter declara el esquema de campos requerido y recibe solo su secreto en memoria para una operación autorizada. El crate común contiene contrato neutral, errores compartidos, tipos de dinero/identidad técnica y harness de conformidad; no contiene lógica condicional central por nombre de proveedor.

Agregar una pasarela: crear el crate/módulo dueño, definir su descriptor y esquema tipado de credenciales para `gateway_credentials`, implementar el contrato gRPC versionado, registrar composición/configuración, documentar capacidades basadas en contrato oficial y pasar pruebas reales en sandbox. No se modifica el módulo existente de otro proveedor. La activación requiere autorización/configuración de plataforma y no habilita capacidades que el proveedor/cuenta no soporte.

## Integración y persistencia

- El frontend nunca se conecta directamente a este backend. Las solicitudes de pago llegan desde BFF/módulo autorizado de plataforma por gRPC interno autenticado.
- gRPC es síncrono para comandos de plataforma con concesión y ejecución proveedor. Eventos verificados de callback/resultados se publican durablemente por Outbox y NATS JetStream; no se usa mensajería para consultas síncronas.
- Ambos backends usan una única base física PostgreSQL conforme a la norma vigente. Cada adapter es dueño de su schema y migraciones; no consulta tablas de plataforma por SQL ni realiza joins entre dominios. Las migraciones se aplican coordinadamente.
- Redis solo se usa para estado técnico efímero con TTL si se justifica. Idempotencia financiera, autorización y resultado nunca dependen únicamente de Redis.
- Resultados y callbacks que afecten pantallas se conectan a realtime de plataforma mediante eventos durable versionados; el usuario recupera estado por REST autorizado de plataforma.

## Seguridad y observabilidad

Verificar protocolo oficial por proveedor; no asumir HMAC uniforme. Preservar bytes originales, usar comparación segura, tolerar/rechazar replay conforme al contrato, limitar tamaño, validar entorno/cuenta y no procesar payload de negocio antes de autenticar. El diseño exige credenciales tenant cifradas y rotables en `gateway_credentials`; el registro estático de arranque descrito arriba es transitorio. Ninguna credencial se devuelve al browser ni aparece en logs.

La arquitectura exige TLS/mTLS con identidad de servicio verificable y autorización por método/alcance. En producción, el certificado cliente NATS se mapea al usuario configurado mediante su SAN DNS y los permisos NATS de ese usuario; no se usan contraseñas NATS compartidas. `PAYVIA_REQUIRE_MTLS=true` fuerza el fallo cerrado si faltan CA, certificado o clave. En desarrollo se conservan usuario y contraseña NATS. HMAC firmado y key ID autentican los sobres del flujo asíncrono. La verificación completa de identidad/grants por comando gRPC aún no está implementada. La recuperación tras desconexión no duplica operaciones. Las solicitudes síncronas gRPC pueden ejecutar persistencia del dominio; Outbox/JetStream se reserva para hechos durables, flujos diferidos y replay. Los eventos contienen referencias opacas, nunca secretos.

Cada frontera HTTP/gRPC/SQL/Redis/NATS/proveedor emite eventos de inicio, dependencia, fallo clasificado y respuesta con `correlation_id`, `trace_id`, categoría/código estable, duración de dependencia/total y retryable solo por política confirmada. Telemetría OpenTelemetry/Sentry/métricas se redacta. Los errores externos se convierten en errores tipados internos y respuestas seguras.

## Estado

**Estado real del checkout:** runtime HTTP Wompi, verificación checksum de callback, evento interno HMAC/JetStream, lookup de transacción con llave privada, worker durable de reconciliación y carga de cuentas Wompi estáticas desde Secrets Manager/variable de entorno. El código de consumo/inbox de plataforma existe, pero **el consumidor de eventos de pagos/reconciliación no está registrado ni arrancado en el runtime de plataforma**, por lo que el recorrido desplegable aún no está conectado. **No están implementados** el panel/BFF de credenciales tenant, el almacén cifrado `gateway_credentials`, la operación saliente que crea un cobro, los grants completos por comando ni la validación con Sandbox oficial. La configuración actual de arranque no satisface esos requisitos; por eso el backend no se declara listo para cobros productivos.

## Roadmap y reglas

- [Roadmap específico de pasarelas](ROADMAP.md)
- [Reglas específicas de pasarelas](PROJECT_RULES.md)
- [Roadmap integrado de Payvia](../ROADMAP.md)
- [Reglas específicas del proyecto](../PROJECT_RULES.md)
- [Reglas de arquitectura](../ARCHITECTURE_RULES.md)
- Prompts de calidad y observabilidad incluidos en este directorio.

## Alineación de arquitectura

La topología de dos backends está definida en [las reglas de arquitectura](../ARCHITECTURE_RULES.md). Este backend conserva monolito modular interno, pero es un límite de despliegue separado del backend plataforma. Antes de habilitar tráfico real, cada integración debe completar sus contratos, concesión de autorización, migraciones coordinadas, observabilidad y aceptación cross-backend.
