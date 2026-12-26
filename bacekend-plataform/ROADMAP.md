# Roadmap del Backend de Plataforma Payvia

## Flujo de ramas y revisión

`main` debe mantenerse funcional y verificable. Desarrolla funcionalidades, cambios arquitectónicos, correcciones complejas y modificaciones de seguridad en ramas descriptivas; presenta los cambios importantes en Pull Request con resumen, decisiones, verificaciones ejecutadas y riesgos conocidos. Los cambios triviales de documentación pueden hacerse en `main` cuando las protecciones lo permitan. No se permite force push ni reescribir historial compartido. No integres si fallan verificaciones obligatorias; los cambios sensibles requieren revisión manual.

> Este roadmap cubre únicamente el backend que gobierna tenants, planes, precios, límites, cuotas, suscripciones, facturación interna de Payvia, identidad, autorización y sus adapters propios de recaudo/notificaciones. La emisión fiscal electrónica pertenece a un microservicio o proyecto independiente y se conecta mediante contratos neutrales. El backend de pasarelas tiene su propio [README](../bacekend-pasarela/README.md) y [roadmap](../bacekend-pasarela/ROADMAP.md) para los pagos que los comercios procesan a sus compradores.
>
> Los backends comparten el workspace Cargo raíz solo para resolución/build. Cada uno tiene binario, imagen, configuración, secretos, red, artefactos operativos y despliegue independiente en su propia VM/VPS; los dos frontends también tienen despliegues separados. Los artefactos de esta aplicación pertenecen a `bacekend-plataform/deploy/`.
>
> Estado histórico verificado 2026-11-03: las implementaciones de Fases 0–3 están integradas en main. PR #3, #4, #5 y #7 están fusionadas y sus CI correspondientes terminaron success. Esto no elimina los huecos que las auditorías de Fase 0 y Fase 1 todavía enumeran. PR #6 hace obligatoria la matriz de pruebas por caso de uso. No se declara conformidad total de una fase mientras quede un criterio aplicable sin evidencia. Ver PROJECT_STATUS.md para el estado consolidado.
>
> **Estado del checkout 2026-12-25 (`b54c646`):** no se cierra ninguna fase adicional. Existen el slice de pagos/billing y `payment_lifecycle_consumer.rs`, pero el consumidor **no está declarado en `event_workers.rs` ni arrancado**; las integraciones de proveedor propias (`platform_billing_wompi`, `invoice_factus`, `notification_resend`) y `webhook_delivery` no existen. La Fase 4 continúa parcial y las fases posteriores no se consideran iniciadas.

## Autoridad de dominio

Plataforma es la fuente de verdad de tenant lifecycle, identidad/permisos, planes/precios versionados, entitlement, límites/cuotas, suscripciones, facturas y decisión de autorización. El servicio de pasarelas no puede cambiar esos datos ni inferir permiso localmente.

Las llamadas síncronas usan contratos gRPC internos autenticados. Plataforma decide autorización antes de invocar `ExecuteAuthorizedGatewayOperation` y liga una concesión firmada de corta duración a identidad de servicio, tenant, entorno, cuenta, operación, capacidades requeridas, monto/moneda, plan/versión, límites, `jti`, expiración y trazas. Pasarelas valida criptográficamente esa concesión y cada claim. No hay callback RPC circular durante la operación. Timeout de autorización, respuesta incompleta o incompatibilidad significan denegación. Los cambios y eventos entre backends tienen contratos versionados y entrega durable Outbox/JetStream cuando corresponda.

## Criterios obligatorios para cada fase y subfase

Antes de implementar una subfase, documentar su requisito, ownership y matriz de integración: PostgreSQL/schema/migración; frontend→REST/OpenAPI→BFF; BFF→módulo dueño por gRPC; interacción gRPC con backend de pasarelas; uso concreto de Redis; productores/consumidores NATS/Outbox; realtime y recuperación por REST/cursor. Cada componente no aplicable requiere justificación previa, específica y comprobable.

En la misma subfase se implementan y prueban ambos lados de los contratos afectados. Errores de validación, autenticación/autorización, conflicto, timeout/conectividad, persistencia y dependencias aplicables deben tener tipos/códigos, diagnóstico seguro, mapeo y recuperación documentados. Toda aceptación verifica evento específico de fallo y cierre HTTP con igual `correlation_id`, `trace_id` y código/categoría; incluye redacción automática de datos sensibles. Cada cambio persistido visible usa Outbox versionado → JetStream → realtime autenticado → TanStack Query → recuperación REST, salvo justificación concreta registrada previamente.

Pruebas unitarias y de propiedades aplican a la lógica; integración/aceptación ejecuta PostgreSQL, Redis y NATS reales aislados cuando corresponda y cruza frontend/API/BFF/gRPC/módulo. No se permiten fixtures, seeds o respuestas simuladas para sustituir integración real. Redis y consumers JetStream deben demostrar reconexión/re-suscripción o recuperación durable. Cada fase queda completa antes de iniciar la siguiente y registra comandos, resultados y bloqueos reales.

## Fase 0 — Auditoría, decisiones y workspace

### Aceptación obligatoria de casos de uso y auditoría de pruebas

Para cada caso de uso de esta fase, documentar y automatizar caminos positivos y negativos, entradas inválidas/tipos/límites, duplicados y concurrencia, permisos/aislamiento, estados, fallos de dependencias, integridad de persistencia/Outbox y redacción, según aplique. Cada caso debe enlazar requisito→escenario→test→ejecución CI. Fase 8 no sustituye estas pruebas.

