#!/usr/bin/env bash
# lib.sh - Configuración, estado y funciones comunes de los scripts de despliegue.
# shellcheck disable=SC2034  # las variables de configuración las usan desplegar.sh y destruir.sh
# No se ejecuta directamente: lo cargan desplegar.sh y destruir.sh.

shopt -s inherit_errexit 2>/dev/null || true

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${DEPLOY_CONFIG:-$LIB_DIR/deploy.env}"
STATE_FILE="$LIB_DIR/.deploy-state"

# ---------------------------------------------------------------------------
# Valores por defecto (se pueden sobrescribir en deploy.env)
# ---------------------------------------------------------------------------
AWS_PROFILE_NAME="lab"            # perfil del AWS CLI con las credenciales del laboratorio
REGION="us-east-1"
MONOREPO_DIR="$(cd "$LIB_DIR/.." && pwd)"   # carpeta que contiene UserService, AuthService, ...
JAR_VERSION="0.0.1-SNAPSHOT"
LAMBDA_ROLE_ARN=""                # vacío = se busca el rol LabRole

DB_INSTANCE_ID="mimi-db"
DB_CLASS="db.t3.micro"
DB_STORAGE_GB="20"
DB_ENGINE_VERSION="8.0"           # vacío = versión por defecto de RDS
DB_USERNAME="admin"

LAMBDA_MEMORY="1024"
LAMBDA_TIMEOUT="60"
CONSUMER_TIMEOUT="50"             # debe ser menor que QUEUE_VISIBILITY
JAVA_OPTS="-XX:+TieredCompilation -XX:TieredStopAtLevel=1"

MAIN_QUEUE="reserva-to-product.fifo"
DLQ_NAME="reserva-to-product-dlq.fifo"
QUEUE_MAX_RECEIVES="4"
QUEUE_VISIBILITY="300"

PRIVATE_CIDR_A="172.31.200.0/24"
PRIVATE_CIDR_B="172.31.201.0/24"

BUCKET_JARS=""                    # vacío = mimi-jars-<id de cuenta>
BUCKET_IMAGES=""                  # vacío = mimi-imagenes-<id de cuenta>
IMAGES_SERVICIOS_DIR=""           # vacío = ServicioService/src/main/resources/static/servicios
IMAGES_PRODUCTOS_DIR=""           # vacío = ProductService/src/main/resources/static/productos

LOCAL_ORIGIN="http://localhost:5173"   # origen de desarrollo que se agrega al CORS

# Kafka en AWS: la demostración de Kafka es solo local, así que las Lambdas que publican
# eventos (AuthService y, si aplica, ReservaService) reciben APP_KAFKA_ENABLED=false.
KAFKA_ENABLED="false"

# Datos de los usuarios de prueba que cargan los loaders (para la prueba de reserva)
TEST_USER_ID="2"
TEST_WORKER_ID="3"
TEST_SERVICE_ID="6"

if [ -f "$CONFIG_FILE" ]; then
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
fi

# ---------------------------------------------------------------------------
# Estado guardado entre fases (sin contraseñas)
# ---------------------------------------------------------------------------
touch "$STATE_FILE"
chmod 600 "$STATE_FILE"
# shellcheck disable=SC1090
source "$STATE_FILE"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

state_set() { # CLAVE VALOR
  local k="$1" v="$2"
  { grep -v "^${k}=" "$STATE_FILE" || true; } > "$STATE_FILE.tmp"
  printf "%s='%s'\n" "$k" "$v" >> "$STATE_FILE.tmp"
  mv "$STATE_FILE.tmp" "$STATE_FILE"
  chmod 600 "$STATE_FILE"
  printf -v "$k" '%s' "$v"
}

# ---------------------------------------------------------------------------
# Utilidades
# ---------------------------------------------------------------------------
log()  { printf '\n\033[1m==> %s\033[0m\n' "$*" >&2; }
info() { printf '    %s\n' "$*" >&2; }
warn() { printf '\033[33m[aviso]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[31m[error]\033[0m %s\n' "$*" >&2; exit 1; }

is_empty() { [ -z "${1:-}" ] || [ "$1" = "None" ] || [ "$1" = "null" ]; }

need() { # NOMBRE_VARIABLE...
  local v
  for v in "$@"; do
    if [ -z "${!v:-}" ]; then
      die "Falta el valor $v. Ejecuta antes la fase que lo crea (o revisa ./desplegar.sh estado)."
    fi
  done
}

awsx() {
  if [ -n "$AWS_PROFILE_NAME" ]; then
    aws --profile "$AWS_PROFILE_NAME" --region "$REGION" "$@"
  else
    aws --region "$REGION" "$@"
  fi
}

