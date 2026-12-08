# ms-vehitrack

Microservicio Go de VehiTrack para movilidad, tracking y operación de flotas. Expone una API REST versionada; integra PostgreSQL/PostGIS, Google Cloud (Pub/Sub, BigQuery y Cloud Storage), Redis y proveedores de geocodificación/ruteo según configuración.

> Este documento describe el código de la rama local `develop`. Las capacidades que requieren una dependencia apagada responden `503` y no quedan disponibles solo por existir la ruta.

## Arquitectura actual

El servicio aplica arquitectura hexagonal: la presentación traduce HTTP, la aplicación coordina casos de uso, el dominio define entidades/puertos y la infraestructura implementa adaptadores.

```text
cmd/api                 Inicio del proceso y configuración
application/config      Carga y validación de configuración
domain                  Entidades y puertos (contratos)
application             Casos de uso y servicios de negocio
infrastructure          PostgreSQL, GCP, Redis, OSRM, Nominatim, TomTom, correo
presentation            Gin, rutas, handlers, DTO, middleware, errores y DI
migrations              Migraciones SQL y documentación del esquema
```

Flujo: `cmd/api -> presentation/server -> container (wiring) -> routes -> middleware -> handlers/DTO -> application -> domain ports -> infrastructure`. Los handlers no alojan reglas de negocio ni acceden directamente a SQL. Los stores PostgreSQL aplican transacciones con contexto de tenant en las rutas protegidas por dispositivo; la API empresarial deriva tenant, usuario y permisos de JWT.

### Adaptadores y capacidades

- PostgreSQL habilita tenant resolver, geocoding/diccionario, paquetes offline, perfil y sincronización de usuario, rutas, tracking/OBD, lecturas de tráfico, autenticación y operación empresarial.
- Pub/Sub publica telemetría. Con PostgreSQL activo, la persistencia de telemetría prioriza `tracking.prc_ingest_telemetry`; BigQuery funciona como almacén alternativo si está habilitado y PostgreSQL no provee ese store.
- Redis es caché opcional para agregados de tráfico.
- OSRM calcula rutas; TomTom Flow puede completar ETA con tráfico cuando hay API key configurada.
- Nominatim es proveedor de respaldo para geocodificación.
- Cloud Storage almacena/entrega documentos del conductor cuando está habilitado.
- Hay trabajos en segundo plano para refrescar agregados de tráfico cada 10 minutos y recalcular flujo libre al inicio y cada 12 horas.

### Seguridad y formato HTTP

- Middleware global: CORS, recuperación de panic, cabeceras de seguridad, trazabilidad HTTP y límite de tamaño de body.
- Todas las rutas `/api/v1/*` requieren `X-API-Key` y pasan por rate limit global de v1.
- Las rutas v1 tenant-scoped requieren `X-Device-Id`; el servidor resuelve el tenant desde el dispositivo registrado. Las rutas globales de geocoding/tráfico/offline no aplican tenant según el recurso.
- `POST /api/v1/devices/register` es la excepción no tenant-scoped; tiene rate limit por IP. `tenantId` registra el dispositivo de flota; `installId` sin tenant aprovisiona el tenant personal.
- `/api/v2/auth/*` usa rate limit; login/refresh/forgot password tienen además limitación por IP. Las operaciones v2 protegidas requieren `Authorization: Bearer <access_token>`.
- Respuesta exitosa: `{"errors": [], "data": ...}`. Error: `{"errors": [{"code":"...", "message":"..."}]}`. Los status HTTP dependen de validación, autorización y disponibilidad (`400`, `401`, `403`, `404`, `409`, `429`, `5xx`).
- JSON usa `Content-Type: application/json`; las fechas/hora en contratos que indican RFC3339 deben incluir zona horaria. Coordenadas son grados decimales WGS84; distancias en metros salvo que el nombre indique km; importes empresariales en COP.

## Endpoints de salud

| Método y ruta | Auth | Función y datos |
|---|---|---|
| `GET /health` | Pública | Liveness del proceso. `data.status = "ok"`. |
| `GET /ready` | Pública | Verifica Pub/Sub, el store de telemetría requerido por configuración y PostgreSQL si está habilitado. Devuelve `ready` o `503 not-ready`. |

## API v1 — aplicación/dispositivo

Todas las rutas v1 requieren `X-API-Key`, salvo salud. Los endpoints listados como tenant-scoped requieren además `X-Device-Id` con dispositivo registrado.

### Telemetría y tráfico