Auditoría de pruebas: [`docs/phase-0/test-audit.md`](docs/phase-0/test-audit.md). PR #3 está fusionada e incorporó la auditoría documental y su check estático de CI. La trazabilidad automatizada amenaza→control→prueba y la verificación semántica siguen pendientes; el check estático no demuestra esas propiedades.


- [x] Auditar scaffold, dependencias, configuración, CI y documentación. Evidencia: [`docs/phase-0/initial-audit.md`](docs/phase-0/initial-audit.md).
- [x] Registrar ADRs de contratos gRPC, concesiones firmadas, migraciones coordinadas, identidad de servicio, operación y pruebas cross-backend en [`docs/adr/`](docs/adr/).
- [x] Diseñar bounded contexts: identity/access, tenant registry, catalog/pricing, entitlements/quotas, subscription billing, authorization, audit, BFF y realtime. Evidencia: [`docs/phase-0/bounded-contexts.md`](docs/phase-0/bounded-contexts.md).
- [x] Fijar el acuerdo de `gateway_credentials`: plataforma autoriza y reenvía altas/rotaciones por gRPC/mTLS; pasarelas persiste ciphertext en su módulo dueño. Se prohíbe persistencia duplicada/eventos con secretos en plataforma. Evidencia: ADR-0002.
- [x] Versionar el contrato conceptual `payment_method` como unión `card|pse|crypto`, incluyendo settlement cripto decimal string separado del importe comercial entero. Evidencia: ADR-0005.
- [x] Separar el recaudo SaaS de Payvia de los pagos de compradores procesados por pasarelas; asignar Wompi al recaudo de Payvia y Resend a notificaciones. La emisión fiscal se delega a un servicio/proyecto independiente, integrado mediante contrato neutral; la referencia histórica a Factus no implica que plataforma sea dueña de la emisión. Evidencia: ADR-0006 y ADR-0012.
- [x] Definir threat model cross-backend: identidad/scopes y mTLS con rotación, grants ligados al request, replay, tamaño/rate limits, deadlines, retries y telemetría redactada. Evidencia: [`docs/phase-0/threat-model.md`](docs/phase-0/threat-model.md).
- [x] Auditar la composición real del workspace raíz y confirmar que ambos backends son miembros independientes sin workspaces anidados.
- [x] Definir los bounded contexts, ownership, contratos y fases de creación de crates/apps funcionales sin generar paquetes vacíos.
- [x] Definir las dos apps frontend separadas: `frontends/frontend-pasarela/` para tenant y `frontends/frontend-plataform/` para administración de plataforma. Evidencia: ADR-0001 y auditoría de sus documentos actuales.
- [x] Documentar la matriz de integración y el plan de aceptación por fase en [`docs/phase-0/integration-matrix.md`](docs/phase-0/integration-matrix.md).

**Salida:** auditoría, decisiones, ownership, autorización inter-backend, matrices, contratos conceptuales, amenazas y fases documentados. Las ADRs registran decisiones ya establecidas por las reglas normativas; las decisiones de detalle no definidas por ellas siguen abiertas y no se presentan como aprobadas. El alcance documental de Fase 0 se cerró históricamente conforme a la decisión de alcance del proyecto; la auditoría adicional de trazabilidad y reproducibilidad está registrada en PR #3 y no afirma integración runtime. Las pruebas runtime HTTP→BFF→gRPC→módulo son criterio de Fase 1.

### Evidencia y límites de Fase 0

El informe de auditoría conserva los comandos ejecutados y el inventario real. No hay mutaciones persistidas visibles que originen realtime; Redis y NATS/Outbox son N/A porque Fase 0 no implementa runtime ni dominio. Por decisión de alcance del proyecto, Fase 0 es documental y se cierra al completar auditoría, ADRs, bounded contexts, threat model, matriz y verificación estática del workspace. No requiere adelantar contratos ejecutables: la aceptación HTTP→BFF→gRPC→módulo pertenece a Fase 1 y debe completarse allí antes de cerrar esa fase.

## Fase 1 — Fundaciones y observabilidad

### Aceptación obligatoria de casos de uso y auditoría de pruebas
La subfase 1.1 implementa el primer corte operativo: configuración tipada y validada; BFF Axum con OpenAPI y endpoints operacionales; contrato y servidor gRPC del módulo runtime; propagación W3C/correlation; errores tipados y envelopes seguros; logs JSON, OpenTelemetry/OTLP, métricas y Sentry con redacción; readiness verificada, apagado ordenado y diagnósticos de cada frontera. Su matriz previa, con N/A justificados, está en [`docs/phase-0/integration-matrix.md`](docs/phase-0/integration-matrix.md). El health endpoint es una interfaz operacional; por eso no crea una pantalla de producto ni requiere UI React. La aceptación debe usar cliente HTTP real y cruzar el límite de red gRPC. El Dockerfile y configuración de observabilidad son específicos del backend y se encuentran bajo `bacekend-plataform/deploy/`; su build usa la raíz como contexto Cargo, pero no contiene ni despliega el binario de pasarelas.

