# Conectar una aplicación a los servicios de infraestructura pay-core

Usa este documento cuando un backend, BFF, worker o proceso necesite conectarse
a PostgreSQL, Redis, NATS o step-ca. Todos estos servicios están desplegados
en VMs independientes, funcionando con mTLS y credenciales obtenidas de AWS
Secrets Manager y Parameter Store vía IAM Roles Anywhere.

Este documento no instala ni configura los servicios de infraestructura —
eso está en `infra/postgres/`, `infra/redis-native/`, `infra/nats/nats-nativo/`
y `infra/step-ca/`. Este documento explica cómo las **aplicaciones** se conectan
a ellos.

---

## Topología real de VMs en staging

| Servicio | VM Tailscale | Usuario SSH | IP Tailscale |
|---|---|---|---|
| step-ca (CA) | `secretos.tail4eafc5.ts.net` | `root` | `100.108.65.52` |
| PostgreSQL primario + réplica | `postgres.tail4eafc5.ts.net` | `ubuntu` | `100.124.217.53` |
| Redis | `redis-rag` (nodo Tailscale `redis`) | `ubuntu` | `100.83.115.18` |
| NATS | `nats.tail4eafc5.ts.net` | `ubuntu` | `100.124.106.99` |

**Cada servicio vive en su propia VM.** No hay servicios de infraestructura en la VM
de step-ca (`secretos`) salvo step-ca y node_exporter. No mezcles servicios entre VMs.

---

## Antes de empezar

### La aplicación necesita identidad mTLS propia

Cada proceso que se conecta a PostgreSQL, Redis o NATS debe tener:
- Su propio certificado mTLS emitido por step-ca
- Su propio perfil AWS (`pay-core-staging`) en `/root/.aws/config` usando `aws_signing_helper`
- Su propio rol IAM con permisos mínimos en `aws-stack-2` (cuenta `965010002417`)

Si la aplicación aún no tiene certificado ni identidad AWS, seguir primero
`infra/step-ca/ENROLL-SERVICE.md` completo antes de continuar aquí.

### Perfil AWS correcto — siempre `pay-core-staging`

```
Cuenta:    965010002417  (aws-stack-2)
Región:    us-east-1
Perfil:    pay-core-staging
```

**Nunca usar el perfil `default`** — apunta a la cuenta `939529920494` que no tiene
los recursos de pay-core. Verificar siempre antes de cualquier operación AWS:

```bash
AWS_PROFILE=pay-core-staging aws sts get-caller-identity
# Debe devolver Account: 965010002417
```

**Perfiles con nombre distinto en VMs existentes:** algunas VMs tienen el perfil
nombrado diferente por instalaciones anteriores (`pay-core-postgres`,
`pay-core-staging-nats`). El nombre canónico es `pay-core-staging`. El
`/root/.aws/config` debe tener ambos nombres apuntando al mismo rol hasta que
se unifiquen. Los scripts de infra usan `${AWS_PROFILE:-pay-core-staging}`.

### Perfil IAM que necesita el rol para leer secretos

El perfil AWS en la VM usa `credential_process` con `aws_signing_helper` y el
certificado mTLS de esa VM. Ejemplo de `/root/.aws/config` correcto:

```ini
[profile pay-core-staging]
region = us-east-1
credential_process = /usr/local/bin/aws_signing_helper credential-process \
  --certificate /etc/pay-core/credentials/<servicio>-vm/service.crt \
  --private-key /etc/pay-core/credentials/<servicio>-vm/service.key \
  --trust-anchor-arn arn:aws:rolesanywhere:us-east-1:965010002417:trust-anchor/d541efc6-944f-4daa-94fe-2f47f549e931 \
  --profile-arn arn:aws:rolesanywhere:us-east-1:965010002417:profile/<PROFILE-ID> \
  --role-arn arn:aws:iam::965010002417:role/pay-core-staging-<servicio>-vm \
  --region us-east-1
```

---

## PostgreSQL

### Estado actual del cluster

PostgreSQL corre en `postgres.tail4eafc5.ts.net` con **dos instancias en la misma VM**:

| Instancia | Puerto | Uso | Acceso |
|---|---|---|---|
| Primario (escritura) | `5432` | INSERT, UPDATE, DELETE, DDL | Tailscale + localhost |
| Réplica (lectura) | `5433` | SELECT, queries de solo lectura | Tailscale + localhost |
| PgBouncer (pool) | `6432` | Pool hacia el primario | Tailscale |

