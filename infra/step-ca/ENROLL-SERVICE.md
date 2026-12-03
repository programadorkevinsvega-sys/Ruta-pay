# Enrolamiento de un servicio en mTLS e IAM Roles Anywhere

Usa este documento cada vez que un nuevo servicio, VM o backend necesite
identidad mTLS y credenciales AWS temporales en pay-core staging.
Aplica a Redis, NATS, backend-core, backend-business, workers, BFFs — cualquier proceso.

---

## Antes de empezar — lee esto o cometerás los mismos errores

### Topología real — una VM por servicio

| Servicio | VM | Usuario SSH |
|---|---|---|
| step-ca | `secretos.tail4eafc5.ts.net` | `root` |
| PostgreSQL | `postgres.tail4eafc5.ts.net` | `ubuntu` |
| Redis | `100.83.115.18` (nodo `redis`) | `ubuntu` |
| NATS | `nats.tail4eafc5.ts.net` | `ubuntu` |

**Nunca instalar Redis, PostgreSQL ni NATS en la VM de step-ca (`secretos`).**
Cada servicio tiene su propia VM independiente.

### Error 1 — "Necesito SSH a step-ca para emitir certificados"

**Falso.** step-ca expone un endpoint HTTPS en `secretos.tail4eafc5.ts.net:9000`
precisamente para firmar certificados de forma remota. SSH a esa VM **no es necesario**
para emitir certificados.

PostgreSQL, Redis y NATS están cada uno en su propia VM separada de `secretos`.
Cualquier servicio en otra VM firma su CSR copiándolo a `secretos` y usando el
contenedor `step-ca-cli`, o usando el endpoint HTTPS directamente.

### Error 2 — "Necesito la contraseña del provisioner en la VM del servicio"

**Falso.** La contraseña del provisioner vive en `/run/step-ca/provisioner-password`
en `secretos` y nunca debe copiarse a otra VM. El flujo correcto es:

- **Opción A (recomendada):** copiar el CSR a `secretos` y firmarlo con el contenedor
  `step-ca-cli` que ya tiene acceso a la contraseña. Luego copiar el certificado firmado
  de vuelta al servicio.
- **Opción B:** generar un token de un solo uso en `secretos` con `step ca token` y
  usarlo desde la VM del servicio con `step ca sign --token`.

### Error 3 — "step no está instalado en el host"

Correcto — `step` no se instala en el host de `secretos`. Siempre usar el contenedor
`step-ca-cli` a través de Docker Compose. Ver comandos exactos más abajo.

### Error 4 — "openssl verify falla con el root CA"

Los certificados de servicio los firma el **intermediate CA**, no el root directamente.
`openssl verify -CAfile root_ca.crt service.crt` siempre falla. Siempre verificar
con un bundle que contenga root + intermediate:

```bash
cat root_ca.crt intermediate_ca.crt > ca-bundle.crt
openssl verify -CAfile ca-bundle.crt service.crt
```

### Error 5 — "sudo echo '...' > /archivo no funciona"

La redirección `>` la ejecuta el shell sin privilegios, no sudo. Usar siempre `tee`:

```bash
# MAL — la redirección no eleva privilegios
sudo echo "contenido" > /etc/archivo

# BIEN
echo "contenido" | sudo tee /etc/archivo > /dev/null

# BIEN — para comandos complejos
sudo bash -c 'comando > /etc/archivo'
```

### Error 6 — "Voy a crear el Trust Anchor / Profile / Rol en AWS"

El nombre canónico del perfil en todas las VMs es `pay-core-staging`. Scripts,
aplicaciones y agentes usan siempre ese nombre. Si en `/root/.aws/config` existe
un perfil con otro nombre (p.ej. `pay-core-postgres`), agregar también el alias
`pay-core-staging` apuntando al mismo rol.

Los scripts de refresh en la VM postgres usan `AWS_PROFILE_NAME=${AWS_PROFILE:-pay-core-postgres}`
como fallback histórico — siempre pasar `AWS_PROFILE=pay-core-staging` explícitamente
al invocarlos con `sudo`:

```bash
sudo AWS_PROFILE=pay-core-staging /usr/local/sbin/refresh-pgbackrest-runtime-secrets ...
```

### Error 8 — "pgbackrest info falla con repo1-cipher-pass requerido"

pgbackrest necesita la clave de cifrado en runtime. Esta clave vive en
`/run/pgbackrest/cipher-pass` y se obtiene de Parameter Store con:

```bash
sudo AWS_PROFILE=pay-core-staging /usr/local/sbin/refresh-pgbackrest-runtime-secrets \
  us-east-1 \
  /pay-core/staging/postgres/r2-credentials \
  /pay-core/staging/postgres/backup-cipher
```

Nunca ejecutar pgbackrest directamente — usar siempre el wrapper:

```bash
sudo -u postgres /usr/local/sbin/pgbackrest-with-runtime-secrets --stanza=main info
```

### Error 9 — "El servicio systemd de step-ca falla con NoCredentials"

El script `refresh-step-ca-secrets` usaba `env -u AWS_PROFILE` diseñado para EC2
con instance profile. Esta VM es un VPS con IAM Roles Anywhere. El script debe
usar `AWS_PROFILE=pay-core-staging` explícitamente en cada llamada a `aws`. Ver
el fix en `infra/step-ca/refresh-secrets.sh`.

Verifica primero. Los recursos ya existen en `aws-stack-2` (cuenta `965010002417`).
Leer `.github/skills/mtls-aws-workload-identity/SKILL.md` antes de tocar AWS.
Nunca trabajar en el perfil `default` (cuenta `939529920494`).

---

## Procedimiento completo

### Variables a definir antes de empezar

```bash
SERVICE_NAME="redis"                          # nombre corto del servicio
VM_IP="<ip-tailscale-de-la-vm>"              # IP Tailscale de la VM del servicio
VM_USER="ubuntu"                              # usuario SSH de la VM del servicio
VM_FQDN="<host>.tail4eafc5.ts.net"           # FQDN Tailscale de la VM del servicio
CERT_DIR="/etc/pay-core/credentials/${SERVICE_NAME}"
```

---

### Paso 1 — En la VM del servicio: generar clave privada y CSR

SSH a la VM del servicio y ejecutar como root:

```bash
mkdir -p /etc/pay-core/credentials/${SERVICE_NAME}
chmod 0700 /etc/pay-core/credentials/${SERVICE_NAME}

# Clave privada — nunca sale de esta VM
openssl ecparam -name prime256v1 -genkey -noout \
  -out /etc/pay-core/credentials/${SERVICE_NAME}/service.key
chmod 0600 /etc/pay-core/credentials/${SERVICE_NAME}/service.key

# CSR — el CN debe identificar unívocamente este servicio en esta VM
openssl req -new \
  -key /etc/pay-core/credentials/${SERVICE_NAME}/service.key \
  -subj "/O=pay-core Staging/CN=${SERVICE_NAME}.${VM_FQDN}" \
  -out /etc/pay-core/credentials/${SERVICE_NAME}/service.csr
```

Si el servicio necesita un certificado servidor TLS además del certificado de identidad
Roles Anywhere (como Redis o PostgreSQL), generar una segunda clave y CSR con el mismo
patrón usando un nombre distinto, por ejemplo `server.key` / `server.csr`.

---

### Paso 2 — En secretos.tail4eafc5.ts.net: firmar los CSR

SSH a `secretos` como root y ejecutar:

```bash
# Preparar directorio de requests con permisos correctos para el contenedor
chown root:1000 /run/step-ca/requests/
chmod 0775 /run/step-ca/requests/

# Copiar el CSR desde la VM del servicio
scp ${VM_USER}@${VM_IP}:${CERT_DIR}/service.csr \
    /run/step-ca/requests/${SERVICE_NAME}-service.csr
chown 1000:1000 /run/step-ca/requests/${SERVICE_NAME}-service.csr

# Firmar con el contenedor step-ca-cli
docker compose \
  --env-file /etc/pay-core/step-ca/step-ca.env \
  -f /etc/pay-core/step-ca/compose.yml \
  --profile cli run --rm --no-deps \
  step-ca-cli \
  ca sign \
  --ca-url https://secretos.tail4eafc5.ts.net:9000 \
  --root /home/step/certs/root_ca.crt \
  --provisioner pay-core-step-ca-admin \
  --provisioner-password-file /run/secrets/provisioner-password \
  --not-after 720h \
  /requests/${SERVICE_NAME}-service.csr \
  /requests/${SERVICE_NAME}-service.crt

# Copiar el certificado firmado de vuelta a la VM del servicio
scp /run/step-ca/requests/${SERVICE_NAME}-service.crt \
    ${VM_USER}@${VM_IP}:${CERT_DIR}/service.crt

# Limpiar — nunca dejar CSR ni certificados ajenos en requests/
rm /run/step-ca/requests/${SERVICE_NAME}-service.csr \
   /run/step-ca/requests/${SERVICE_NAME}-service.crt
```

Repetir para cada CSR adicional (p.ej. `server.csr` → `server.crt`).

**Verificar el certificado desde la VM del servicio:**

Primero obtener los certificados públicos de la CA desde Parameter Store e instalarlos.
El intermediate es necesario porque todos los certificados de servicio los firma el
intermediate, no el root directamente:

```bash
# Obtener root CA
aws --profile aws-stack-2 ssm get-parameter \
  --name /pay-core/staging/pki/step-ca/root-ca-pem \
  --query "Parameter.Value" --output text \
  | tee ${CERT_DIR}/root_ca.crt > /dev/null

# Obtener intermediate CA
# IMPORTANTE: usar tee, nunca "sudo echo > archivo" — la redirección > no eleva privilegios
aws --profile aws-stack-2 ssm get-parameter \
  --name /pay-core/staging/pki/step-ca/intermediate-ca-pem \
  --query "Parameter.Value" --output text \
  | tee ${CERT_DIR}/intermediate_ca.crt > /dev/null

# Crear bundle para verificación — root + intermediate en un solo archivo
cat ${CERT_DIR}/root_ca.crt ${CERT_DIR}/intermediate_ca.crt \
  > ${CERT_DIR}/ca-bundle.crt
```

Verificar la cadena completa con el bundle (no solo con el root):

```bash
# Verificar cadena — debe decir "OK"
openssl verify -CAfile ${CERT_DIR}/ca-bundle.crt ${CERT_DIR}/service.crt

# Verificar subject, issuer y fechas
openssl x509 -in ${CERT_DIR}/service.crt -noout -subject -issuer -dates
```

Debe mostrar:
- `${CERT_DIR}/service.crt: OK` — cadena válida
- `subject=CN=<servicio>.<fqdn>` — identidad correcta
- `issuer=pay-core Staging Intermediate CA` — firmado por el intermediate
- `notAfter` — 30 días desde ahora

**Error común:** usar solo el root en `-CAfile` falla porque el certificado fue emitido
por el intermediate. Siempre usar el bundle root + intermediate para verificar.

---

### Paso 2b — Orden obligatorio después de tener los certificados verificados

Una vez que `openssl verify` dice `OK` para todos los certificados, el orden es
**estricto** — no instalar el servicio antes de tener las credenciales AWS funcionando:

1. Crear rol IAM y profile de Roles Anywhere si no existen para este servicio
2. Instalar `aws_signing_helper` en la VM
3. Configurar el perfil AWS con `aws_signing_helper`
4. Verificar credenciales — **ambas** pruebas (acceso correcto + acceso denegado)
5. Instalar y arrancar el servicio (Redis, NATS, etc.)
6. Instalar el timer de renovación del certificado