Para cada caso de uso de esta fase, documentar y automatizar caminos positivos y negativos, entradas inválidas/tipos/límites, duplicados y concurrencia, permisos/aislamiento, estados, fallos de dependencias, integridad de persistencia/Outbox y redacción, según aplique. Cada caso debe enlazar requisito→escenario→test→ejecución CI. Fase 8 no sustituye estas pruebas.
Criterios de cierre 1.1: pruebas reales HTTP→BFF→gRPC→módulo; traza y correlation ID presentes en el servidor RPC; éxito, desconexión y timeout automatizados; validación/configuración y autorización donde corresponda; evento causal y respuesta HTTP correlacionados con código/categoría y duraciones; redacción verificada; health/readiness distinta y basada en dependencias existentes; apagado ordenado probado; formato, clippy y pruebas ejecutados. El timeout se verifica en el mismo recorrido HTTP con un fallo de transporte TCP controlado, sin respuestas gRPC simuladas. No se exige PostgreSQL, Redis, JetStream, Outbox ni realtime en este corte, según las justificaciones de la matriz. Sentry y OTLP se instrumentan y configuran desde el inicio; su recepción externa solo se reporta como comprobada con envío verificable, evidenciado en el documento de aceptación.

Auditoría de pruebas: [`docs/phase-1/test-audit.md`](docs/phase-1/test-audit.md). PR #4 está fusionada y su CI está aprobada. La matriz exhaustiva de configuración/readiness, DSN Sentry, semántica de APP_VERSION y pruebas repetibles de degradación/shutdown continúan pendientes.


- [x] Configuración tipada y secretos por entorno, fallando de forma segura.
- [x] Tokio/Axum BFF, gRPC interno, OpenAPI y propagación W3C.
- [x] Errores tipados y envelopes seguros.
- [x] Logs JSON estructurados; OpenTelemetry, métricas y Sentry con redacción.
- [x] Eventos diagnósticos en cada frontera: inicio, dependencia, fallo y cierre; duración propia/total y clasificación retryable fundada.
- [x] Health/readiness, apagado ordenado, dashboards/alertas y salud del pipeline de telemetría.
- [x] Artefacto de despliegue exclusivo para `bacekend-plataform`, con configuración operativa bajo `bacekend-plataform/deploy/`; build y ejecución no inician el backend de pasarelas.

**Salida:** integración automatizada prueba contexto HTTP→gRPC→módulo, éxito, desconexión y timeout, eventos correlacionados y ausencia de secretos. El alcance de implementación de Fase 1 se cerró históricamente con evidencia en [`docs/phase-1/acceptance.md`](docs/phase-1/acceptance.md); su auditoría ampliada de casos de uso y límites está en PR #4 y queda sujeta a aprobación.

## Fase 2 — Identidad, tenant registry y aislamiento

### Aceptación obligatoria de casos de uso y auditoría de pruebas
La implementación se ejecuta conforme a la matriz previa de [`docs/phase-2/acceptance.md`](docs/phase-2/acceptance.md). El primer corte incluye identidad/sesiones separadas para tenants y operadores, revisión manual de tenant, ciclo de vida de API Keys y las fronteras PostgreSQL/gRPC/Redis/JetStream/realtime y ambas aplicaciones frontend que aplican a estos cambios visibles.

Para cada caso de uso de esta fase, documentar y automatizar caminos positivos y negativos, entradas inválidas/tipos/límites, duplicados y concurrencia, permisos/aislamiento, estados, fallos de dependencias, integridad de persistencia/Outbox y redacción, según aplique. Cada caso debe enlazar requisito→escenario→test→ejecución CI. Fase 8 no sustituye estas pruebas.

Auditoría de pruebas: [`docs/phase-2/test-audit.md`](docs/phase-2/test-audit.md). PR #5 está fusionada y su CI run 41237702253 aprobó Rust, ambos frontends y Playwright E2E; la matriz de cobertura y sus límites de alcance están en el acta de auditoría.


- [x] Schemas/migraciones propiedad de identity/access, tenant registry y realtime, coordinadas sobre PostgreSQL.
- [x] Registro, verificación, activación, suspensión, reactivación, cierre y auditoría de tenant.
- [x] Usuarios, sesiones, membresías propietarias, roles, permisos y cuentas de operadores independientes.
- [x] API Keys `test`/`live`: entropía, digest, prefijo, scopes, revocación y visualización única.
- [x] Contexto tenant autorizado de extremo a extremo; límites, unicidad y RLS entre tenants.
- [x] Superficie REST/OpenAPI para ambas apps detrás del BFF y contratos internos gRPC.
- [x] Outbox→JetStream, membresía idempotente, WebSocket autenticado, replay por cursor y recuperación REST.
- [x] E2E Playwright de ambas apps y recuperación multi-réplica tras reiniciar Redis/NATS de desarrollo.

Salida: la implementación y la ampliación de pruebas de Fase 2 están integradas. La aceptación HTTP→BFF→gRPC→módulo verifica identidad, permisos, aislamiento, API Keys, auditoría, errores y redacción con PostgreSQL/Redis/NATS reales; Playwright recorre ambas aplicaciones y la recuperación multi-réplica. PR #5 quedó fusionada con CI aprobada (run 41237702253). La cobertura y los límites están en docs/phase-2/test-audit.md.

## Fase 3 — Catálogo de planes, precios, límites y entitlement

**Pruebas obligatorias de esta fase:** cada caso de uso y cada acción debe tener escenarios positivos/negativos, límites y tipos inválidos, duplicados/concurrencia, permisos/aislamiento, estados, fallos/reintentos, integridad y redacción aplicables. Registrar requisito→test→ejecución CI; no se aplaza a Fase 8.