La réplica está en streaming replication async del primario. Los backends deben usar
**el primario para escritura y la réplica para lectura** — nunca un solo endpoint.

### Cómo conectarse desde una aplicación

**Paso 1 — Obtener las credenciales desde Secrets Manager:**

```bash
AWS_PROFILE=pay-core-staging aws secretsmanager get-secret-value \
  --secret-id "pay-core/staging/postgres/<nombre-app>" \
  --query SecretString --output text
```

Formato del secreto:
```json
{
  "host": "postgres.tail4eafc5.ts.net",
  "port_write": 5432,
  "port_read": 5433,
  "dbname": "pay-core",
  "username": "<usuario-de-la-app>",
  "password": "<contraseña>"
}
```

Si el secreto no existe para tu aplicación, crearlo en `aws-stack-2` con permisos
mínimos para ese usuario PostgreSQL específico.

**Paso 2 — Obtener el CA bundle desde Parameter Store:**

```bash
AWS_PROFILE=pay-core-staging aws ssm get-parameter \
  --name /pay-core/staging/pki/step-ca/root-ca-pem \
  --query "Parameter.Value" --output text \
  | tee /etc/pay-core/credentials/<app>/root_ca.crt > /dev/null

AWS_PROFILE=pay-core-staging aws ssm get-parameter \
  --name /pay-core/staging/pki/step-ca/intermediate-ca-pem \
  --query "Parameter.Value" --output text \
  | tee /etc/pay-core/credentials/<app>/intermediate_ca.crt > /dev/null

cat /etc/pay-core/credentials/<app>/root_ca.crt \
    /etc/pay-core/credentials/<app>/intermediate_ca.crt \
    > /etc/pay-core/credentials/<app>/ca-bundle.crt

# Verificar
openssl verify -CAfile /etc/pay-core/credentials/<app>/ca-bundle.crt \
  /etc/pay-core/credentials/<app>/service.crt
# Debe responder: OK
```

**Paso 3 — Cadenas de conexión con mTLS:**

Escritura (primario, puerto 5432):
```
postgresql://<usuario>:<contraseña>@postgres.tail4eafc5.ts.net:5432/pay-core?sslmode=verify-full&sslrootcert=/etc/pay-core/credentials/<app>/ca-bundle.crt&sslcert=/etc/pay-core/credentials/<app>/service.crt&sslkey=/etc/pay-core/credentials/<app>/service.key
```

Lectura (réplica, puerto 5433):
```
postgresql://<usuario>:<contraseña>@postgres.tail4eafc5.ts.net:5433/pay-core?sslmode=verify-full&sslrootcert=/etc/pay-core/credentials/<app>/ca-bundle.crt&sslcert=/etc/pay-core/credentials/<app>/service.crt&sslkey=/etc/pay-core/credentials/<app>/service.key
```

**Paso 4 — Verificar la conexión antes de arrancar la app:**

```bash
# Escritura
psql "postgresql://<usuario>:<contraseña>@postgres.tail4eafc5.ts.net:5432/pay-core?sslmode=verify-full&sslrootcert=/etc/pay-core/credentials/<app>/ca-bundle.crt&sslcert=/etc/pay-core/credentials/<app>/service.crt&sslkey=/etc/pay-core/credentials/<app>/service.key" \
  -c "SELECT pg_is_in_recovery(), current_user, inet_server_addr(), inet_server_port();"

# Lectura
psql "postgresql://<usuario>:<contraseña>@postgres.tail4eafc5.ts.net:5433/pay-core?sslmode=verify-full&sslrootcert=/etc/pay-core/credentials/<app>/ca-bundle.crt&sslcert=/etc/pay-core/credentials/<app>/service.crt&sslkey=/etc/pay-core/credentials/<app>/service.key" \
  -c "SELECT pg_is_in_recovery(), current_user, inet_server_addr(), inet_server_port();"
```

El primario debe devolver `pg_is_in_recovery = f`, la réplica `t`.

### PgBouncer

PgBouncer escucha en `postgres.tail4eafc5.ts.net:6432` y hace pool hacia el primario.
Úsalo para escritura cuando la aplicación no gestione su propio pool.
Ver `docs/rules/pay-core_Connection_Pooling_PostgreSQL.md` para la política de pools.

