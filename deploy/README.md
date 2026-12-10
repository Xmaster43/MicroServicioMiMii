# Despliegue de MicroServicioMiMii en AWS (laboratorio)

Scripts para recrear toda la infraestructura con el AWS CLI tras un reinicio del laboratorio.
Pensados para Linux (CachyOS). Crean: security groups, RDS, NAT Gateway y subredes privadas,
buckets de S3, colas SQS, las 6 Lambdas, el API Gateway y el trigger de SQS.
**Amplify queda manual** (conectar GitHub exige autorizar desde la consola).

## Archivos

| Archivo | Para qué sirve |
| --- | --- |
| `desplegar.sh` | Crea todo, por fases o de una vez |
| `destruir.sh` | Borra el NAT, la base de datos o todo |
| `lib.sh` | Funciones y configuración comunes (no se ejecuta solo) |
| `deploy.env.example` | Opciones configurables (cópialo a `deploy.env`) |

Colócalos en una carpeta `deploy/` dentro del monorepo, junto a `UserService/`, `AuthService/`, etc.
Agrega al `.gitignore`: `deploy/deploy.env` y `deploy/.deploy-state`.

## Requisitos

- AWS CLI v2, `jq` y `curl` (`sudo pacman -S jq curl`).
- Los 5 jars compilados **sin** perfil `local`: `./mvnw clean package -DskipTests` en cada servicio.
  El script avisa si un jar incluye Tomcat o `BOOT-INF`.
- Credenciales del laboratorio en un perfil del AWS CLI (ver abajo).

## Credenciales del laboratorio

1. En el panel del laboratorio: **AWS Details** → **Show** junto a *AWS CLI*.
2. Pega el bloque en `~/.aws/credentials`, cambiando el encabezado `[default]` por `[lab]`
   (incluye las **tres** líneas: clave, secreto y `aws_session_token`).
3. En `~/.aws/config` agrega:

```
[profile lab]
region = us-east-1
```

4. Comprueba: `aws sts get-caller-identity --profile lab`

Las credenciales caducan al terminar la sesión: si un comando falla con `ExpiredToken`, repite el paso 2.
Nunca las subas a git ni las pegues en chats.

## Uso

```fish
cd deploy
./desplegar.sh all
```

Pide la contraseña de RDS por teclado (8 a 41 caracteres, sin `/`, `@`, `"` ni espacios).
También puedes pasarla con la variable `DB_PASSWORD`, aunque queda en el historial del shell.

`all` lanza primero lo que más tarda (RDS y NAT Gateway) y mientras tanto crea S3 y SQS.
Tiempo estimado: 1 a 1,5 horas, casi todo espera de RDS y las primeras ejecuciones de las Lambdas.

### Fases sueltas

Todas son re-ejecutables: si un recurso ya existe, se reutiliza o se actualiza.

| Comando | Qué hace |
| --- | --- |
| `./desplegar.sh sg` | Security groups |
| `./desplegar.sh rds` | Crea RDS y espera a que esté disponible |
| `./desplegar.sh nat` | NAT Gateway, subredes privadas y rutas |
| `./desplegar.sh s3` | Buckets, jars e imágenes |
| `./desplegar.sh sqs` | Cola principal y DLQ |
| `./desplegar.sh apigw` | API Gateway (se crea antes que las Lambdas) |
| `./desplegar.sh lambdas` | User, Servicio, Product, Auth y Reserva (con su prueba cada una) |
| `./desplegar.sh consumer` | Lambda consumidora de SQS y su trigger |
| `./desplegar.sh probar` | Calienta los servicios, crea una reserva y lee los logs del consumidor |
| `./desplegar.sh cors https://prod.XXXX.amplifyapp.com` | Actualiza el CORS con el dominio de Amplify |
| `./desplegar.sh resumen` | Muestra las URLs y los pasos manuales |
| `./desplegar.sh estado` | Muestra los valores guardados |
| `./desplegar.sh limpiar-estado` | Borra los valores guardados |

Los valores intermedios (ids, URLs) se guardan en `.deploy-state` (sin contraseñas).
**Tras cada reinicio del laboratorio ejecuta `./desplegar.sh limpiar-estado`** antes de `all`.

## Después de `all`: pasos manuales en Amplify

1. En Amplify, variables de entorno **antes** del build:
   `VITE_API_BASE_URL` (la URL del API) y `VITE_IMAGES_BASE_URL` (la URL base de imágenes).
   Ambas aparecen en `./desplegar.sh resumen`.
2. Regla de reescritura del router (200 Rewrite hacia `/index.html`).
3. Con el dominio que te dé Amplify: `./desplegar.sh cors https://prod.XXXX.amplifyapp.com`
4. `./desplegar.sh probar`

## Limpieza

```fish
./destruir.sh nat     # solo el NAT Gateway y su IP elástica (lo que más cobra por hora)
./destruir.sh rds     # solo la base de datos
./destruir.sh todo    # todo lo creado (pide confirmación)
```

Las interfaces de red de las Lambdas tardan en liberarse (hasta ~20 minutos), así que borrar
subredes y security groups puede requerir reintentos; el script los hace solo.

## Problemas frecuentes

| Síntoma | Qué revisar |
| --- | --- |
| `No se pudo autenticar con AWS` | Perfil y credenciales del laboratorio (caducan) |
| `El estado guardado pertenece a otra cuenta` | `./desplegar.sh limpiar-estado` |
| `No existe .../target/X.jar` | Compilar ese servicio sin perfil `local` |
| El jar «parece incluir Tomcat o BOOT-INF» | Revisar el `pom.xml` (shade excluye `org.apache.tomcat.embed:*`) y recompilar |
| Falla `create-db-instance` | Clase o versión no disponible: cambiar `DB_CLASS` o `DB_ENGINE_VERSION` en `deploy.env` |
| `BucketAlreadyExists` | Nombre tomado por otra cuenta: define `BUCKET_JARS` o `BUCKET_IMAGES` |
| La prueba de una Lambda falla al arrancar | CloudWatch del `/aws/lambda/<nombre>`: buscar `Caused by` |
| Una Lambda no responde 200 en la prueba | Ver `Caused by` y que `DB_HOST` y la contraseña sean correctos |

## Kafka

La demostración de Kafka es solo local (docker-compose + AuditService en tu máquina), así que el
despliegue en AWS **no incluye Kafka ni AuditService**. Las Lambdas de AuthService y ReservaService
reciben `APP_KAFKA_ENABLED=false` (configurable con `KAFKA_ENABLED` en `deploy.env`); el código de
esos servicios debe leer `app.kafka.enabled` y no publicar cuando vale `false`. Sin eso, un `send()`
a un broker inexistente puede bloquear la petición hasta 60 segundos.

## Alcance y limitaciones

- Está probado a nivel de sintaxis y con `shellcheck`, pero **no se ha ejecutado contra una cuenta
  real de AWS**. La primera ejecución es la prueba de verdad: ve fase por fase
  (`sg`, `rds`, `nat`, ...) en vez de `all` si prefieres detectar fallos temprano.
- Asume los handlers `com.mimi.<Servicio>.StreamLambdaHandler::handleRequest` y la clase
  `com.mimi.ProductService.ProductServiceApplication`. Si cambiaron, edita `desplegar.sh`.
- Los permisos de las cuentas de laboratorio varían: si alguna llamada es denegada (por ejemplo,
  política pública de S3), el script avisa y sigue.