- [x] Planes y versiones inmutables de precio/moneda/periodo; cambios con vigencias explícitas.
- [x] Capacidades, límites, cuotas, políticas de excedente y restricciones por entorno.
- [x] Evaluación determinista del entitlement por tenant, plan y fecha efectiva.
- [x] Ledger durable de consumo/cuotas y protección contra concurrencia y replay, incluyendo replay estable de la respuesta original después de consumos posteriores y rechazo seguro de filas históricas sin snapshot.
- [x] API administrativa de catálogo y consulta tenant de su plan/consumo sin filtrar datos internos.
- [x] Contrato gRPC versionado y cliente tipado en gateway; mTLS, grants firmados y enforcement runtime pertenecen a Fase 5.
- [x] Outbox de catálogo/entitlements → JetStream → realtime journal, cursor de plataforma/tenant y señal Redis; traceparent W3C propagado.
- [x] Matriz de integración previa, límites N/A y evidencia de aceptación registrados.

Acta: docs/phase-3/acceptance.md. Matriz específica: docs/phase-3/integration-matrix.md. La aceptación usa PostgreSQL, Redis y JetStream reales; prueba inmutabilidad, rollback, replay original, concurrencia, RLS y entrega de eventos de catálogo/cuota al journal realtime. PR #7 se integró tras CI run 41319415556 en success sobre su HEAD exacto. Esta fase corresponde a construcción y no exige despliegue productivo.

**Salida:** pruebas reales cubren límites exactos, excedentes, replay original, concurrencia, cambio versionado de plan, fechas, aislamiento, BFF/gRPC, gateway contract client y entrega realtime con cursor.

## Fase 4 — Suscripciones y facturación de uso Payvia

**Estado al 2026-11-09:** implementación parcial; PR #12 entrega un slice verificable de la Fase 4 y su HEAD `fb5696b44483f927aa53faab423580e4abd283cb` pasó todos los jobs de [CI #42752212426](https://github.com/programadorkevinsvega-sys/Ruta-pay/actions/runs/42752212426). La aprobación de CI no cierra la fase. PR #12 incluye el ciclo de pagos de compradores y el módulo independiente `platform_billing`: registro idempotente de consumo, agregación por periodo, facturas internas draft/issued, partidas inmutables, snapshot SHA-256, ledger con asientos balanceados, Outbox/Inbox durable, relay JetStream y ciclo inicial de intentos de recaudo SaaS aislado de `payments`. Se conectaron la migración coordinada, los permisos del rol runtime y las pruebas PostgreSQL de aislamiento, concurrencia, replay, recuperación de leases y rollback. La continuación de Fase 4 se rastrea en el PR #16; esta división no elimina requisitos ni declara la fase completa. Siguen pendientes el consumer runtime para `quota.consumed`, scheduler y ciclo de suscripciones, decisiones económicas aplicables, adapter/callbacks Wompi SaaS, validación Sandbox, operación saliente de cobros de compradores, decisiones B-EC aplicables y las pruebas de recuperación indicadas abajo. El Alcance A y el Alcance B permanecen abiertos.

**Registro de decisiones pendientes:** [docs/phase-4/decision-register.md](docs/phase-4/decision-register.md). Separa las decisiones económicas que requieren aprobación de las resoluciones técnicas. No aprueba precios, impuestos, políticas comerciales ni capacidades de proveedores.

**Separación de facturación interna y fiscal:** [ADR-0012](docs/adr/ADR-0012-separacion-billing-interno-integracion-fiscal.md) y el contrato [billing_fiscal_integration.proto](crates/platform_contracts/proto/billing_fiscal_integration.proto) establecen que una invoice interna emitida por Payvia no es una factura electrónica válida ante DIAN. El contrato versionado prepara la futura integración por eventos/webhook/API con un servicio fiscal independiente. La emisión fiscal no está implementada ni se marca como entregable completado de Fase 4.

**Matriz de integración y evidencia:** [docs/phase-4/integration-matrix.md](docs/phase-4/integration-matrix.md). La matriz conserva los límites de cada prueba y los componentes que aún no cuentan con implementación o evidencia.

**Pruebas obligatorias de esta fase:** cada caso de uso y cada acción debe tener escenarios positivos/negativos, límites y tipos inválidos, duplicados/concurrencia, permisos/aislamiento, estados, fallos/reintentos, integridad y redacción aplicables. Registrar requisito → test → ejecución CI; no se aplaza a Fase 8.

### Entregables implementados y verificados — Alcance B

Los siguientes checks se limitan al slice inicial de creación/consulta de Payment Intents y a los escenarios Outbox/realtime expresamente probados. No certifican el ciclo completo de transacciones ni el procesamiento de pagos por un proveedor.