### Rol IAM que necesita la aplicación

```json
{
  "Effect": "Allow",
  "Action": ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"],
  "Resource": "arn:aws:secretsmanager:us-east-1:965010002417:secret:pay-core/staging/postgres/<nombre-app>*"
}
```

Más los permisos de Parameter Store para leer el CA bundle (ya incluidos en el rol
`pay-core-staging-postgres-vm` y deben incluirse en cualquier rol de aplicación):

```json
{
  "Effect": "Allow",
  "Action": "ssm:GetParameter",
  "Resource": [
    "arn:aws:ssm:us-east-1:965010002417:parameter/pay-core/staging/pki/step-ca/*"
  ]
}
```

### Error común — perfil AWS mal nombrado en la VM postgres

La VM postgres tiene históricamente el perfil nombrado `pay-core-postgres`.
Todos los scripts y aplicaciones deben usar `pay-core-staging`. El archivo
`/root/.aws/config` debe tener ambos nombres apuntando al mismo rol para
compatibilidad hacia atrás hasta que se unifique.

---

## Redis

### Estado actual

Redis corre en `100.83.115.18` (nodo Tailscale `redis`).
TLS mTLS habilitado con ACL — usuario `default` desactivado.
Configuración activa en `/etc/redis/pay-core.conf` con `port 0` (plaintext
desactivado) y `tls-port 6379`.

| Puerto | Uso |
|---|---|
| `6379` en Tailscale | Redis TLS (mTLS requerido, `tls-auth-clients yes`) |
| `9100` | node_exporter HTTPS + basic auth |
| `9101` | process_exporter HTTPS + basic auth |
| `9121` | redis_exporter HTTP |

### Cómo conectarse

**Obtener credenciales ACL:**

```bash
AWS_PROFILE=pay-core-staging aws secretsmanager get-secret-value \
  --secret-id "pay-core/staging/redis/acl" \
  --query SecretString --output text
```

Formato:
```json
{
  "username": "pay-core-cache",
  "password": "<contraseña>"
}
```

**Cadena de conexión con mTLS:**

```
rediss://<username>:<password>@100.83.115.18:6379
```

Configuración TLS que el cliente debe pasar:
```
CA bundle:    /etc/pay-core/credentials/<app>/ca-bundle.crt
Certificado:  /etc/pay-core/credentials/<app>/service.crt
Clave:        /etc/pay-core/credentials/<app>/service.key
```

Verificar la conexión antes de arrancar:
```bash
redis-cli --tls \
  --cacert /etc/pay-core/credentials/<app>/ca-bundle.crt \
  --cert /etc/pay-core/credentials/<app>/service.crt \
  --key /etc/pay-core/credentials/<app>/service.key \
  -h 100.83.115.18 -p 6379 \
  --user pay-core-cache --pass <password> \
  ping
# Debe responder: PONG
```

### Reglas de uso obligatorias

- **Solo caché con TTL** — siempre `SET ... EX <segundos>` o `SETEX`
- **No es fuente de verdad** — si Redis cae, la app reconstruye desde PostgreSQL
- **No es canal de mensajería** — para eventos durables usar NATS JetStream

### Rol IAM que necesita la aplicación

```json
{
  "Effect": "Allow",
  "Action": ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"],
  "Resource": "arn:aws:secretsmanager:us-east-1:965010002417:secret:pay-core/staging/redis/acl*"
}
```

---

## NATS JetStream

### Estado actual

NATS corre en `nats.tail4eafc5.ts.net` (`100.124.106.99`), puerto `4222`.
JetStream está activo con stream `pay-core` configurado.

| Puerto | Uso |
|---|---|
| `4222` | Clientes mTLS (TLS requerido) |
| `8222` | HTTP monitoring — solo localhost |
| `7777` | Prometheus exporter HTTPS |
| `9100` | node_exporter HTTPS + basic auth |
| `9256` | process_exporter HTTPS + basic auth |

### Cómo conectarse

**Obtener credenciales del usuario ACL:**

```bash
AWS_PROFILE=pay-core-staging aws secretsmanager get-secret-value \
  --secret-id "pay-core/staging/nats/<nombre-app>" \
  --query SecretString --output text
```

**Cadena de conexión (Rust/async-nats):**

