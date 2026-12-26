<div align="center">

# Ruta-pay

**Orquestador de pagos multi-pasarela en Rust.**
Una sola API para Wompi, Bold y proveedores habilitados, con webhooks verificados, idempotencia y actualizaciones en tiempo real.

![Rust](https://img.shields.io/badge/Rust-2024-orange?logo=rust)
![PostgreSQL](https://img.shields.io/badge/PostgreSQL-15+-blue?logo=postgresql)
![Redis](https://img.shields.io/badge/Redis-ef%C3%ADmero%20TTL-red?logo=redis)
![NATS](https://img.shields.io/badge/NATS-JetStream-green)
![React](https://img.shields.io/badge/React-TypeScript-61dafb?logo=react)
![Estado](https://img.shields.io/badge/estado-en%20desarrollo-yellow)

</div>

> **Estado del código (revisado 2026-12-25):** checkout `fix/staging-app-replica-postgres-read-only` (`b54c646`, alineado con `origin/main`). Hay código para identidad, catálogo/entitlements, realtime y un slice parcial de pagos/billing de plataforma. En plataforma, `payment_lifecycle_consumer.rs` existe pero no está registrado en el runtime, por lo que aún no consume eventos firmados de pagos de pasarela; los adapters propios (`platform_billing_wompi`, `invoice_factus`/integración fiscal, `notification_resend`) y `webhook_delivery` no existen. El backend de pasarelas verifica callbacks Wompi y reconcilia transacciones, pero no implementa cobro saliente ni almacén de credenciales por tenant. El frontend tenant implementa onboarding y realtime; pagos y configuración de pasarelas siguen pendientes. El frontend administrativo implementa sesión, búsqueda/estado de tenants y realtime, sin catálogo, facturación ni router. Esta revisión es documental y no declara CI, despliegue ni cierre de fase. Ver [PROJECT_STATUS.md](PROJECT_STATUS.md) y los roadmaps de cada componente.

## ¿Qué es Payvia?

Payvia es una plataforma SaaS multi-tenant que ofrece a cada comercio una API unificada para crear intenciones de pago, conectar sus cuentas de pasarela, recibir estados normalizados y conocer el resultado sin consultar manualmente cada proveedor. Payvia administra también los tenants, planes, precios, límites, suscripciones y facturación que cobra por el uso de la plataforma.

El producto se compone de dos aplicaciones backend independientes —plataforma y pasarelas— y dos frontends independientes —comercios y administración—. Cada backend es internamente un monolito modular Rust. Plataforma es la autoridad de negocio y autorización. El diseño le asigna adapters propios para cobrar sus tenants con Wompi, emitir documentos electrónicos mediante el servicio fiscal externo y enviar correo con Resend; **esos adapters aún no existen en este checkout**. Pasarelas implementa, por ahora parcialmente, los protocolos técnicos que los comercios usan para cobrar a sus compradores.

## Características

La lista siguiente describe el alcance del producto; el estado real de cada capacidad está resumido arriba y detallado en [PROJECT_STATUS.md](PROJECT_STATUS.md).

- API de pago común con `payment_intents`, montos enteros en unidades menores, idempotencia y estados de negocio controlados.
- Módulo independiente por proveedor, con credenciales cifradas, capacidades verificadas y webhooks entrantes validados según el protocolo oficial de cada pasarela.
- Links de pago y representación QR para comercios.
- API Keys separadas por entorno `test`/`live`, scopes, revocación y visualización del secreto una sola vez.
- Webhooks salientes firmados, persistentes, con historial de intentos y reintentos programados.
- Actualización de transacciones en tiempo real por WebSocket autenticado y recuperación mediante REST.
- Gestión de tenants, planes, límites, suscripciones, facturación y auditoría desde la plataforma.
- Recaudo de Payvia a sus tenants con un adapter Wompi propio, facturación electrónica mediante servicio fiscal externo (referencia histórica Factus, ver ADR-0012) y correo mediante Resend, separados de las credenciales y pagos de comercios.
- Separación de sesiones, permisos y experiencias entre usuarios de comercio y administradores de Payvia.

Wompi y Bold son las primeras integraciones planeadas. Mercado Pago, Stripe, PayPal u otros proveedores solo se habilitan después de verificar su documentación, capacidades por país/cuenta y sandbox oficial.

## Arquitectura

```mermaid
flowchart LR
    Merchant[Frontend de comercios]
    Admin[Frontend de administración]
    BFF[BFF plataforma<br/>REST OpenAPI y WebSocket]
    Platform[Backend plataforma<br/>monolito modular Rust]
    PlatformProviders[Adapters propios · objetivo]
    Gateway[Backend pasarelas<br/>monolito modular Rust]
    Credentials[gateway_credentials<br/>objetivo, no implementado]
    Provider[Wompi / Bold / otros]
    PG[(PostgreSQL<br/>schemas por módulo)]
    NATS[NATS JetStream<br/>Outbox]
    Redis[(Redis<br/>efímero con TTL)]
    Merchant --> BFF
    Admin --> BFF
    BFF --> Platform
    Platform -->|gRPC autenticado + concesión| Gateway
    Platform -->|HTTPS API/callback de cuenta Payvia| PlatformProviders
    PlatformProviders -->|Wompi · servicio fiscal · Resend| Provider
    Gateway -->|gRPC interno autenticado| Credentials
    Gateway -->|API y callbacks| Provider
    Platform --> PG
    Gateway --> PG
    Platform --> NATS
    Gateway --> NATS
    NATS --> Platform
    Platform --> Redis
```

La plataforma posee tenants, autorización, payment intents, transacciones, BFF y realtime. El diseño separa el recaudo de Payvia de los pagos de comercios: Wompi de plataforma (cuenta Payvia), integración fiscal externa y correo Resend serían módulos distintos de cualquier adapter de pasarelas. En este checkout no existen los módulos `platform_billing_wompi`, `invoice_factus` ni `notification_resend`; `platform_billing` solo contiene la base interna de consumo, facturas, ledger y collection attempts. Pasarelas posee únicamente los adapters para que los comercios cobren a sus compradores, también pendientes de completar. Aunque ambos usen Wompi, el diseño exige cuentas, credenciales, callbacks y ownership distintos. Los módulos se comunican por gRPC síncrono o eventos durables JetStream/Outbox; no comparten código interno ni acceden a datos ajenos. Hay una base física PostgreSQL compartida, con schema, tablas y migraciones bajo ownership exclusivo de cada módulo. Redis se usa solo para estado efímero con TTL, nunca como autoridad financiera.

Los navegadores consumen exclusivamente el BFF de plataforma mediante REST/OpenAPI y WebSocket autenticado. Nunca llaman al backend de pasarelas, a un proveedor, a gRPC, PostgreSQL, Redis o NATS.

### Build y despliegues

Los dos backends comparten el `Cargo.toml`/`Cargo.lock` raíz solo para resolver y compilar dependencias. Cada uno produce su binario/imagen, configuración, secretos y artefactos operativos propios y se despliega en su VM/VPS independiente. Los frontends también se construyen y despliegan por separado. La infraestructura compartida versionada en este checkout es únicamente [`infra/compose.yaml`](infra/compose.yaml), limitada a la pila de observabilidad; los archivos `compose.postgres.yaml`, `compose.redis.yaml` y `compose.nats.yaml` referenciados por guías operativas **no existen aquí**. No ejecutan procesos de aplicaciones. El artefacto de plataforma vive en [`bacekend-plataform/deploy/`](bacekend-plataform/deploy/); el estado real y las limitaciones de infraestructura están en [`infra/README.md`](infra/README.md).

## Comunicación segura entre backends

Plataforma y pasarelas se autentican como servicios con identidad criptográfica sobre gRPC cifrado con TLS/mTLS. La identidad no depende de IP o de un header declarativo. Certificados y trust roots se rotan con periodo de solapamiento. Además de autenticar el servicio, cada RPC valida caller, método, scope y una concesión breve firmada, ligada al tenant, proveedor/cuenta, ambiente, importe/operación, audiencia, `jti` y expiración.

Ambos lados validan versión, tipos, longitudes, tamaño, rango, deadline e idempotencia; aplican rate limit, timeouts, concurrencia limitada y reintentos acotados con backoff+jitter solo cuando el error y la operación permiten retry seguro. Un timeout de resultado financiero incierto exige reconciliación antes de repetir. Logs correlacionados capturan autorización, dependencia, fallo y cierre con `correlation_id`/`trace_id`, sin secretos, credenciales, certificados, tokens o payload sensible.

gRPC es para consultas y comandos que requieren una respuesta inmediata; el módulo dueño puede persistir el resultado del comando. Outbox/NATS JetStream es para hechos persistidos que requieren entrega durable, replay o procesamiento desacoplado. La complejidad o sensibilidad no justifica poner información secreta en un evento: credenciales, grants completos y payloads crudos nunca van en NATS.

## Credenciales de pasarela por tenant

**Diseño objetivo, todavía no disponible en el panel:** el comercio ingresará sus propias credenciales; el browser las enviará una sola vez al BFF de plataforma, que autorizará y reenviará el comando por mTLS/gRPC a `gateway_credentials` en el backend de pasarelas. Ese módulo debe guardar ciphertext ligado a tenant, proveedor, cuenta y entorno; KMS/Secrets Manager protege la clave maestra, no almacena los registros de credenciales de cada tenant. La plataforma no persiste el secreto y ninguna API de lectura lo devuelve.

**Estado actual del checkout:** el proceso de pasarelas carga un registro estático `wompi_accounts` desde `GATEWAY_WOMPI_ACCOUNTS_JSON`, configurado fuera de AWS y Git; hoy incluye credenciales asociadas a tenants. Es un bootstrap transitorio requerido por callbacks/reconciliación, no el diseño aprobado ni una función disponible en el panel. `GATEWAY_APP_SECRET_ID` se reserva para claves operativas de servicio. El flujo `gateway_credentials` aún no está implementado. Las credenciales de la cuenta Wompi propia de Payvia para cobrar suscripciones son distintas y sí son secretos de despliegue de plataforma.

Rotación, revocación y cambios producen auditoría/eventos con referencias opacas y estado, nunca el secreto ni ciphertext. Los tests deben cubrir cifrado/descifrado, rotación, aislamiento tenant/entorno, acceso de adapter permitido/denegado y ausencia de secretos en DB en claro, NATS, logs, trazas, errores y navegador. La implementación está pendiente.

## Flujo de un pago

1. El comercio crea una intención mediante el BFF, usando su API Key, `Idempotency-Key`, importe, moneda, referencia y metadata permitida.
2. Plataforma autentica el comercio, resuelve su tenant y entorno, valida permisos, plan, límites, moneda y estado, y persiste la intención.
3. Plataforma autoriza la operación y envía al backend de pasarelas un comando gRPC autenticado con una concesión firmada, breve y ligada al tenant, cuenta, entorno, operación e importe.
4. El módulo del proveedor valida la concesión y ejecuta la operación con la API oficial. No decide reglas comerciales ni cambia el estado autoritativo de negocio.
5. El proveedor notifica el resultado a su endpoint de webhook. Pasarelas valida el protocolo criptográfico y anti-replay específico del proveedor, persiste el evento verificado y lo publica por Outbox/JetStream.
6. Plataforma valida la asociación y transición, actualiza el estado de negocio y publica el evento durable para consumidores autorizados.
7. El comercio recibe una señal por WebSocket autenticado y el webhook saliente configurado. REST sigue siendo la forma de recuperar el estado autoritativo.

## Stack

| Área | Tecnología objetivo |
|---|---|
| Backends | Rust, Tokio, Axum, SQLx |
| Comunicación síncrona | gRPC con `tonic`/`prost` |
| Persistencia | PostgreSQL, migraciones versionadas por módulo |
| Eventos durables | NATS JetStream y patrón Outbox |
| Cache/fan-out efímero | Redis con TTL; nunca autoridad de negocio |
| Frontends | React, TypeScript, Vite y TanStack Query |
| Telemetría | `tracing`, OpenTelemetry, Sentry y métricas |

## Requisitos e instalación

El backend usa Rust edition 2024 con `Cargo.lock` raíz; ambos frontends usan Node.js `>=22.12.0` y tienen su `package-lock.json`. La infraestructura local completa no está materializada en este checkout: solo existe `infra/compose.yaml` para observabilidad. La implementación está en curso por fases y no hay una instalación integral del producto verificada. El backend de plataforma integra runtime, persistencia, identidad/tenants, catálogo, cuotas, entitlements, Outbox/JetStream, realtime y un slice parcial de pagos/billing. Siguen pendientes la integración runtime de eventos de pago, los adapters externos, los cobros salientes, la autorización cross-backend con grants firmados y otros dominios de sus roadmaps. El backend de pasarelas y ambos frontends conservan sus propios criterios de cierre. Consulta [PROJECT_STATUS.md](PROJECT_STATUS.md) y cada README/roadmap para conocer comandos y capacidades realmente disponibles. No despliegues artefactos de un componente para operar otro.

## Uso de la API

El contrato objetivo inicia pagos con `POST /v1/payment_intents`. La API final, autenticación exacta, schemas y respuestas se publicarán en OpenAPI antes de anunciar disponibilidad. Ejemplo conceptual del request previsto:

```http
POST /v1/payment_intents
Authorization: Bearer <API_KEY_DEL_COMERCIO>
Idempotency-Key: orden-2026-99481
Content-Type: application/json
```

```json
{
  "amount": 8500000,
  "currency": "COP",
  "reference": "ORD-2026-99481",
  "description": "Compra en tienda",
  "metadata": { "cart_id": "sh_cart_99812" }
}
```

`amount` es un entero en unidades menores; el backend valida moneda, cuenta y límites aplicables. Este ejemplo documenta el contrato objetivo y no implica que el endpoint esté publicado hoy.

## Escuchar el estado en tiempo real

El comercio se autenticará contra el WebSocket ofrecido por el BFF de plataforma y se suscribirá solo a transacciones para las que su sesión tenga permiso. La ruta, protocolo de handshake y envelope se fijarán en OpenAPI/contrato realtime; no se deben inventar ni enviar tokens en la URL.

Los mensajes incluyen identificador de evento, cursor, versión y scope autorizado. El cliente deduplica y ordena, detecta huecos, reconecta con backoff y recupera el estado por REST autorizado. WebSocket es una notificación de cambio, no sustituye la API de consulta. La infraestructura realtime está implementada y aceptada para los eventos de identidad, tenants, catálogo y cuotas de plataforma. La actualización realtime de transacciones de pago aún no está disponible: depende de las fases de pagos y webhooks posteriores.

## Webhooks hacia tu servidor

Cuando exista el módulo `webhook_delivery` (hoy no implementado), el worker de plataforma enviará un `POST` a la URL HTTPS que configuró el comercio. Cada evento tiene ID estable para que el receptor implemente idempotencia. Las entregas se almacenarán y cada intento se registrará; los reintentos planeados usan backoff (por ejemplo, 2, 5, 15 y 60 minutos), con jitter y límites definidos por la política final.

Headers objetivo:

| Header | Descripción |
|---|---|
| `X-Payvia-Signature` | `t=<timestamp>,v1=<hmac_sha256>`; firma del payload con el secreto del endpoint. La regla exacta de bytes firmados y ventana de frescura se fijarán como contrato versionado. |
| `User-Agent` | Identifica el worker emisor; por ejemplo `Payvia-Worker/1.0.0`. |
| `Content-Type` | `application/json`. |

Payload de ejemplo:

```json
{
  "id": "evt_7f3b2a9c1e5d48a0",
  "object": "event",
  "type": "payment.successful",
  "created_at": "2026-10-20T05:05:23Z",
  "api_version": "v1",
  "data": {
    "transaction": {
      "id": "tx_901234567890abcdef",
      "reference": "ORD-2026-99481",
      "amount": 8500000,
      "currency": "COP",
      "status": "approved",
      "payment_method": { "type": "card", "details": { "brand": "visa", "last4": "4242" } },
      "gateway": { "name": "bold", "receipt_id": "bold_rec_9938102" }
    },
    "customer": { "id": "cust_33421", "email": "juan.perez@email.com" },
    "metadata": { "cart_id": "sh_cart_99812" }
  }
}
```

El receptor debe verificar firma y frescura usando los bytes originales, comparar la firma en tiempo constante, rechazar eventos duplicados por `id` y responder según el contrato de reintentos. Los datos de cliente son opcionales y se minimizan; PAN y CVV nunca forman parte del payload. Esta entrega aún no está implementada.

### Método de pago según la forma utilizada

El envelope del evento no cambia. `payment_method.type` selecciona el contrato de `payment_method.details`; así el cliente puede parsear explícitamente cada forma sin recibir campos arbitrarios del proveedor.

Tarjeta:

```json
{
  "type": "card",
  "details": { "brand": "visa", "last4": "4242" }
}
```

PSE:

```json
{
  "type": "pse",
  "details": {
    "bank_code": "BANK_CODE",
    "bank_name": "Banco de ejemplo",
    "payment_reference": "provider-reference-if-available"
  }
}
```

Cripto (por ejemplo, usando Binance Pay cuando la cuenta/moneda esté habilitada):

```json
{
  "type": "crypto",
  "details": {
    "asset": "USDT",
    "settlement_currency": "USDT",
    "settlement_amount": "85.00000000",
    "network": null,
    "provider_order_id": "binance_order_id",
    "provider_transaction_id": "binance_transaction_id",
    "network_transaction_id": null
  }
}
```

El `transaction.amount` y `transaction.currency` del evento siguen siendo el importe comercial facturado al comprador en unidades menores enteras. El settlement en activo cripto va aparte como decimal string para conservar precisión; `network`/`network_transaction_id` son opcionales porque no todos los flujos de Binance Pay equivalen a una transferencia on-chain visible. `gateway.name` identifica el adapter efectivo (`wompi`, `bold`, `binance_pay`, etc.). Cada proveedor valida y normaliza su propia respuesta; no se filtran callbacks crudos ni secretos.

La firma de llamadas/notificaciones de Binance Pay no se debe confundir con la firma HMAC-SHA256 saliente de Payvia: Binance documenta su protocolo API HMAC-SHA512 y campos de orden como moneda, importe decimal y transacción. El adapter debe seguir el [contrato oficial de firma](https://developers.binance.com/en/docs/products/binance-pay-merchant/api-common) y la [consulta oficial de orden](https://developers.binance.com/en/docs/products/binance-pay-merchant/api-order-query), volver a verificarlos en la implementación y validarlos en sandbox. La estructura anterior es el contrato normalizado propuesto de Payvia, no una copia literal del payload Binance.

> La firma de webhooks salientes de Payvia es independiente de las firmas entrantes de los proveedores. Bold, Wompi y cada proveedor aplican sus propios protocolos; no se asume que todos usan el mismo HMAC.

## Seguridad

Estándar exigido por el diseño; el estado de implementación varía por componente según [PROJECT_STATUS.md](PROJECT_STATUS.md).

- Aislamiento tenant aplicado y validado en los módulos implementados; un ID conocido no da acceso a un recurso.
- API Keys y credenciales se muestran solo según su política de una sola visualización y nunca se registran en logs.
- La autorización cross-backend con concesiones firmadas es un requisito pendiente de Fase 5; hoy no debe asumirse que pasarelas valide una concesión antes de contactar al proveedor.
- El webhook Wompi implementado verifica el checksum oficial; el diseño exige anti-replay e idempotencia para cada adapter y protocolo oficial para Bold u otros proveedores aún no implementados.
- Los webhooks salientes firmados, con timeouts y protección anti-SSRF, pertenecen al módulo `webhook_delivery` aún no implementado.
- No se almacenan PAN/CVV. Los logs, trazas y errores omiten secretos, tokens, cookies, URLs firmadas y payloads sensibles.
- Errores del cliente usan un envelope seguro; nunca exponen SQL ni stack traces.

## Documentación

- [Estado verificado del proyecto](PROJECT_STATUS.md): fases por componente, PR fusionadas, CI y bloqueos abiertos.

- [Roadmap integrado](ROADMAP.md)
- [Backend de plataforma](bacekend-plataform/README.md) · [roadmap](bacekend-plataform/ROADMAP.md)
- [Backend de pasarelas](bacekend-pasarela/README.md) · [roadmap](bacekend-pasarela/ROADMAP.md)
- [Frontend de comercios](frontends/frontend-pasarela/README.md) · [roadmap](frontends/frontend-pasarela/ROADMAP.md)
- [Frontend de administración](frontends/frontend-plataform/README.md) · [roadmap](frontends/frontend-plataform/ROADMAP.md)
- [Arquitectura](ARCHITECTURE_RULES.md) · [reglas de proyecto](PROJECT_RULES.md)

## Licencia

Distribuido bajo la licencia [MIT](LICENSE).
