# Central Observability Stack — nginx-rag

Stack de monitoreo centralizado desplegado como binarios nativos + systemd en `nginx-rag` (Tailscale `100.71.13.34`). Recoge métricas, trazas y logs de **todos los proyectos** en la red Tailscale — no es exclusivo de Ruta-pay.

> [!IMPORTANT]
> Esta VM es compartida. Prometheus, Grafana, Loki, Tempo y el OTel Collector atienden a múltiples backends y frontends. Cualquier app en Tailscale puede enviar telemetría al OTel Collector en `100.71.13.34:4317` (gRPC) o `100.71.13.34:4318` (HTTP).

## Versiones instaladas

| Servicio | Versión | Puerto(s) |
|---|---|---|
| Prometheus | 3.13.5 | `127.0.0.1:9090` (remote-write habilitado) |
| Grafana OSS | 13.3.2 | `100.71.13.34:3000` |
| Loki | 3.7.11 | `127.0.0.1:3100` (HTTP), `127.0.0.1:9096` (gRPC) |
| Tempo | 3.1.1 | `127.0.0.1:3200` (HTTP), `127.0.0.1:9097` (gRPC), `127.0.0.1:4327/4328` (ingest) |
| OTel Collector | 0.166.0 | `127.0.0.1:4317/4318` + `100.71.13.34:4317/4318` |

## Arquitectura

```
App (cualquier VM/Tailscale)
  │  OTLP gRPC/HTTP
  ▼
OTel Collector (100.71.13.34:4317/4318)
  ├─ Traces ──► Tempo :4327
  ├─ Metrics ─► Prometheus exporter :9464  ◄── Prometheus scrape
  └─ Logs ───► Loki :3100/otlp

Tempo metrics_generator ──► Prometheus remote-write :9090/api/v1/write

Grafana ──► Prometheus (datasource, service map, trace→metrics)
        ──► Loki (datasource, trace→logs)
        ──► Tempo (datasource, tracing explorer)
```

## Datasources de Grafana

| Nombre | UID | Tipo |
|---|---|---|
| Prometheus | `ensambria-prometheus-central` | prometheus |
| Loki | `loki` | loki |
| Tempo | `tempo` | tempo |

Loki está configurado para indexar `service.name`, `service.namespace` y `deployment.environment` como labels. Los demás atributos van como `structured_metadata`. Tempo enlaza trazas → logs (Loki) y trazas → métricas (Prometheus service map).

## Almacenamiento en disco

| Ruta | Dueño | Contenido |
|---|---|---|
| `/var/lib/loki/` | `loki:loki` | chunks, WAL, compactor, rules |
| `/var/lib/tempo/` | `tempo:tempo` | WAL, blocks, live-store, generator, scheduler |
| `/var/lib/prometheus/` | `prometheus:prometheus` | TSDB (retención 15 días) |

Retención Loki: **7 días** (`168h`). Retención Tempo: **7 días** (`168h`).

## Integrar una nueva aplicación

### 1. Enviar telemetría desde la app

Configurar el SDK de OpenTelemetry para exportar OTLP a:

```
grpc: 100.71.13.34:4317   (sin TLS — solo red Tailscale)
http: 100.71.13.34:4318
```

Atributos recomendados en el resource:

```yaml
service.name: mi-servicio
service.namespace: mi-proyecto
service.version: 1.0.0
deployment.environment: production
```

### 2. Añadir scrape de métricas Prometheus directas (opcional)

Si la app expone métricas Prometheus nativas (node_exporter, process_exporter, etc.), crear un archivo `app-<nombre>.yml` en `/etc/prometheus/` siguiendo el patrón glob `app-*.yml`:

```yaml
scrape_configs:
  - job_name: mi-servicio
    static_configs:
      - targets: ['<tailscale-ip>:9100']
        labels:
          project: mi-proyecto
```

Luego recargar Prometheus con `kill -HUP $(systemctl show -p MainPID prometheus.service | cut -d= -f2)`.

## Despliegue / actualización

```bash
# En tu máquina local, desde la raíz del repositorio:
cd infra/observability/central

# 1. Copiar configs actualizados a la VM
scp loki/config.yaml tempo/config.yaml otel-collector/config.yaml \
    root@100.71.13.34:/tmp/

# 2. Ejecutar el script de instalación en la VM
ssh root@100.71.13.34 'bash -s' < install-central-observability.sh
```

El script es idempotente: salta la descarga de binarios si la versión ya es la correcta.

## Notas operativas

- **Prometheus NO soporta `systemctl reload`** — usa `kill -HUP <PID>` para recargar config.
- **Tempo requiere `-target=all`** para modo single-node (all-in-one).
- El OTel Collector escucha en loopback (apps locales) **y** en la IP Tailscale (apps remotas).
- Loki y Tempo escuchan **solo en loopback** — Grafana los accede localmente.
- La contraseña de Grafana está en `/root/ensambria-monitoring/grafana-admin-password` (solo root en la VM — no copiar al repo ni al chat).
- El OTel Collector 0.166.0 **no soporta `resource_to_telemetry_conversion`** en el exporter Prometheus (feature gate desactivado) — no añadir esa opción.
- El `backend_scheduler` de Tempo escribe cache local en `/var/lib/tempo/scheduler/`. El error `nil job received` del backend-worker es **benigno** cuando no hay bloques para compactar.

## Gotchas de configuración — Tempo 3.1.1

Las claves raíz YAML válidas son distintas de las flags CLI:

| Funcionalidad | Clave YAML correcta | Incorrecto |
|---|---|---|
| Compactación / retención | `backend_scheduler.provider.compaction.*` | `compactor:` |
| Live-store WAL | `live_store.wal.path` | `ingester.wal.path` |
| Métricas → Prometheus | `metrics_generator.storage.remote_write` | — |
| Scheduler local | `backend_scheduler.local_work_path` | `backend-scheduler:` |

Validar siempre antes de desplegar: `/usr/local/bin/tempo -config.file=... -config.verify=true -target=all`