# Ejecuta un comando y acepta el error si su salida contiene PATRON (recurso ya existente).
tolerate() { # PATRON comando...
  local pat="$1" out
  shift
  if ! out=$("$@" 2>&1); then
    case "$out" in
      *$pat*) info "(ya existía)" ;;
      *) printf '%s\n' "$out" >&2; return 1 ;;
    esac
  fi
}

# Construye {"Variables": {...}} a partir de pares CLAVE=VALOR (seguro con caracteres especiales).
env_json() { # CLAVE=VALOR...
  local json='{}' pair
  for pair in "$@"; do
    json=$(jq -c --arg k "${pair%%=*}" --arg v "${pair#*=}" '. + {($k): $v}' <<<"$json")
  done
  jq -c '{Variables: .}' <<<"$json"
}

need_db_password() {
  if [ -z "${DB_PASSWORD:-}" ]; then
    local p2
    read -r -s -p "Contraseña de RDS (8 a 41 caracteres, sin / @ \" ni espacios): " DB_PASSWORD
    echo >&2
    read -r -s -p "Repite la contraseña: " p2
    echo >&2
    [ "$DB_PASSWORD" = "$p2" ] || die "Las contraseñas no coinciden."
  fi
  local re='^[^/@" [:space:]]{8,41}$'
  [[ "$DB_PASSWORD" =~ $re ]] || die "La contraseña no cumple los requisitos de RDS (8 a 41 caracteres, sin / @ \" ni espacios)."
  export DB_PASSWORD
}

# ---------------------------------------------------------------------------
# Comprobaciones previas: herramientas, credenciales, rol, VPC y subredes
# ---------------------------------------------------------------------------
preflight() {
  local c ident rows
  for c in aws jq curl; do
    command -v "$c" >/dev/null 2>&1 || die "Falta el comando '$c'. Instálalo (por ejemplo: sudo pacman -S jq curl)."
  done

  log "Comprobando credenciales de AWS (perfil: ${AWS_PROFILE_NAME:-ninguno}, región: $REGION)"
  if ! ident=$(awsx sts get-caller-identity --output json 2>&1); then
    die "No se pudo autenticar con AWS. Revisa el perfil '$AWS_PROFILE_NAME' y que las credenciales del laboratorio no hayan caducado."$'\n'"$ident"
  fi
  ACCOUNT_ID=$(jq -r .Account <<<"$ident")
  info "Cuenta: $ACCOUNT_ID"

  if [ -n "${STATE_ACCOUNT_ID:-}" ] && [ "$STATE_ACCOUNT_ID" != "$ACCOUNT_ID" ]; then
    die "El estado guardado pertenece a otra cuenta ($STATE_ACCOUNT_ID). Ejecuta: ./desplegar.sh limpiar-estado"
  fi
  state_set STATE_ACCOUNT_ID "$ACCOUNT_ID"

  if [ -z "$LAMBDA_ROLE_ARN" ]; then
    if ! LAMBDA_ROLE_ARN=$(awsx iam get-role --role-name LabRole --query Role.Arn --output text 2>/dev/null); then
      die "No encontré el rol LabRole. Define LAMBDA_ROLE_ARN en deploy.env."
    fi
  fi
  info "Rol de las Lambdas: $LAMBDA_ROLE_ARN"

  VPC_ID=$(awsx ec2 describe-vpcs --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId' --output text)
  if is_empty "$VPC_ID"; then
    die "No hay VPC por defecto en $REGION."
  fi
  VPC_CIDR=$(awsx ec2 describe-vpcs --vpc-ids "$VPC_ID" --query 'Vpcs[0].CidrBlock' --output text)
  info "VPC por defecto: $VPC_ID ($VPC_CIDR)"

  mapfile -t rows < <(awsx ec2 describe-subnets \
    --filters "Name=vpc-id,Values=$VPC_ID" "Name=default-for-az,Values=true" \
    --query 'sort_by(Subnets,&AvailabilityZone)[].[SubnetId,AvailabilityZone]' --output text)
  if [ "${#rows[@]}" -lt 2 ]; then
    die "Se necesitan al menos 2 subredes por defecto en la VPC."
  fi
  read -r SUBNET_A AZ_A <<<"${rows[0]}"
  read -r SUBNET_B AZ_B <<<"${rows[1]}"
  info "Subredes por defecto: $SUBNET_A ($AZ_A) y $SUBNET_B ($AZ_B)"

  : "${BUCKET_JARS:=mimi-jars-$ACCOUNT_ID}"
  : "${BUCKET_IMAGES:=mimi-imagenes-$ACCOUNT_ID}"
  : "${IMAGES_SERVICIOS_DIR:=$MONOREPO_DIR/ServicioService/src/main/resources/static/servicios}"
  : "${IMAGES_PRODUCTOS_DIR:=$MONOREPO_DIR/ProductService/src/main/resources/static/productos}"
}
