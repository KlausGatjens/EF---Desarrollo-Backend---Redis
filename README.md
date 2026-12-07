# EF - Desarrollo Backend - Redis

Base de datos **en memoria (Redis)** del *Sistema de Gestión de Reservas para Coworking*.
Contiene la configuración, la estructura de claves que usa la API y los scripts de
carga inicial, monitoreo y mantenimiento.

| Repositorio | Contenido |
| --- | --- |
| [EF---Desarrollo-Backend](https://github.com/KlausGatjens/EF---Desarrollo-Backend) | API en NestJS (se conecta a Redis con `ioredis`) |
| [EF---Desarrollo-Backend---SQL](https://github.com/KlausGatjens/EF---Desarrollo-Backend---SQL) | Información persistente en SQL Server |
| **EF---Desarrollo-Backend---Redis** (este) | Información en memoria en Redis |

## ¿Qué guarda Redis y qué guarda SQL Server?

| | SQL Server | Redis |
| --- | --- | --- |
| Rol | Fuente de verdad, información persistente | Información en memoria, de acceso rápido y temporal |
| Datos | Sedes, salas, usuarios, reservas | Caché, sesiones, tokens revocados, métricas |
| Si se pierde | Se pierde el negocio | La API la reconstruye desde SQL Server (salvo revocaciones y métricas, protegidas con AOF) |
| Integridad | Claves foráneas, CHECK, transacciones, procedimiento almacenado | Expiración automática (TTL) e invalidación desde la API |

Redis no reemplaza a SQL Server. Evita consultas repetidas a la base de datos y guarda
información de corta duración que no necesita un esquema relacional.

## Estructura

```
config/
  redis.conf                     Configuración para desarrollo (memoria, persistencia, red)
  users.acl                      Usuarios con permisos limitados (opcional, Redis 6+)
scripts/
  01_verificar_conexion.redis    Conexión, versión, memoria y persistencia
  02_carga_inicial.redis         Precarga de la caché con el catálogo de la carga inicial
  03_consultas_monitoreo.redis   Consultas para revisar claves, TTL y métricas
  04_limpiar_cache.lua           Limpieza de la caché con SCAN (mantenimiento)
diagrama/
  estructura_claves.png          Diagrama de la estructura de claves
docker-compose.yml               Redis con esta configuración (opcional)
```

## Estructura de claves

Todas las claves usan el prefijo `coworking:` y la forma `coworking:{uso}:{detalle}`. Así
se agrupan en Redis Insight, se pueden borrar por patrón con `SCAN` y un usuario ACL
puede limitarse a ese prefijo. La API las define en
[`src/database/redis/claves-redis.ts`](https://github.com/KlausGatjens/EF---Desarrollo-Backend/blob/main/src/database/redis/claves-redis.ts).

![Estructura de claves](diagrama/estructura_claves.png)

| Clave | Tipo | TTL | Contenido |
| --- | --- | --- | --- |
| `coworking:cache:sedes` | string (JSON) | `CACHE_TTL_CATALOGO` (600 s) | Lista de sedes |
| `coworking:cache:salas:lista:{filtro}` | string (JSON) | `CACHE_TTL_CATALOGO` (600 s) | Lista de salas para un filtro |
| `coworking:cache:salas:detalle:{codigoSala}` | string (JSON) | `CACHE_TTL_CATALOGO` (600 s) | Una sala |
| `coworking:cache:disponibilidad:{codigoSala}:{fecha}` | string (JSON) | `CACHE_TTL_DISPONIBILIDAD` (120 s) | Bloques ocupados y libres de una sala en un día |
| `coworking:sesion:{keycloakId}` | string (JSON) | `SESION_TTL` (900 s) o lo que le quede al token | Usuario de SQL Server asociado al token |
| `coworking:token:revocado:{jti}` | string (`"1"`) | Hasta la expiración del token | Token cerrado con `POST /auth/cerrar-sesion` |
| `coworking:metricas:{YYYY-MM-DD}` | hash | 7 días | Peticiones del día: `total` y `estado:{código}` |

`{filtro}` combina los parámetros de búsqueda, por ejemplo
`sede=todas;capacidad=0;inactivas=false` o
`sede=10000000-0000-4000-8000-000000000001;capacidad=6;inactivas=false`.

### Ejemplos de valores

```text
coworking:cache:salas:detalle:20000000-0000-4000-8000-000000000001
{"codigo":"20000000-0000-4000-8000-000000000001","codigoSede":"10000000-0000-4000-8000-000000000001",
 "nombreSede":"Sede Miraflores","nombre":"Sala Pacífico","capacidad":12,"precioHora":60,
 "activo":true,"disponible":true,"fechaCreacion":"2026-12-07T05:00:00.000Z"}

coworking:cache:disponibilidad:20000000-0000-4000-8000-000000000001:2026-12-08
{"codigoSala":"20000000-…","nombreSala":"Sala Pacífico","fecha":"2026-12-08",
 "zonaHoraria":"America/Lima","horarioAtencion":"08:00 - 22:00",
 "ocupados":[{"inicio":"2026-12-08T14:00:00.000Z","fin":"2026-12-08T17:00:00.000Z","horario":"09:00 - 12:00"}],
 "libres":[{"inicio":"…","fin":"…","horario":"08:00 - 09:00"},{"inicio":"…","fin":"…","horario":"12:00 - 22:00"}],
 "consultadoEn":"2026-12-07T19:30:00.000Z"}

coworking:sesion:6f1c2a9e-…   (sub del token de Keycloak)
{"codigo":"30000000-0000-4000-8000-000000000002","keycloakId":"6f1c2a9e-…",
 "nombres":"Ana Torres","correo":"ana.torres@mythos.test","activo":true,"fechaRegistro":"…"}

coworking:token:revocado:0b7e5c1d-…   (jti del token)
"1"

coworking:metricas:2026-12-07   (hash)
total -> 152    estado:200 -> 120    estado:201 -> 14    estado:401 -> 6    estado:409 -> 12
```

## Cómo la usa la API

### Caché (patrón cache-aside)

```mermaid
sequenceDiagram
    participant C as Cliente
    participant A as API NestJS
    participant R as Redis
    participant S as SQL Server
    C->>A: GET /api/v1/salas
    A->>R: GET coworking:cache:salas:lista:{filtro}
    alt Está en caché (hit)
        R-->>A: JSON
    else No está (miss)
        R-->>A: (nil)
        A->>S: SELECT ... FROM dbo.Salas
        S-->>A: filas
        A->>R: SET clave JSON EX 600
    end
    A-->>C: 200 lista de salas
```

**Invalidación.** Cuando algo cambia en SQL Server, la API borra las claves afectadas
para que la siguiente consulta lea el dato nuevo:

| Operación en la API | Claves que se borran |
| --- | --- |
| Crear o modificar una sede | `coworking:cache:sedes` y todas las claves `coworking:cache:salas:*` y `coworking:cache:disponibilidad:*` |
| Crear, modificar o desactivar una sala | `coworking:cache:salas:detalle:{sala}`, `coworking:cache:salas:lista:*`, `coworking:cache:disponibilidad:{sala}:*` |
| Registrar o cancelar una reserva | `coworking:cache:disponibilidad:{sala}:*` |
| Desactivar o activar un usuario | `coworking:sesion:{keycloakId}` |

Así la disponibilidad que ven los usuarios refleja cada reserva al instante, aunque esté
en caché. Si Redis no responde, la API omite la caché y consulta SQL Server.

### Sesiones y cierre de sesión

1. En cada petición, la API valida el JWT de Keycloak.
2. Busca `coworking:sesion:{sub}`. Si no existe, consulta o registra al usuario en SQL
   Server y guarda la sesión.
3. `POST /auth/cerrar-sesion` guarda `coworking:token:revocado:{jti}` con TTL igual al
   tiempo que le queda al token. Mientras exista, la API rechaza ese token con 401.
   Cuando el token expira, la clave desaparece sola.

Si Redis no responde al verificar una revocación, la API responde 503 en lugar de dejar
pasar el token.

### Métricas

El `LoggingMiddleware` de la API ejecuta, en una transacción `MULTI/EXEC`,
`HINCRBY coworking:metricas:{fecha} total 1`, `HINCRBY … estado:{código} 1` y `EXPIRE`
de 7 días. Se consultan con `GET /api/v1/salud/metricas` (admin).

## Instalación

Cualquiera de estas opciones sirve. La API se conecta con las variables `REDIS_*` de su
`.env`.

### Opción A: Memurai (Windows nativo)

Memurai es compatible con Redis y se instala como servicio de Windows. Descargar
**Memurai Developer** desde https://www.memurai.com/get-memurai e instalar. Queda
escuchando en `localhost:6379`. El cliente de línea de comandos es `memurai-cli`, que se
usa igual que `redis-cli`.

### Opción B: Docker

```powershell
docker compose up -d
docker compose exec redis redis-cli PING     # -> PONG
```

Usa `config/redis.conf` y publica el puerto solo en `127.0.0.1:6379`.

### Opción C: WSL (Ubuntu)

```bash
sudo apt update && sudo apt install -y redis-server
sudo redis-server /mnt/c/ruta/al/repo/config/redis.conf --daemonize yes
redis-cli PING
```

### Opción D: Redis en la nube (Redis Cloud, plan gratuito)

Crear una base de datos gratuita en https://redis.io/cloud y copiar el endpoint y la
contraseña al `.env` de la API:

```env
REDIS_HOST=redis-12345.c1.us-east-1-2.ec2.redns.redis-cloud.com
REDIS_PORT=12345
REDIS_USERNAME=default
REDIS_PASSWORD=la-contraseña
REDIS_TLS=false
```

### Configuración de la API

```env
REDIS_HOST=localhost
REDIS_PORT=6379
REDIS_USERNAME=
REDIS_PASSWORD=
REDIS_DB=0
REDIS_TLS=false
CACHE_TTL_CATALOGO=600
CACHE_TTL_DISPONIBILIDAD=120
SESION_TTL=900
```

## Scripts

`redis-cli` lee un archivo de comandos desde la entrada estándar. En PowerShell, usar
`cmd /c` para que la redirección conserve las tildes:

```powershell
cmd /c "redis-cli < scripts\01_verificar_conexion.redis"
cmd /c "redis-cli < scripts\02_carga_inicial.redis"
cmd /c "redis-cli < scripts\03_consultas_monitoreo.redis"
redis-cli --eval scripts\04_limpiar_cache.lua
```

Con Docker: `docker compose exec redis sh -c "redis-cli < /scripts/02_carga_inicial.redis"`.
Con Memurai, reemplazar `redis-cli` por `memurai-cli`.

| Script | Qué hace |
| --- | --- |
| `01_verificar_conexion.redis` | `PING`, versión, `maxmemory`, política de expulsión, AOF y claves por base |
| `02_carga_inicial.redis` | Precarga la caché con las sedes y salas de `DML/04_carga_inicial.sql`, en el mismo formato JSON que la API, con TTL de 600 s |
| `03_consultas_monitoreo.redis` | Lista las claves por tipo (caché, sesiones, revocados, métricas), TTL, memoria y aciertos de caché |
| `04_limpiar_cache.lua` | Borra `coworking:cache:*` con `SCAN` (o el patrón indicado). No toca sesiones, revocaciones ni métricas |

Limpiar solo la disponibilidad:

```powershell
redis-cli --eval scripts\04_limpiar_cache.lua , "coworking:cache:disponibilidad:*"
```

> No usar `KEYS *` ni `FLUSHALL`: `KEYS` bloquea Redis mientras recorre todas las claves
> y `FLUSHALL` borraría también los tokens revocados. Los scripts usan `SCAN`.

Para revisar las claves de forma visual, usar **Redis Insight**
(https://redis.io/insight), conectado a `localhost:6379`.

## Decisiones de configuración (`config/redis.conf`)

| Parámetro | Valor | Motivo |
| --- | --- | --- |
| `bind` | `127.0.0.1` | Solo acepta conexiones desde la misma PC |
| `maxmemory` | `256mb` | Límite para desarrollo |
| `maxmemory-policy` | `noeviction` | Redis no expulsa claves al llenarse. Si expulsara un token revocado, ese token volvería a ser válido. La caché deja de escribirse (la API usa SQL Server) y se libera sola por TTL |
| `appendonly` | `yes` | Persiste revocaciones y métricas si Redis se reinicia |
| `appendfsync` | `everysec` | Equilibrio entre rendimiento y durabilidad (se pierde como máximo 1 s) |
| `requirepass` / `aclfile` | comentados | Recomendados fuera de desarrollo. `users.acl` define un usuario `coworking-api` limitado a `~coworking:*` y sin comandos peligrosos |

Todas las claves de la aplicación tienen TTL, así que la memoria se libera sola: la
caché a los pocos minutos, las sesiones con el token y las métricas a los 7 días.