**No instalar el servicio antes del paso 4.** Un servicio sin identidad AWS verificada
queda incompleto y tendrás que volver a tocar la configuración.

Para verificar si ya existe un rol y profile para el servicio antes de crear nada:

```bash
aws --profile aws-stack-2 rolesanywhere list-profiles --output table
aws --profile aws-stack-2 iam list-roles \
  --query "Roles[?contains(RoleName,'pay-core')].RoleName" --output table
```

Para instalar `aws_signing_helper` si no está en la VM:

```bash
curl -sL https://rolesanywhere.amazonaws.com/releases/1.2.1/X86_64/Linux/aws_signing_helper \
  -o /usr/local/bin/aws_signing_helper
chmod +x /usr/local/bin/aws_signing_helper
aws_signing_helper version
```

Para instalar AWS CLI v2 si no está en la VM:

```bash
curl "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o /tmp/awscliv2.zip
cd /tmp && unzip awscliv2.zip
sudo /tmp/aws/install
aws --version  # debe responder aws-cli/2.x.x
```

---

### Paso 3 — En la VM del servicio: configurar el perfil AWS

Consultar `.github/skills/mtls-aws-workload-identity/SKILL.md` para:
- Decidir si el servicio puede usar un profile existente o necesita uno nuevo.
- Los ARNs exactos del Trust Anchor, Profile y Rol.

Configurar `/root/.aws/config`:

```bash
mkdir -p /root/.aws

cat >> /root/.aws/config <<EOF

[profile pay-core-staging]
region = us-east-1
credential_process = /usr/local/bin/aws_signing_helper credential-process \
  --certificate ${CERT_DIR}/service.crt \
  --private-key ${CERT_DIR}/service.key \
  --trust-anchor-arn arn:aws:rolesanywhere:us-east-1:965010002417:trust-anchor/d541efc6-944f-4daa-94fe-2f47f549e931 \
  --profile-arn arn:aws:rolesanywhere:us-east-1:965010002417:profile/<PROFILE-ID> \
  --role-arn arn:aws:iam::965010002417:role/pay-core-staging-<servicio>-vm \
  --region us-east-1
EOF

chmod 0600 /root/.aws/config
```

---

### Paso 4 — Verificar credenciales y aislamiento

Ambas pruebas son obligatorias:

```bash
# Debe devolver el rol correcto en la cuenta 965010002417
AWS_PROFILE=pay-core-staging aws sts get-caller-identity

# Debe fallar con AccessDeniedException — confirma mínimo privilegio
AWS_PROFILE=pay-core-staging aws ssm get-parameter \
  --name /pay-core/production/pki/step-ca/url 2>&1 | grep AccessDenied
```

Si la segunda prueba no falla, el rol tiene permisos demasiado amplios — revisar
la política IAM antes de continuar.

---

### Paso 5 — Instalar renovación automática del certificado

Desde la máquina local con el repositorio:

```bash
scp infra/step-ca/renew-vm-cert.sh \
    root@${VM_IP}:/usr/local/sbin/pay-core-renew-vm-cert
scp infra/step-ca/systemd/pay-core-renew-vm-cert.service \
    infra/step-ca/systemd/pay-core-renew-vm-cert.timer \
    root@${VM_IP}:/etc/systemd/system/
```

En la VM del servicio:

```bash
chmod 0755 /usr/local/sbin/pay-core-renew-vm-cert

# Si el directorio de certificados es distinto al default (step-ca-vm),
# agregar VM_CERT_DIR al archivo de entorno:
echo "VM_CERT_DIR=${CERT_DIR}" >> /etc/pay-core/step-ca/step-ca.env

systemctl daemon-reload
systemctl enable pay-core-renew-vm-cert.timer
systemctl start pay-core-renew-vm-cert.timer

# Verificar que el timer arrancó y que el script reporta días restantes
systemctl list-timers pay-core-renew-vm-cert.timer --no-pager
systemctl start pay-core-renew-vm-cert.service
journalctl -u pay-core-renew-vm-cert.service -n 10 --no-pager
```