```rust
async_nats::ConnectOptions::new()
    .tls_client_config(/* CA bundle, cert y key de /etc/pay-core/credentials/<app>/ */)
    .user_and_password("<usuario>", "<contraseña>")
    .connect("tls://nats.tail4eafc5.ts.net:4222")
    .await?
```

### Reglas de uso obligatorias

- **JetStream** para eventos durables (Outbox/Inbox) — ver `docs/rules/pay-core_Transactional_Outbox_Inbox.md`
- **NATS Core** solo para fan-out efímero entre réplicas de un mismo servicio
- **No usar NATS como RPC** — para llamadas síncronas usar gRPC
- Consumir idempotentemente — asumir at-least-once delivery
- Cada aplicación tiene su propio namespace de subjects — no publicar en subjects ajenos

### Rol IAM que necesita la aplicación

```json
{
  "Effect": "Allow",
  "Action": ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"],
  "Resource": "arn:aws:secretsmanager:us-east-1:965010002417:secret:pay-core/staging/nats/<nombre-app>*"
}
```

---

## step-ca

```
VM:          secretos.tail4eafc5.ts.net  (root@100.108.65.52)
Puerto:      9000
URL:         https://secretos.tail4eafc5.ts.net:9000
Fingerprint: 2753516800467d8b151faa2f7ce5251eb43476a732c1b4c20d2c9ca86ecef76f
```

step-ca no es un servicio al que las aplicaciones se conecten directamente en runtime.
Su función es emitir certificados durante el enrolamiento. Ver `infra/step-ca/ENROLL-SERVICE.md`.

---

## Checklist de conexión para una aplicación nueva

- [ ] Seguido `infra/step-ca/ENROLL-SERVICE.md` completo — certificado mTLS emitido
- [ ] CA bundle (`root_ca.crt` + `intermediate_ca.crt` → `ca-bundle.crt`) creado con `tee`, no con `echo >`
- [ ] `openssl verify -CAfile ca-bundle.crt service.crt` responde `OK`
- [ ] Perfil `pay-core-staging` en `/root/.aws/config` apunta a cuenta `965010002417`
- [ ] `AWS_PROFILE=pay-core-staging aws sts get-caller-identity` devuelve rol correcto
- [ ] Prueba de acceso denegado fuera de scope falla con `AccessDeniedException`
- [ ] Secreto de PostgreSQL existe y la app puede leerlo con `pay-core-staging`
- [ ] Conexión a primario (`5432`) verificada — `pg_is_in_recovery = f`
- [ ] Conexión a réplica (`5433`) verificada — `pg_is_in_recovery = t`
- [ ] Secreto de Redis existe y la app puede leerlo (si usa Redis)
- [ ] Secreto de NATS existe y la app puede leerlo (si usa NATS)
- [ ] Timer de renovación de certificado instalado y activo

---

## Referencia rápida

| Servicio | Host Tailscale | Puerto escritura | Puerto lectura | Secreto AWS |
|---|---|---|---|---|
| PostgreSQL primario | `postgres.tail4eafc5.ts.net` | `5432` | — | `pay-core/staging/postgres/<app>` |
| PostgreSQL réplica | `postgres.tail4eafc5.ts.net` | — | `5433` | mismo secreto |
| PgBouncer | `postgres.tail4eafc5.ts.net` | `6432` | — | mismo secreto |
| Redis (TLS mTLS) | `100.83.115.18` | `6379` | — | `pay-core/staging/redis/acl` |
| NATS JetStream | `nats.tail4eafc5.ts.net` | `4222` | — | `pay-core/staging/nats/<app>` |
| step-ca | `secretos.tail4eafc5.ts.net` | `9000` | — | — |