| Método y ruta | Scope | Datos y comportamiento |
|---|---|---|
| `POST /api/v1/telemetry` | API key | Telemetría individual. JSON: `deviceId:string`, `timestamp:date-time`, `latitude/longitude:number`, `speedGps`, `speedObd`, `rpm`, `coolantTemp`, `fuelLevel:number`, `protocol:string`, `vin:string`. Publica evento y persiste según adaptador/configuración; valida antigüedad y skew temporal configurados. |
| `POST /api/v1/telemetry/batch` | Tenant | Ingesta lote idempotente de muestras. JSON: `batchId:string`, `samples:array JSON`, `clientCreatedAt?:date-time`. El identificador del lote evita duplicados al reintentar. |
| `POST /api/v1/traffic/batches` | API key | Comparte observaciones anónimas. JSON: `batchId:string`, `samples:[{cell:string, speedKmh:number, at:RFC3339, accuracyM:number, sessionId:string}]`. Respuesta informa `accepted`, `duplicate` y cantidad. |
| `GET /api/v1/traffic/aggregates?corridor=...&slot=...` | API key | Agregados históricos por corredor y franja; devuelve `corridor`, `slot`, `cached`, `cells`. |
| `GET /api/v1/traffic/live?bbox=minLon,minLat,maxLon,maxLat&min_devices=N` | Global | Estado agregado de tráfico dentro del bounding box. `bbox` es obligatorio; `min_devices` es opcional. |
| `GET /api/v1/traffic/profile?bbox=...&at=RFC3339&min_devices=N` | Global | Perfil histórico para bbox y momento (`at` opcional; por defecto el store usa el momento actual). |

### Geocodificación y diccionario

Rutas globales; `X-Device-Id` es opcional y se usa para auditoría/ranking, no para resolver tenant.

| Método y ruta | Entrada | Función |
|---|---|---|
| `GET /api/v1/geocode/autocomplete?q=...&muni=...&lat=...&lon=...&limit=...` | Query strings | Sugerencias de direcciones/lugares; ubicación y municipio ayudan a priorizar. |
| `POST /api/v1/geocode/search` | `{ "query":string, "municipalityId"?:string, "lat"?:number, "lon"?:number, "limit"?:integer }` | Busca y normaliza candidatos de dirección/lugar. |
| `POST /api/v1/geocode/reverse` | `{ "lat":number, "lon":number, "maxDistanceM"?:number }` | Convierte coordenadas en dirección/lugar próximo. |
| `POST /api/v1/geocode/normalize` | `{ "text":string }` | Normaliza texto de dirección. |
| `GET /api/v1/dictionary?since_version=N&lat=...&lon=...` | Query strings | Descarga diccionario geográfico incremental; ubicación es opcional. |

### Ruteo

| Método y ruta | Scope | Entrada y salida |
|---|---|---|
| `POST /api/v1/routes` | Tenant | JSON `{ "waypoints":[{"lat":number,"lon":number}, ...], "profile"?:string }`. Calcula ruta para dispositivo/tenant. Profile vacío usa `car`. |

La respuesta contiene `data.cacheHit`, `data.route` (contenido persistido compatible) y `data.routes[]`: `geometry` (GeoJSON LineString), `distance:number` en metros, `duration:number` en segundos, `duration_in_traffic?:number`, `legs?:array` con pasos/maniobras y `expires_at?`. La lista incluye ruta principal y alternativas cuando están disponibles.

### Viajes y OBD

| Método y ruta | Scope | Entrada y función |
|---|---|---|
| `POST /api/v1/trips` | Tenant | `{ "tripId":string, "startedAt"?:date-time, "endedAt"?:date-time, "status"?:string, "fuelLiters"?:number, "costCop"?:number }`. Crea/actualiza viaje, permitiendo identificador generado offline. Estado por defecto: `active`. |
| `POST /api/v1/trips/:id/close` | Tenant | Cierra el viaje identificado por UUID `id`; el handler usa el identificador del path y la lógica de cierre del store. |
| `POST /api/v1/obd/sessions` | Tenant | `{ "sessionId":string, "protocol":string, "tripId"?:string, "adapterName"?:string, "startedAt"?:date-time, "endedAt"?:date-time }`. Registra/actualiza sesión OBD asociada opcionalmente a viaje. |

### Regiones offline

