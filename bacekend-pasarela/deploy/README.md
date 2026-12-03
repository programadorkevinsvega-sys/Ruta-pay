# Despliegue independiente de pasarela

Este directorio contiene los artefactos operativos exclusivos de `bacekend-pasarela`. El servicio se compila en CI/CD como binario nativo Linux (`x86_64`) y se ejecuta directamente con `systemd` en `app-principal` (`100.99.167.47`) y `app-replica` (`100.71.59.52`), sin contenedores Docker en las VMs.

## Binario de producción

```bash
./bacekend-pasarela/build-production.sh
```

Produce `target/release/bacekend-pasarela` desde el manifiesto Cargo único de la raíz.

## Instalación en VM (`systemd`)

1. Copiar el binario a `/usr/local/bin/ruta-pay-pasarela` (`chmod 0755`).
2. Configurar `/etc/ruta-pay/pasarela.env` (`chmod 0600`) partiendo de [`../.env.example`](../.env.example), ajustando `TLS_*` según `app-principal` o `app-replica` y añadiendo las variables operativas requeridas por `bacekend-pasarela`:
   - `GATEWAY_ENV=staging`
   - `GATEWAY_HTTP_ADDR=0.0.0.0:18081`
   - `GATEWAY_METRICS_ADDR=127.0.0.1:19091`
   - `PAYVIA_REQUIRE_MTLS=true`
   - `GATEWAY_APP_SECRET_ID=ruta-pay/staging/app/pasarela` (bootstrap actual: en AWS Secrets Manager contiene `wompi_accounts`, `event_signing_key`, `event_signing_key_id`, `platform_request_verify_key` y `platform_request_verify_key_id`; `wompi_accounts` incluye registros ligados a tenants y es transitorio, no el almacenamiento objetivo)
3. Instalar la unidad [`systemd/ruta-pay-pasarela.service`](systemd/ruta-pay-pasarela.service) en `/etc/systemd/system/ruta-pay-pasarela.service`.
4. Activar y verificar:

```bash
systemctl daemon-reload
systemctl enable --now ruta-pay-pasarela.service
curl -fsS http://127.0.0.1:18081/health/ready
```

`wompi_accounts` se carga al iniciar y actualmente contiene `tenant_id`, `event_secret` y `private_key` por cuenta. El runtime depende de ese registro para verificar callbacks y reconciliar transacciones; no lo retires hasta reemplazarlo por el flujo autorizado `gateway_credentials`. El diseño objetivo almacena las credenciales de cada tenant como ciphertext en PostgreSQL, mientras KMS/Secrets Manager protege la clave maestra. Los secretos operativos de firma/verificación entre servicios y las credenciales propias de Payvia para su facturación son categorías separadas.
