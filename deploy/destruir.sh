#!/usr/bin/env bash
# destruir.sh - Borra recursos creados por desplegar.sh.
#
# Uso:  ./destruir.sh nat     Borra solo el NAT Gateway y su IP elástica (lo que más cobra)
#       ./destruir.sh rds     Borra solo la base de datos (se pierden los datos)
#       ./destruir.sh todo    Borra todo lo que creó desplegar.sh (pide confirmación)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

FUNCTIONS=(mimi-product-consumer mimi-reserva-service mimi-auth-service
  mimi-product-service mimi-servicio-service mimi-user-service)

confirm() {
  local ans
  read -r -p "$1 Escribe 'borrar' para continuar: " ans
  [ "$ans" = "borrar" ] || die "Cancelado."
}

# Ejecuta un comando; si falla, avisa y sigue (el recurso puede no existir ya).
try() {
  local out
  if ! out=$("$@" 2>&1); then
    warn "No se pudo ejecutar: ${*:1:6} ..."
    printf '    %s\n' "$(printf '%s' "$out" | head -n 2)" >&2
    return 0
  fi
}

# Reintenta un comando (por ejemplo, borrar subredes mientras Lambda libera sus interfaces de red).
retry() { # intentos segundos comando...
  local n="$1" wait="$2" i out
  shift 2
  for i in $(seq 1 "$n"); do
    if out=$("$@" 2>&1); then return 0; fi
    case "$out" in
      *NotFound*|*DoesNotExist*) return 0 ;;
    esac
    info "intento $i/$n falló; reintento en ${wait}s..."
    sleep "$wait"
  done
  warn "No se pudo completar: ${*:1:6} ..."
  printf '    %s\n' "$(printf '%s' "$out" | head -n 2)" >&2
  return 0
}

destroy_nat() {
  log "Borrando el NAT Gateway y su IP elástica"
  local nat alloc
  nat=$(awsx ec2 describe-nat-gateways \
    --filter "Name=tag:Name,Values=mimi-nat" "Name=state,Values=pending,available" \
    --query 'NatGateways[0].NatGatewayId' --output text)
  if is_empty "$nat"; then
    info "No hay NAT Gateway activo."
    alloc="${EIP_ALLOC:-}"
  else
    alloc=$(awsx ec2 describe-nat-gateways --nat-gateway-ids "$nat" \
      --query 'NatGateways[0].NatGatewayAddresses[0].AllocationId' --output text)
    awsx ec2 delete-nat-gateway --nat-gateway-id "$nat" >/dev/null
    info "Borrando $nat (tarda un par de minutos)..."
    awsx ec2 wait nat-gateway-deleted --nat-gateway-ids "$nat"
    info "NAT Gateway borrado."
  fi
  if is_empty "$alloc"; then
    if is_empty "$nat"; then
      info "No hay IP elástica pendiente."
    else
      warn "No encontré la IP elástica; revísala en EC2 -> Elastic IPs y libérala a mano."
    fi
  else
    try awsx ec2 release-address --allocation-id "$alloc"
    info "IP elástica liberada."
  fi
  state_set NAT_ID ""
  state_set EIP_ALLOC ""
  warn "ReservaService ya no tiene salida a internet hasta que vuelvas a crear el NAT (./desplegar.sh nat)."
}

destroy_rds() {
  log "Borrando la base de datos $DB_INSTANCE_ID"
  if awsx rds describe-db-instances --db-instance-identifier "$DB_INSTANCE_ID" >/dev/null 2>&1; then
    awsx rds delete-db-instance --db-instance-identifier "$DB_INSTANCE_ID" \
      --skip-final-snapshot --delete-automated-backups >/dev/null
    info "Borrado en curso (se pierden todos los datos)."
  else
    info "No existe la instancia $DB_INSTANCE_ID."
  fi
}