| Método y ruta | Scope | Entrada y función |
|---|---|---|
| `GET /api/v1/regions/:id/manifest?installed_version=N` | Global | Manifiesto y versión del paquete offline de región; versión instalada opcional para detectar actualización. |
| `POST /api/v1/regions/for-route` | Global | `{ "routeGeojson": GeoJSON LineString }`. Identifica regiones que debe descargar la app para cubrir la ruta. |
| `GET /api/v1/regions/installed` | Tenant | Lista paquetes offline instalados para el dispositivo. |
| `POST /api/v1/regions/:id/installed` | Tenant | `{ "operation":"install|touch|remove", "version"?:integer, "sizeBytes"?:integer, "isProtected"?:boolean }`. Registra estado/uso del paquete instalado. |

### Favoritos, lugares, geocercas, ajustes y sincronización

Rutas tenant-scoped; los UUID de `:id` los genera el cliente para permitir sincronización offline.

| Método y ruta | Entrada | Función |
|---|---|---|
| `GET /api/v1/favorites?include_deleted=true|false` | Query opcional | Lista favoritos, opcionalmente incluyendo tombstones/eliminados. |
| `PUT /api/v1/favorites/:id` | `{ "label":string, "lat":number, "lon":number, "kind"?:string, "description"?:string, "icon"?:string, "colorHex"?:string, "placeId"?:integer, "clientUpdatedAt"?:date-time }` | Crea/actualiza favorito. `kind` vacío usa `custom`. |
| `DELETE /api/v1/favorites/:id` | Sin body | Elimina (sincronizable) favorito. |
| `PUT /api/v1/places/:id` | `{ "name":string, "lat":number, "lon":number, "categoryId"?:string, "description"?:string, "clientUpdatedAt"?:date-time }` | Crea/actualiza lugar personal (POI). |
| `PUT /api/v1/geofences/:id` | `{ "name":string, "geomWkt":string, "shape"?:string, "radiusM"?:integer, "trigger"?:string, "cooldownS"?:integer, "isActive"?:boolean, "clientUpdatedAt"?:date-time }` | Crea/actualiza geocerca; geometría WKT de punto/círculo o polígono según shape. |
| `POST /api/v1/geofences/events` | `{ "geofenceId":string, "trigger":string, "lat":number, "lon":number, "occurredAt":date-time, "tripId"?:string }` | Persiste evento de geocerca detectado por el cliente. |
| `POST /api/v1/geofences/evaluate` | `{ "points":[{"lat":number,"lon":number,"ts":date-time}, ...] }` | Evalúa una secuencia de puntos contra geocercas del dispositivo. |
| `PUT /api/v1/settings/:key` | `{ "value":JSON }` | Guarda ajuste; `value` acepta cualquier valor JSON. |
| `GET /api/v1/sync/changes?since=...&limit=N&entities=...` | Query opcional | Obtiene cambios del servidor desde cursor/marca `since`, con límite y filtro de entidades opcionales. |
| `POST /api/v1/sync/push` | `{ "items":[{"entity":string,"op":string,"id":string,"data":object,"updated_at":date-time}, ...] }` | Envía operaciones locales; el servidor procesa el lote y devuelve el resultado de sincronización. |
| `POST /api/v1/devices/register` | `{ "deviceId":UUID, "installId"?:string, "tenantId"?:UUID, "accountId"?:string, "platform"?:string, "osVersion"?:string, "appVersion"?:string, "model"?:string }` | Registra dispositivo en tenant de flota si viene `tenantId`, o aprovisiona tenant personal con `installId`. Requiere uno de esos flujos válidos. |

## API v2 — VehiTrack empresarial

Pensada para empresas que administran flotas y servicios: usuarios con roles, conductores, vehículos, solicitudes de transporte, asignación recomendada, operación del conductor, control de costos e informes. El tenant se toma de las credenciales empresariales y aísla los datos. Los endpoints funcionales requieren `Authorization: Bearer <token>`; el token se obtiene mediante login. Las rutas requieren PostgreSQL y responden `503` si la capacidad no está configurada.

### Autenticación empresarial

| Método y ruta | Auth | JSON y resultado |
|---|---|---|
| `POST /api/v2/auth/login` | Pública + rate limit IP | `{ "email":string, "password":string, "tenant_id":UUID }`. Devuelve sesión/token de acceso y refresh si credenciales válidas. |
| `POST /api/v2/auth/refresh` | Pública + rate limit IP | `{ "refresh_token":string }`. Presenta el refresh token para rotar/renovar sesión. |
| `POST /api/v2/auth/logout` | Pública | `{ "refresh_token":string }`. Revoca el refresh token presentado. |
| `POST /api/v2/auth/password/forgot` | Pública + rate limit IP | `{ "email":string, "tenant_id":UUID }`. Solicita enlace/token de restablecimiento; la respuesta no debe revelar si una cuenta existe. |
| `POST /api/v2/auth/password/reset` | Pública + rate limit IP | `{ "tenant_id":UUID, "token":string, "new_password":string }`; contraseña nueva de 12–72 caracteres. |
| `POST /api/v2/auth/users` | Bearer | `{ "email":string, "full_name":string, "password":string, "role_code"?:string }`. Crea usuario dentro del tenant; requiere permiso empresarial. |