El timer verifica diariamente a las 03:00 ± 1h y renueva cuando quedan menos de 15 días.

---

## Checklist de aceptación

Marcar cada punto antes de declarar el enrolamiento completo:

- [ ] Clave privada generada en la VM del servicio y nunca copiada fuera
- [ ] Certificado firmado por `pay-core Staging Intermediate CA` con CN correcto
- [ ] `notAfter` es 30 días desde la emisión
- [ ] `openssl verify -CAfile ca-bundle.crt service.crt` responde `OK`
- [ ] AWS CLI v2 instalado (`aws --version` responde `aws-cli/2.x.x`)
- [ ] `aws_signing_helper` instalado en la VM
- [ ] Rol IAM y profile de Roles Anywhere verificados o creados en `aws-stack-2`
- [ ] Perfil `pay-core-staging` (no otro nombre) en `/root/.aws/config`
- [ ] `AWS_PROFILE=pay-core-staging aws sts get-caller-identity` devuelve rol correcto en `965010002417`
- [ ] Prueba de acceso denegado fuera del scope falla con `AccessDeniedException`
- [ ] Servicio instalado y arrancado **después** de verificar credenciales AWS
- [ ] Timer `pay-core-renew-vm-cert.timer` activo y en estado `waiting`
- [ ] Ejecución manual del service reporta `certificado vence en N días` sin errores
- [ ] Archivos temporales eliminados de `/run/step-ca/requests/` en `secretos`

**Solo para PostgreSQL:**
- [ ] `sudo AWS_PROFILE=pay-core-staging /usr/local/sbin/refresh-pgbackrest-runtime-secrets us-east-1 /pay-core/staging/postgres/r2-credentials /pay-core/staging/postgres/backup-cipher` sin errores
- [ ] `sudo -u postgres /usr/local/sbin/pgbackrest-with-runtime-secrets --stanza=main info` devuelve `status: ok`
- [ ] Réplica corriendo: `sudo pg_lsclusters` muestra `18 replica 5433 online,recovery`
- [ ] Replicación activa: `sudo -u postgres psql -p 5432 -c 'SELECT state FROM pg_stat_replication;'` devuelve `streaming`
- [ ] Primario en `5432` devuelve `pg_is_in_recovery = f`
- [ ] Réplica en `5433` devuelve `pg_is_in_recovery = t`

---

## Referencia rápida de recursos AWS existentes en aws-stack-2

| Recurso | ARN |
|---|---|
| Trust Anchor | `arn:aws:rolesanywhere:us-east-1:965010002417:trust-anchor/d541efc6-944f-4daa-94fe-2f47f549e931` |
| Profile step-ca VM | `arn:aws:rolesanywhere:us-east-1:965010002417:profile/f75fea0c-c48f-46bf-92ad-a0975811c3d8` |
| Profile postgres VM | `arn:aws:rolesanywhere:us-east-1:965010002417:profile/ba9e2a58-adbd-4bc9-a773-4f493fcd97f9` |
| Profile redis VM | `arn:aws:rolesanywhere:us-east-1:965010002417:profile/7f545f3a-7f7f-42ef-8178-fc1d3cc0cc51` |
| Profile NATS VM | `arn:aws:rolesanywhere:us-east-1:965010002417:profile/450b2fe6-db78-4bab-a633-2a56b46f2f3e` |
| Rol step-ca VM | `arn:aws:iam::965010002417:role/pay-core-staging-step-ca-vm` |
| Rol postgres VM | `arn:aws:iam::965010002417:role/pay-core-staging-postgres-vm` |
| Rol redis VM | `arn:aws:iam::965010002417:role/pay-core-staging-redis-vm` |
| Rol NATS VM | `arn:aws:iam::965010002417:role/pay-core-staging-nats-vm` |

Para un servicio nuevo, seguir el Paso 2 de
`.github/skills/mtls-aws-workload-identity/SKILL.md` para crear su propio rol y profile.