- [x] Agregado inicial Payment Intent propiedad de `payments`: UUID, tenant y entorno, importe entero positivo en unidades menores, validación sintáctica de moneda y método, referencia opaca opcional y único estado persistido `created`. La creación/consulta funciona mediante REST → BFF → gRPC → módulo; el estado `created` no representa autorización, captura, éxito ni liquidación.
- [x] Autorización de creación y consulta mediante los scopes existentes `payment_intents.create` y `payment_intents.read`, conservando API Keys bajo `identity_access`. Aceptación HTTP real cubre credencial ausente, clave revocada, scope insuficiente, tenant y entorno.
- [x] Idempotencia de creación por tenant + entorno + operación versionada + clave; huella SHA-256 del payload normalizado, replay del snapshot original y conflicto ante payload diferente. Constraint PostgreSQL y prueba con 12 solicitudes concurrentes verifican una sola creación.
- [x] Aislamiento de lectura y persistencia por tenant/entorno mediante filtros explícitos y RLS forzada; pruebas PostgreSQL reales rechazan accesos cross-tenant y cross-environment.
- [x] Auditoría de creación, replay y lectura en la misma transacción que la operación correspondiente, con actor, recurso, resultado y correlación; las pruebas verifican que el secreto de API Key no se persiste.
- [x] Escritura atómica de Payment Intent, registro idempotente, snapshot, auditoría y evento inicial `payment_intent.created` en Outbox.
- [x] Relay Outbox con claim `FOR UPDATE SKIP LOCKED`, lease y token propietario; los propietarios vencidos/obsoletos no pueden renovar, confirmar, reprogramar ni poner eventos en cuarentena.
- [x] Timeouts independientes de 10 segundos para publicación y ACK; backoff exponencial con jitter acotado; `Nats-Msg-Id` estable y confirmación PostgreSQL solo después del ACK JetStream.
- [x] Cuarentena durable de errores permanentes de contrato, conservando la fila/payload y excluyéndolos de claims automáticos. Están probados con PostgreSQL/JetStream reales los escenarios de lease vencido, recuperación tras rechazo del stream, dos relays concurrentes y cuarentena permanente.
- [x] Integración inicial con journal realtime: persistencia del envelope antes del ACK, señal Redis y recuperación por cursor con aislamiento tenant, según el test de aceptación integrado.