destroy_todo() {
  confirm "Esto borra Lambdas, API Gateway, colas, buckets (con su contenido), RDS, NAT, subredes y security groups."

  log "Trigger de SQS y Lambdas"
  local uuid fn
  for uuid in $(awsx lambda list-event-source-mappings --function-name mimi-product-consumer \
      --query 'EventSourceMappings[].UUID' --output text 2>/dev/null || true); do
    try awsx lambda delete-event-source-mapping --uuid "$uuid"
  done
  for fn in "${FUNCTIONS[@]}"; do
    try awsx lambda delete-function --function-name "$fn"
  done

  log "API Gateway"
  local api
  api=$(awsx apigatewayv2 get-apis --query "Items[?Name=='mimi-api'].ApiId | [0]" --output text)
  if ! is_empty "$api"; then
    try awsx apigatewayv2 delete-api --api-id "$api"
  fi

  log "Colas SQS"
  local url q
  for q in "$MAIN_QUEUE" "$DLQ_NAME"; do
    if url=$(awsx sqs get-queue-url --queue-name "$q" --query QueueUrl --output text 2>/dev/null); then
      try awsx sqs delete-queue --queue-url "$url"
    fi
  done

  log "Buckets de S3"
  local b
  for b in "${BUCKET_JARS:-mimi-jars-$ACCOUNT_ID}" "${BUCKET_IMAGES:-mimi-imagenes-$ACCOUNT_ID}"; do
    if awsx s3api head-bucket --bucket "$b" >/dev/null 2>&1; then
      try awsx s3 rb "s3://$b" --force
    fi
  done

  destroy_rds
  info "Esperando a que RDS termine de borrarse (varios minutos)..."
  awsx rds wait db-instance-deleted --db-instance-identifier "$DB_INSTANCE_ID" 2>/dev/null || true

  destroy_nat

  log "Tabla de rutas, subredes privadas y security groups"
  local rt assoc id
  rt=$(awsx ec2 describe-route-tables \
    --filters "Name=vpc-id,Values=$VPC_ID" "Name=tag:Name,Values=mimi-private-rt" \
    --query 'RouteTables[0].RouteTableId' --output text)
  if ! is_empty "$rt"; then
    for assoc in $(awsx ec2 describe-route-tables --route-table-ids "$rt" --output json |
        jq -r '.RouteTables[0].Associations[] | select(.Main == false) | .RouteTableAssociationId'); do
      try awsx ec2 disassociate-route-table --association-id "$assoc"
    done
    try awsx ec2 delete-route-table --route-table-id "$rt"
  fi

  warn "Las interfaces de red de las Lambdas tardan en liberarse (hasta ~20 minutos). Reintento el borrado..."
  for id in $(awsx ec2 describe-subnets \
      --filters "Name=vpc-id,Values=$VPC_ID" "Name=tag:Name,Values=mimi-private-a,mimi-private-b" \
      --query 'Subnets[].SubnetId' --output text); do
    retry 10 60 awsx ec2 delete-subnet --subnet-id "$id"
  done
  for id in $(awsx ec2 describe-security-groups \
      --filters "Name=vpc-id,Values=$VPC_ID" "Name=group-name,Values=mimi-rds-sg,mimi-lambda-sg" \
      --query 'SecurityGroups[].GroupId' --output text); do
    retry 10 60 awsx ec2 delete-security-group --group-id "$id"
  done

  : > "$STATE_FILE"
  info "Estado local borrado. Listo."
}

main() {
  local cmd="${1:-ayuda}"
  case "$cmd" in
    nat|rds|todo) ;;
    *)
      cat <<EOF
Uso: ./destruir.sh <nat|rds|todo>
  nat    Borra solo el NAT Gateway y su IP elástica (lo que más cobra)
  rds    Borra solo la base de datos
  todo   Borra todo lo que creó desplegar.sh (pide confirmación)
EOF
      return 0
      ;;
  esac
  preflight
  case "$cmd" in
    nat) destroy_nat ;;
    rds) confirm "Esto borra la base de datos y todos sus datos."; destroy_rds ;;
    todo) destroy_todo ;;
  esac
}

main "$@"