### Planificación y asignación

| Método y ruta | JSON/query | Función |
|---|---|---|
| `POST /api/v2/routes` | Igual a `/api/v1/routes` | Calcula rutas asociadas a tenant/usuario del token empresarial. |
| `POST /api/v2/enterprise/requests` | `{ "nombre_cliente":string, "origen":{"direccion":string,"lat":number,"lng":number}, "destino":{"direccion":string,"lat":number,"lng":number}, "fecha_servicio":RFC3339, "pasajeros":integer, "tarifa_pactada":number, "observaciones"?:string }` | Crea solicitud; calcula kilómetros y duración estimados con ruteo. Respuesta incluye id, estado `pendiente`, tarifa y estimaciones; 502 si no se puede estimar ruta. |
| `GET /api/v2/enterprise/requests?estado=...&fecha=YYYY-MM-DD&cliente=...&pagina=N&limite=N` | Query | Lista solicitudes paginadas por estado/fecha/cliente. |
| `PATCH /api/v2/enterprise/requests/:serviceRequestID/status` | `{ "estado":"cancelada|finalizada", "motivo_cancelacion"?:string }` | Cambia estado de una solicitud; UUID en path. |
| `GET /api/v2/service-requests/:serviceRequestID/assignment-candidates` | Path UUID | Devuelve conductores/vehículos candidatos y evaluación para prestar la solicitud. |
| `GET /api/v2/enterprise/requests/:serviceRequestID/recommendations` | Path UUID | Recomienda asignaciones, con estimación de ruta/costos y elegibilidad operacional. |
| `POST /api/v2/enterprise/assignments` | `{ "solicitud_id":UUID, "vehiculo_id":UUID, "conductor_id":UUID, "motivo_seleccion"?:string }` | Confirma asignación seleccionada y crea el vínculo operativo. |

### Flota y conductores

| Método y ruta | JSON/query | Función |
|---|---|---|
| `POST /api/v2/enterprise/vehicles` | Vehicle JSON | Crea vehículo. Campos: `placa:string` (máx. 16), `tipo:string`, `marca?`, `modelo?`, `anio_modelo?`, `capacidad_pasajeros:int`, `rendimiento_km_gal?`, `costo_por_km:number`, `costo_despacho:number`, `estado?` (`disponible|mantenimiento|inactivo`), `ubicacion?` (`lat`, `lon`, `accuracy_m?`, `recorded_at?`). |
| `PUT /api/v2/enterprise/vehicles/:id` | Mismo JSON de vehículo | Actualiza vehículo por UUID. |
| `GET /api/v2/enterprise/vehicles?estado=...&capacidad_minima=N&buscar=...&pagina=N&limite=N` | Query | Lista vehículos paginados y filtrables. |
| `PATCH /api/v2/enterprise/vehicles/:id/status` | `{ "estado":"disponible|mantenimiento|inactivo", "motivo"?:string }` | Cambia estado operativo del vehículo. |
| `POST /api/v2/enterprise/drivers` | Driver JSON | Crea conductor: `nombre_completo:string`, `tenant_user_id?:UUID`, `numero_identificacion?`, `telefono?`, `numero_licencia?`, `categoria_licencia?`, `vencimiento_licencia?:YYYY-MM-DD`, `viatico_diario:number`, `estado?` (`disponible|descanso|inactivo`). |
| `PUT /api/v2/enterprise/drivers/:id` | Mismo JSON de conductor | Actualiza conductor por UUID. |
| `GET /api/v2/enterprise/drivers?estado=...&buscar=...&pagina=N&limite=N` | Query | Lista conductores paginados y filtrables. |
| `PATCH /api/v2/enterprise/drivers/:id/availability` | `{ "estado":"disponible|descanso|inactivo", "observaciones"?:string, "desde"?:string, "hasta"?:string }` | Actualiza disponibilidad/ventana de turno. |
| `PUT /api/v2/enterprise/drivers/:id/vehicle` | `{ "vehiculo_id":UUID }` | Asigna vehículo a conductor. |
| `DELETE /api/v2/enterprise/drivers/:id/vehicle` | Sin body | Retira la asignación actual de vehículo. |

### Tableros, operación e informes