**Evidencia:** [CI #913](https://github.com/programadorkevinsvega-sys/Ruta-pay/actions/runs/41716834260) y [CI #914](https://github.com/programadorkevinsvega-sys/Ruta-pay/actions/runs/41717663987) son evidencia histórica de slices anteriores. [CI #1017](https://github.com/programadorkevinsvega-sys/Ruta-pay/actions/runs/42495309192) terminó cancelado y no se usa como aceptación. La evidencia vigente del slice de PR #12 es [CI #42752212426](https://github.com/programadorkevinsvega-sys/Ruta-pay/actions/runs/42752212426), exitoso sobre el HEAD exacto `fb5696b44483f927aa53faab423580e4abd283cb`; todos sus jobs finalizaron en success. El Sandbox Wompi y los requisitos que se continúan en PR #16 no quedan validados por ese run.

### Base técnica del ciclo de pagos — avance parcial

El código de esta rama introduce la base de dominio y el contrato neutral documentados en [ADR-0011](docs/adr/ADR-0011-payment-lifecycle-and-normalized-provider-events.md). Estos elementos no equivalen a una integración operativa ni cierran los entregables completos:

- [x] Modelos de dominio `PaymentAttempt` y `PaymentTransaction`; validaciones de identidad, ownership, secuencia, proveedor, referencia e importe; estados canónicos separados; guards forward-only y terminales; transición `Pending → Authorized → Succeeded`; control unitario de timestamps y `outcome_unknown`; contrato Protobuf neutral `NormalizedProviderPaymentEventV1`. El slice de modelos tuvo evidencia histórica en [CI #942](https://github.com/programadorkevinsvega-sys/Ruta-pay/actions/runs/41753921841), SHA `c036f0010fa8140b1a8809ffa2d6be3c3e190f71`; el código presente en PR #12 está además incluido en el CI exitoso de su HEAD `fb5696b44483f927aa53faab423580e4abd283cb` ([CI #42752212426](https://github.com/programadorkevinsvega-sys/Ruta-pay/actions/runs/42752212426)). Esto no acredita operación de pagos ni aceptación de Sandbox.
- [x] Persistencia PostgreSQL conectada a repositorios/casos de uso: RLS/constraints, idempotencia por tenant+entorno+intent+key+fingerprint, inbox durable, casos/attempts de reconciliación, auditoría y Outbox transaccionales. Incluye bloqueo de segundo intento mientras no se aprueben retries, transición optimista intent+attempt, caso durable por `outcome_unknown`, pruebas de ownership/RLS, concurrencia de attempts e inbox, rollback inducido por fallo Outbox y publicación JetStream de lifecycle events. **Automatización validada en el HEAD de PR #12 por CI #42752212426; la fase sigue parcial.**
- [x] API/contratos de creación de intentos, consulta de intentos/transacciones y actualización de estado del intent, con scopes separados y aceptación HTTP→BFF→gRPC→módulo. PR #12 agrega RPCs `CreatePaymentAttempt`, `ListPaymentAttempts`, `ListPaymentTransactions` y `UpdatePaymentIntentStatus`, endpoints REST/OpenAPI y aceptación HTTP real. **Automatización validada por CI #42752212426; no acredita el ciclo completo de transacciones.**
- [x] Ingestión autenticada de callbacks Wompi: validación del checksum oficial y de propiedades de la transacción, publicación durable del evento y autenticación HMAC del productor entre gateway y plataforma. La identidad declarada en el envelope no se usa como autenticación por sí sola. Incluye controles de audiencia, key ID, firma y rechazo ante alteración/configuración inválida. **Automatización validada por CI #42752212426; la aceptación de proveedor contra Wompi Sandbox sigue pendiente y se rastrea en PR #16.**
- [x] Worker durable de reconciliación Wompi: consume órdenes autenticadas, consulta el estado autoritativo por ID de transacción, contrasta referencia/importe/moneda y devuelve resultados firmados; la capa de servicio de plataforma aplica resultados autenticados de forma transaccional y conserva los casos inconclusos para revisión manual. **El flujo está automatizado a nivel de servicio con evidencia histórica en CI #42752212426; el consumidor `payment_lifecycle_consumer.rs` existe pero no está registrado en `event_workers.rs`, por lo que el runtime de plataforma todavía no recibe esos eventos. Wompi Sandbox y credenciales válidas siguen pendientes en PR #16.**

### Entregables de Fase 4 aún pendientes o bloqueados

- [ ] Completar la validación operativa del slice Wompi de PR #12 contra el Sandbox oficial con cuenta/credenciales válidas, incluyendo callback real, autenticación, consulta autoritativa, discrepancias, timeout/outcome_unknown y reconciliación. La automatización de PR #12 pasa CI; no hay evidencia de Sandbox real. La aceptación externa se continúa en PR #16 y permanece bloqueada hasta disponer de cuenta/credenciales de sandbox autorizadas.
- [ ] Completar los escenarios de eventos tardíos, duplicados y conflictos de proveedor que la matriz marque como no cubiertos; mantener los casos ambiguos en revisión manual y nunca inferir éxito por timeout.
- [ ] Definir e implementar captura, cancelación, expiración y reembolsos totales/parciales únicamente después de aprobar B-EC-07..13 (autorización/captura, vigencia, cancelación, reintentos, cambio de proveedor y política/límites de reembolsos). No se crean comandos, endpoints ni estados para estas operaciones mientras sigan sin aprobación.
- [ ] Completar el cobro a compradores de los tenants mediante operaciones salientes autorizadas y adapters reales, separado del recaudo SaaS que Payvia realiza a sus tenants. La entrada de callbacks y la reconciliación Wompi no equivalen a implementar la creación/captura saliente de un cobro.
- [ ] Completar ciclo de suscripción y periodos; conectar el consumo de entitlements al módulo `platform_billing` mediante consumer idempotente; implementar pricing únicamente desde decisiones aprobadas y generación periódica de invoices. La base de medición, invoice interna, partidas inmutables, snapshot y ledger ya está añadida en PR #12 y validada por CI #42752212426; faltan decisiones aprobadas y completar integración/runtime.
- [ ] Completar el cálculo comercial de cobros Payvia sin reutilizar montos/fees de transacciones de compradores. La base de snapshot reproducible SHA-256 y ledger balanceado ya existe en `platform_billing` y está incluida en el CI exitoso de PR #12; siguen pendientes pricing aprobado, reglas de periodo/cobro y aceptación contable.
- [ ] Completar adapter `platform_billing_wompi`, cuenta/credenciales propias de Payvia, callback autenticado, consulta autoritativa y reconciliación. La base de `collection_attempts` está aislada en `platform_billing`, valida importe/moneda de la invoice, bloquea una nueva clave de reintento comercial y registra la contabilización balanceada del recaudo exitoso; todavía no llama Wompi ni implementa callbacks.
- [ ] Implementar la integración runtime con un servicio fiscal externo mediante eventos, webhook autenticado o API, usando el contrato versionado de ADR-0012. La emisión/consulta del documento fiscal y sus artefactos pertenecen al microservicio/proyecto fiscal; no crear `invoice_factus` ni implementar DIAN dentro de plataforma.
- [ ] Implementar `notification_resend` para correo transaccional/operativo, despachado desde Outbox con idempotencia, reintentos clasificados y trazabilidad.
- [ ] Completar estados de pago/reintentos y conciliación de la factura, sin duplicar efectos financieros.
- [ ] Implementar el consumer runtime de `platform_billing` y de eventos de pagos/reconciliación: el worker activo de `platform_runtime` solo incluye `billing_usage_consumer`, `consumers`, `membership_consumer`, `nats_auth`, `realtime_consumer` y `relays`; `payment_lifecycle_consumer.rs` está huérfano. El relay JetStream del Outbox ya está conectado y cuenta con aceptación histórica de entrega, ACK y recuperación del crash-window, pero faltan el registro/arranque del consumidor de lifecycle, los consumidores de resultados fiscales y eventos de mora/suspensión/suscripción, y la verificación runtime del flujo completo.
- [ ] Completar notificaciones y recuperación realtime para las aplicaciones pertinentes.
- [ ] Completar pruebas de caída/reinicio físico del proceso NATS, reconexión de socket, restart del consumidor, WebSocket autenticado y recuperación de cliente; la recuperación ante stream ausente/restaurado ya probada no demuestra estos escenarios.
- [ ] Completar pruebas de fallo/rollback total de PostgreSQL y los demás escenarios de fallos aún señalados en la matriz.

**Bloqueos y dependencias:** las decisiones económicas A-EC/B-EC que correspondan deben aprobarse antes de implementar cálculos o políticas comerciales; la base técnica no asigna tarifas ni convierte automáticamente todo consumo de cuotas en consumo facturable; la cuenta, credenciales y sandbox oficial de Wompi y la configuración de Resend deben validarse antes de certificar sus adapters. La integración fiscal externa requiere seleccionar/definir el servicio dueño, acordar su contrato operativo y probar su sandbox; no es un adapter fiscal de este backend. mTLS, signed grants y enforcement cross-backend permanecen asignados a Fase 5 y no se implementan ni se sustituyen en esta fase.

**Salida de Fase 4:** solo podrá declararse cerrada cuando ambos alcances tengan decisiones aprobadas, implementación completa, pruebas reales positivas/negativas/límites/concurrencia/permisos/aislamiento/estados/fallos/reintentos/integridad/redacción, integraciones externas verificadas y trazabilidad requisito → test → ejecución CI sobre el SHA final. Los checks completados arriba no eliminan los pendientes de esta sección.

### Extensibilidad de proveedores propios

Los módulos de dominio invocan contratos neutrales al proveedor y el composition root registra adapters por identidad y capacidades. `platform_billing_wompi` y `notification_resend` son adapters previstos de plataforma, aún no creados en el checkout. La emisión fiscal no se implementa como adapter dentro de este backend: `platform_billing` publica una invoice interna inmutable mediante el contrato de ADR-0012 y recibe el estado de integración fiscal desde un servicio independiente. Incorporar o retirar ese servicio modifica el adapter/registro de integración, no las reglas de billing ni el bounded context `payments`. La baja conserva historial financiero, auditoría y referencias externas; solo bloquea nuevas solicitudes según política de transición y reconciliación.

Referencias oficiales para adapters propios: [Wompi — ambientes y llaves](https://docs.wompi.co/docs/colombia/ambientes-y-llaves/) y [Resend — envío de correo](https://resend.com/docs/api-reference/emails/send-email). La documentación de cualquier servicio fiscal se incorporará cuando se seleccione el sistema externo responsable. Revalidar contratos y capacidades durante cada integración; no asumir una forma común de autenticación, firma o reintento.

## Fase 5 — Decisión de autorización y concesiones para el backend de pasarelas

**Pruebas obligatorias de esta fase:** cada caso de uso y cada acción debe tener escenarios positivos/negativos, límites y tipos inválidos, duplicados/concurrencia, permisos/aislamiento, estados, fallos/reintentos, integridad y redacción aplicables. Registrar requisito→test→ejecución CI; no se aplaza a Fase 8.


- [ ] Contrato gRPC versionado `ExecuteAuthorizedGatewayOperation` y `ReportVerifiedProviderEvent` (o contratos versionados equivalentes).
- [ ] Autenticación mutua TLS/mTLS, identidad de servicio rotatoria y autorización por método/scope.
- [ ] Política por tenant, API Key, entorno, cuenta proveedor, plan, cuota, operación, monto/moneda y estado de cuenta.
- [ ] Concesión firmada de corta duración y uso único/Idempotency-Key, ligada al comando y verificable por pasarelas.
- [ ] Decisiones tipadas: allow/deny y razón estable segura; no exponer reglas internas o datos de otros tenants.
- [ ] Denegación cerrada ante timeout de decisión, revocación, concesión expirada o alterada y versión incompatible.
- [ ] Pruebas de contrato/conformidad compartidas y propagación de `correlation_id`/`trace_id`.
- [ ] Pruebas negativas y resiliencia: certificado inválido/expirado/rotado, caller no autorizado, payload grande/malformado, rate limit, replay, deadline, desconexión y recuperación idempotente.
- [ ] Configuración de credenciales tenant llega por BFF→plataforma→gRPC mTLS→`gateway_credentials`; no se persiste en plataforma ni se publica en NATS.

**Salida:** plataforma solo envía operaciones que ha autorizado y pasarelas no puede ejecutarlas sin concesión vigente válida; matriz de errores y recuperación aprobada.

## Fase 6 — Auditoría, eventos y realtime

**Pruebas obligatorias de esta fase:** cada caso de uso y cada acción debe tener escenarios positivos/negativos, límites y tipos inválidos, duplicados/concurrencia, permisos/aislamiento, estados, fallos/reintentos, integridad y redacción aplicables. Registrar requisito→test→ejecución CI; no se aplaza a Fase 8.


- [ ] Auditoría inmutable de administración, authz, tenant, plan, precio, límite y facturación.
- [ ] Outbox en la transacción de negocio y relay durable JetStream.
- [ ] Consumers durable idempotentes y DLQ/replay con permisos operativos.
- [ ] Realtime multi-replica con `event_id`, cursor, aggregate version, scope, deduplicación, orden y huecos.
- [ ] WebSocket por BFF autenticado; TanStack Query central en tenant/admin y recuperación REST por cursor/snapshot.
- [ ] Redis Pub/Sub solo fan-out efímero, reconexión acotada y resuscripción.

**Salida:** restart/reconnect tests sobre PostgreSQL/Redis/NATS reales de desarrollo prueban replay, reparación REST, permisos, orden y no pérdida confirmada.

## Fase 7 — Frontends independientes

**Pruebas obligatorias de esta fase:** cada caso de uso y cada acción debe tener escenarios positivos/negativos, límites y tipos inválidos, duplicados/concurrencia, permisos/aislamiento, estados, fallos/reintentos, integridad y redacción aplicables. Registrar requisito→test→ejecución CI; no se aplaza a Fase 8.
- [ ] Aplicación tenant: registro/invitación, plan/uso, suscripción/facturas, API Keys y estado de cuenta.
- [ ] Aplicación administración: tenants, catálogo/versiones, precios, límites, consumo, facturación, autorización y auditoría.
- [ ] Sesiones, permisos, navegación, cliente API y caché separados; ambas apps consumen exclusivamente BFF REST/OpenAPI/WebSocket autenticado.
- [ ] UX de denegación, cuota agotada, error recuperable, conexión perdida y datos actualizándose.
- [ ] Pruebas UI propias sin usarlas como sustituto de aceptación HTTP→BFF→gRPC real.

**Salida:** pruebas de permisos y contratos para ambas aplicaciones; frontend no accede a PostgreSQL, Redis, NATS, gRPC interno o servicio pasarela directamente.

## Fase 8 — Calidad, seguridad, resiliencia y rendimiento

**Pruebas obligatorias de esta fase:** cada caso de uso y cada acción debe tener escenarios positivos/negativos, límites y tipos inválidos, duplicados/concurrencia, permisos/aislamiento, estados, fallos/reintentos, integridad y redacción aplicables. Registrar requisito→test→ejecución CI; no se aplaza a Fase 8.


- [ ] Unitarias, properties, integración, E2E de frontera, contratos, aislamiento tenant y autorización.
- [ ] Pruebas reales de caídas/reinicios PostgreSQL/Redis/JetStream en servicios de desarrollo documentados; nunca producción.
- [ ] Seguridad de sesiones, API Keys, SSRF, rate limit, replay, auditoría, secretos y separación de roles.
- [ ] Carga/concurrencia k6, benchmark de decisiones authz y pruebas de saturación/recuperación.
- [ ] Fuzzing de parsers expuestos y revisión de dependencias, SAST y configuración.
- [ ] SLO, dashboards, alertas, runbooks y reporte de cobertura de flujos/errores críticos.

**Salida:** no hay defectos críticos/altos abiertos ni criterios bloqueados presentados como pasados; evidencia reproducible y limitaciones registradas.

## Fase 9 — Operación y piloto

**Pruebas obligatorias de esta fase:** cada caso de uso y cada acción debe tener escenarios positivos/negativos, límites y tipos inválidos, duplicados/concurrencia, permisos/aislamiento, estados, fallos/reintentos, integridad y redacción aplicables. Registrar requisito→test→ejecución CI; no se aplaza a Fase 8.
- [ ] Despliegue seguro, entornos separados, backups/restauración, migraciones coordinadas y rotación de claves.
- [ ] Runbooks de tenant suspendido, deuda, reintento/reconciliación, authz caída, replay y recuperación realtime.
- [ ] Piloto, soporte, términos/privacidad y cumplimiento aplicable.
- [ ] Lanzamiento solo tras demostrar aislamiento, billing, autorización, trazabilidad, recuperación y conciliación.

## Registro de integración obligatorio por subfase

| Frontera | Decisión/diseño previo | Evidencia de aceptación |
|---|---|---|
| PostgreSQL y migraciones | schema dueño, transacción, rollback/compatibilidad | migración aplicada y pruebas reales de aislamiento/consistencia |
| Frontend → HTTP/OpenAPI → BFF | apps y usuario/permiso | aceptación automatizada del endpoint y envelope |
| BFF → módulo plataforma (gRPC) | método, contrato y contexto | propagación de identidad, error y traza |
| Plataforma → backend pasarela | decisión, concesión ligada al comando, mTLS y versión | grant válido/alterado/expirado, denegación previa y contrato real |
| Redis | uso TTL o justificación N/A | degradación/reconexión/re-suscripción |
| NATS/Outbox | evento, dueño, consumer, replay o justificación N/A | redelivery/idempotencia y correlación |
| Realtime/recuperación | audiencia, cursor, WebSocket, REST snapshot | orden, huecos, reconexión y autorización |
| Errores/telemetría | clase, código, redacción, duración | fallo diagnóstico + cierre correlacionados |

## Estado de referencia — 2026-11-09

- Fase 0 — Alcance documental integrado; PR #3 y CI 41579115662 exitosos. Siguen abiertos trazabilidad automatizada amenaza→control→prueba, consistencia semántica y revalidación reproducible, según docs/phase-0/test-audit.md.
- Fase 1 — Runtime y pruebas ampliadas integrados; PR #4 y CI 41578015530 exitosos. Siguen abiertos matriz de configuración/readiness, DSN Sentry, APP_VERSION y pruebas repetibles de degradación/shutdown, según docs/phase-1/test-audit.md.
- Fase 2 — Identidad, tenants, aislamiento y realtime integrados mediante PR #2 y PR #5. CI 41237702253 exitoso con Rust, frontends y Playwright E2E.
- Fase 3 — Catálogo, precios, límites y entitlements integrados mediante PR #7; CI 41319415556 exitoso sobre el HEAD de PR. La aceptación formal permanece abierta hasta reconciliar los criterios 1–7 en un único HEAD final, como exige docs/phase-3/acceptance.md.
- Fase 4 — PR #12 contiene un slice parcial; CI #42752212426 pasó sobre su HEAD `fb5696b44483f927aa53faab423580e4abd283cb`. La continuación, incluidos los entregables funcionales todavía pendientes, se organiza en PR #16. Permanecen pendientes Sandbox Wompi, cobros salientes de compradores, Alcance A de suscripciones/facturación SaaS Payvia, decisiones comerciales, aceptación de integraciones externas y pruebas de recuperación indicadas arriba. La Fase 4 no está cerrada; Fase 5–9 no se declaran iniciadas por esta división.
- Fases 5–9 — No iniciar hasta completar los criterios aplicables de Fase 4. Los grants/mTLS obligatorios siguen asignados a Fase 5.
- PR #6 establece matrices obligatorias de pruebas por caso de uso. PR #8 fija máximo absoluto 400 líneas físicas por archivo Rust; 200 es preferido cuando la cohesión lo permita.

Consulta PROJECT_STATUS.md para SHAs, merge commits, runs y estado de los demás componentes. La integración de Fases 0–3 no implica que pagos, proveedores, billing ni el backend de pasarelas estén terminados.