| Recurso IAM | ARN |
|---|---|
| Trust Anchor | `arn:aws:rolesanywhere:us-east-1:965010002417:trust-anchor/d541efc6-944f-4daa-94fe-2f47f549e931` |
| Profile postgres VM | `arn:aws:rolesanywhere:us-east-1:965010002417:profile/ba9e2a58-adbd-4bc9-a773-4f493fcd97f9` |
| Profile redis VM | `arn:aws:rolesanywhere:us-east-1:965010002417:profile/7f545f3a-7f7f-42ef-8178-fc1d3cc0cc51` |
| Profile NATS VM | `arn:aws:rolesanywhere:us-east-1:965010002417:profile/450b2fe6-db78-4bab-a633-2a56b46f2f3e` |
| Profile step-ca VM | `arn:aws:rolesanywhere:us-east-1:965010002417:profile/f75fea0c-c48f-46bf-92ad-a0975811c3d8` |
| Rol postgres VM | `arn:aws:iam::965010002417:role/pay-core-staging-postgres-vm` |
| Rol redis VM | `arn:aws:iam::965010002417:role/pay-core-staging-redis-vm` |
| Rol NATS VM | `arn:aws:iam::965010002417:role/pay-core-staging-nats-vm` |
| Rol step-ca VM | `arn:aws:iam::965010002417:role/pay-core-staging-step-ca-vm` |

---

## Cómo conectar un backend Rust en runtime

### Regla fundamental

Las contraseñas y credenciales **nunca van en `.env`, archivos de configuración
ni en el repositorio**. El backend las lee de AWS Secrets Manager al arrancar,
las guarda en memoria y las usa para construir los connection pools. Si el
proceso reinicia, vuelve a leer de AWS.

### Qué va en el `.env` del backend

Solo referencias y coordenadas — nunca valores secretos:

```env
# Perfil AWS — el proceso usa su certificado mTLS para obtener credenciales
AWS_PROFILE=pay-core-staging

# IDs de secretos en Secrets Manager
POSTGRES_SECRET_ID=pay-core/staging/postgres/backend-core
REDIS_SECRET_ID=pay-core/staging/redis/acl
NATS_SECRET_ID=pay-core/staging/nats/backend-core

# Hosts y puertos (no secretos)
POSTGRES_HOST=postgres.tail4eafc5.ts.net
POSTGRES_PORT_WRITE=5432
POSTGRES_PORT_READ=5433
POSTGRES_DBNAME=pay-core
REDIS_HOST=100.83.115.18
REDIS_PORT=6379
NATS_HOST=nats.tail4eafc5.ts.net
NATS_PORT=4222

# Rutas a certificados mTLS del backend (generados al enrolar la VM)
TLS_CA_BUNDLE=/etc/pay-core/credentials/backend-core/ca-bundle.crt
TLS_CERT=/etc/pay-core/credentials/backend-core/service.crt
TLS_KEY=/etc/pay-core/credentials/backend-core/service.key
```

### Flujo de arranque del backend

```
1. Leer variables de entorno (hosts, puertos, secret IDs, rutas TLS)
2. Llamar a AWS Secrets Manager con AWS_PROFILE=pay-core-staging
3. Parsear el JSON del secreto → obtener usuario y contraseña
4. Construir connection strings en memoria
5. Inicializar pools de conexión con TLS/mTLS
6. Arrancar el servidor
```

Las credenciales nunca tocan disco, nunca aparecen en logs, nunca van al repo.

### Ejemplo Rust — leer secreto y construir pool PostgreSQL

```rust
use aws_config::BehaviorVersion;
use aws_sdk_secretsmanager::Client;
use serde::Deserialize;

#[derive(Deserialize)]
struct PostgresSecret {
    username: String,
    password: String,
}

async fn build_pg_pool(config: &AppConfig) -> Result<PgPool, Error> {
    // 1. Leer credenciales de AWS Secrets Manager
    let aws_cfg = aws_config::defaults(BehaviorVersion::latest()).load().await;
    let sm_client = Client::new(&aws_cfg);

    let secret = sm_client
        .get_secret_value()
        .secret_id(&config.postgres_secret_id)
        .send()
        .await?;

    let creds: PostgresSecret = serde_json::from_str(
        secret.secret_string().unwrap_or_default()
    )?;

    // 2. Construir connection string con mTLS
    let conn_str = format!(
        "postgresql://{}:{}@{}:{}/{}?\
         sslmode=verify-full&\
         sslrootcert={}&\
         sslcert={}&\
         sslkey={}",
        creds.username,
        creds.password,
        config.postgres_host,
        config.postgres_port_write,
        config.postgres_dbname,
        config.tls_ca_bundle,
        config.tls_cert,
        config.tls_key,
    );

    // 3. Crear pool — las credenciales quedan solo en memoria
    PgPoolOptions::new()
        .max_connections(10)
        .connect(&conn_str)
        .await
        .map_err(Into::into)
}
```