| Método y ruta | Query/body | Función |
|---|---|---|
| `GET /api/v2/enterprise/dashboard/kpis?desde=YYYY-MM-DD&hasta=YYYY-MM-DD` | Query opcional | Indicadores operativos para intervalo de fechas. |
| `GET /api/v2/enterprise/dashboard/financial-summary?periodo=...` | Query | Resumen financiero del período solicitado. |
| `GET /api/v2/enterprise/trips?desde=YYYY-MM-DD&hasta=YYYY-MM-DD&estado=...&pagina=N&limite=N` | Query | Lista viajes/servicios ejecutados con paginación y filtros. |
| `POST /api/v2/enterprise/trips/:assignmentID/close-expenses` | `{ "km_reales":number, "costo_combustible":number, "costo_peajes":number, "costo_mantenimiento":number, "costo_conductor":number, "otros_gastos":number, "observaciones"?:string }` | Cierra liquidación de la asignación, registra costos reales y permite calcular margen frente a tarifa. Los valores monetarios son COP; kilómetros reales >= 0. |
| `GET /api/v2/enterprise/reports/profitability?desde=YYYY-MM-DD&hasta=YYYY-MM-DD&vehiculo_id=UUID&conductor_id=UUID&pagina=N&limite=N` | Query | Reporte paginado de rentabilidad en período, opcionalmente por vehículo/conductor. `desde` y `hasta` son requeridos por el handler. |

### Aplicación del conductor

| Método y ruta | JSON/query | Función |
|---|---|---|
| `GET /api/v2/drivers/me` | — | Perfil del conductor asociado al usuario autenticado. |
| `GET /api/v2/drivers/me/documents?owner=...` | Query opcional | Lista documentos visibles para el conductor. |
| `GET /api/v2/drivers/me/documents/:owner/:documentID/file` | Path | Descarga/obtiene enlace o contenido del archivo autorizado. Requiere configuración de almacenamiento para archivos. |
| `GET /api/v2/drivers/me/day-summary?fecha=YYYY-MM-DD` | Query | Resumen diario de servicios/actividad; fecha según contrato de servicio. |
| `GET /api/v2/drivers/me/services` | — | Servicios asignados al conductor. |
| `POST /api/v2/drivers/me/devices/attach` | JSON de vinculación del servicio | Vincula el dispositivo autenticado al perfil de conductor. |
| `POST /api/v2/drivers/me/devices/detach` | JSON de desvinculación del servicio | Desvincula el dispositivo actual. |
| `POST /api/v2/drivers/me/location` | `{ "lat":number, "lon":number, "accuracy_m"?:number, "recorded_at":RFC3339 }` | Reporta ubicación vigente del conductor. Latitud -90..90, longitud -180..180, precisión 0..1000 m. |
| `POST /api/v2/drivers/me/telemetry` | JSON de telemetría del conductor según servicio | Ingesta telemetría asociada al conductor/operación. |
| `POST /api/v2/drivers/me/services/:id/start` | JSON opcional según servicio | Inicia el servicio asignado. |
| `POST /api/v2/drivers/me/services/:id/finish` | JSON opcional según servicio | Finaliza el servicio asignado. |

## Errores y validación

Los DTO aplican validaciones explícitas de UUID, correo, longitudes, enums, rangos numéricos y fechas cuando aparecen en las tablas. Los cuerpos excesivos se rechazan por el límite global configurado. La respuesta de error siempre incluye `errors[].code` y `errors[].message`; los errores de dependencias no configuradas usan `503`. La autorización por rol/acción se valida en servicios y repositorios empresariales, no se debe inferir de que una ruta acepte Bearer.

## Desarrollo local

Requisitos: Go `1.25.8` o compatible con `go.mod`; PostgreSQL y credenciales GCP dependen de las capacidades a ejecutar. El bootstrap del proyecto se realiza con Makefile; no se deben versionar secretos. Configura las variables requeridas a partir de `.env.example` (si está presente) y consulta `application/config` e `infrastructure/gcp/config` para nombres/validaciones vigentes.

```powershell
go run ./cmd/api
go test ./...
go build ./cmd/api
```

En el repositorio también están disponibles los targets `make help`, `make run`, `make test`, `make lint-safe`, `make architecture-check` y `make build`, sujetos a que Make esté instalado.

## Esquema y migraciones

Consulta [`migrations/README.md`](migrations/README.md) para el orden de migraciones, funciones/procedimientos SQL y modelo multi-tenant. No ejecutes migraciones contra entornos compartidos desde desarrollo sin el flujo operativo correspondiente.