Para la réplica de lectura, usar el mismo secreto pero `postgres_port_read = 5433`.

### Ejemplo Rust — leer secreto y conectar Redis con TLS

```rust
use redis::AsyncCommands;

async fn build_redis_client(config: &AppConfig) -> Result<redis::Client, Error> {
    let aws_cfg = aws_config::defaults(BehaviorVersion::latest()).load().await;
    let sm_client = Client::new(&aws_cfg);

    let secret = sm_client
        .get_secret_value()
        .secret_id(&config.redis_secret_id)
        .send()
        .await?;

    #[derive(Deserialize)]
    struct RedisSecret { username: String, password: String }
    let creds: RedisSecret = serde_json::from_str(
        secret.secret_string().unwrap_or_default()
    )?;

    // rediss:// activa TLS; el cliente debe configurar el CA bundle
    let url = format!(
        "rediss://{}:{}@{}:{}",
        creds.username, creds.password,
        config.redis_host, config.redis_port
    );

    redis::Client::open(url).map_err(Into::into)
}
```

### Ejemplo Rust — leer secreto y conectar NATS con mTLS

```rust
use async_nats::ConnectOptions;

async fn build_nats_client(config: &AppConfig) -> Result<async_nats::Client, Error> {
    let aws_cfg = aws_config::defaults(BehaviorVersion::latest()).load().await;
    let sm_client = Client::new(&aws_cfg);

    let secret = sm_client
        .get_secret_value()
        .secret_id(&config.nats_secret_id)
        .send()
        .await?;

    #[derive(Deserialize)]
    struct NatsSecret { username: String, password: String }
    let creds: NatsSecret = serde_json::from_str(
        secret.secret_string().unwrap_or_default()
    )?;

    ConnectOptions::new()
        .tls_client_config(
            build_tls_config(
                &config.tls_ca_bundle,
                &config.tls_cert,
                &config.tls_key,
            )?
        )
        .user_and_password(creds.username, creds.password)
        .connect(format!("tls://{}:{}", config.nats_host, config.nats_port))
        .await
        .map_err(Into::into)
}
```

### Qué crear en AWS antes de arrancar el backend

Antes de arrancar un backend nuevo en staging, crear su secreto en Secrets Manager
desde la máquina local con el perfil `aws-stack-2`:

```bash
# PostgreSQL — usuario específico para este backend
aws --profile aws-stack-2 secretsmanager create-secret \
  --name "pay-core/staging/postgres/backend-core" \
  --secret-string '{"username":"backend_core","password":"<contraseña-generada>"}' \
  --tags Key=ManagedBy,Value=pay-core Key=Environment,Value=staging

# NATS — usuario ACL para este backend
aws --profile aws-stack-2 secretsmanager create-secret \
  --name "pay-core/staging/nats/backend-core" \
  --secret-string '{"username":"CN=backend-core","password":"<contraseña-generada>"}' \
  --tags Key=ManagedBy,Value=pay-core Key=Environment,Value=staging
```

Redis usa un secreto compartido (`pay-core/staging/redis/acl`) — todos los
backends que usan Redis leen el mismo secreto con el usuario `pay-core-cache`.

### Qué NO hacer nunca

```env
# MAL — contraseñas en .env
POSTGRES_PASSWORD=mi_contraseña_secreta
REDIS_PASSWORD=otra_contraseña

# MAL — connection string con credenciales
DATABASE_URL=postgresql://user:password@host/db
```

```rust
// MAL — credenciales hardcodeadas en código
let conn = PgPool::connect("postgresql://user:hardcoded@host/db").await?;

// MAL — loguear credenciales
tracing::info!("Connecting with password: {}", creds.password);
```

---

## Documentos relacionados

- `infra/step-ca/ENROLL-SERVICE.md` — enrolar una VM nueva en mTLS e IAM Roles Anywhere
- `.github/skills/mtls-aws-workload-identity/SKILL.md` — ARNs, roles y procedimiento AWS completo
- `docs/rules/pay-core_Connection_Pooling_PostgreSQL.md` — política de pools PostgreSQL
- `docs/rules/pay-core_Transactional_Outbox_Inbox.md` — Outbox/Inbox con NATS JetStream
- `docs/adr/ADR-0013-aws-configuration-secrets-mtls.md` — decisión de arquitectura mTLS
