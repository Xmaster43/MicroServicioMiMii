#!/usr/bin/env bash
# desplegar.sh - Despliega MicroServicioMiMii en AWS (laboratorio) con el AWS CLI.
#
# Uso:  ./desplegar.sh <fase>      (ver ./desplegar.sh ayuda)
#
# Requisitos: AWS CLI v2 con un perfil del laboratorio (por defecto "lab"), jq y curl.
# Todas las fases son re-ejecutables: si un recurso ya existe, se reutiliza o se actualiza.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

SERVICES=(UserService ServicioService AuthService ReservaService ProductService)

# Prefijos de ruta de cada Lambda en el API Gateway
declare -A FN_ROUTES=(
  [mimi-user-service]="/api/users /api/roles"
  [mimi-servicio-service]="/api/servicios /api/categorias"
  [mimi-product-service]="/api/products"
  [mimi-auth-service]="/api/auth"
  [mimi-reserva-service]="/api/reservas"
)

jar_path() { printf '%s/%s/target/%s-%s.jar' "$MONOREPO_DIR" "$1" "$1" "$JAR_VERSION"; }

# ===========================================================================
# Fase 0 - Jars
# ===========================================================================
check_jars() {
  local s j listing
  for s in "${SERVICES[@]}"; do
    j=$(jar_path "$s")
    if [ ! -f "$j" ]; then
      die "No existe $j. Compílalo con: (cd $MONOREPO_DIR/$s && ./mvnw clean package -DskipTests)"
    fi
    if command -v unzip >/dev/null 2>&1; then
      listing=$(unzip -Z1 "$j")
      if grep -q -e 'BOOT-INF/' -e 'tomcat-embed' -e '^org/apache/catalina/' <<<"$listing"; then
        warn "$s: el jar parece incluir Tomcat o ser un jar de Spring Boot (BOOT-INF). No sirve para Lambda; revisa el pom y recompila."
      fi
    fi
  done
}

# ===========================================================================
# Fase 1 - Security groups
# ===========================================================================
ensure_sg() { # nombre descripcion -> imprime el id
  local name="$1" desc="$2" id
  id=$(awsx ec2 describe-security-groups \
    --filters "Name=group-name,Values=$name" "Name=vpc-id,Values=$VPC_ID" \
    --query 'SecurityGroups[0].GroupId' --output text)
  if is_empty "$id"; then
    id=$(awsx ec2 create-security-group --group-name "$name" --description "$desc" \
      --vpc-id "$VPC_ID" --query GroupId --output text)
    info "creado $name ($id)" >&2
  else
    info "ya existe $name ($id)" >&2
  fi
  printf '%s' "$id"
}

phase_sg() {
  log "Fase 1 - Security groups"
  local id
  id=$(ensure_sg mimi-lambda-sg "Lambdas Mimi")
  state_set LAMBDA_SG "$id"
  id=$(ensure_sg mimi-rds-sg "RDS Mimi")
  state_set RDS_SG "$id"
  tolerate Duplicate awsx ec2 authorize-security-group-ingress \
    --group-id "$RDS_SG" --protocol tcp --port 3306 --source-group "$LAMBDA_SG"
  info "RDS acepta conexiones MySQL (3306) solo desde mimi-lambda-sg"
}

# ===========================================================================
# Fase 2 - RDS
# ===========================================================================
phase_rds_create() {
  log "Fase 2 - RDS: creación de la instancia $DB_INSTANCE_ID"
  need RDS_SG
  need_db_password
  if awsx rds describe-db-instances --db-instance-identifier "$DB_INSTANCE_ID" >/dev/null 2>&1; then
    info "La instancia $DB_INSTANCE_ID ya existe (la contraseña debe ser la que se usó al crearla)."
    return 0
  fi
  local args=(rds create-db-instance
    --db-instance-identifier "$DB_INSTANCE_ID"
    --engine mysql
    --db-instance-class "$DB_CLASS"
    --allocated-storage "$DB_STORAGE_GB"
    --master-username "$DB_USERNAME"
    --master-user-password "$DB_PASSWORD"
    --vpc-security-group-ids "$RDS_SG"
    --no-publicly-accessible
    --no-multi-az
    --backup-retention-period 0
    --monitoring-interval 0
    --no-enable-performance-insights
    --no-deletion-protection
    --no-auto-minor-version-upgrade
    --query DBInstance.DBInstanceStatus --output text)
  local out
  if [ -n "$DB_ENGINE_VERSION" ]; then
    if out=$(awsx "${args[@]}" --engine-version "$DB_ENGINE_VERSION" 2>&1); then
      info "RDS en creación (MySQL $DB_ENGINE_VERSION): estado $out"
      return 0
    fi
    warn "Falló la creación con engine-version=$DB_ENGINE_VERSION:"
    printf '%s\n' "$out" >&2
    warn "Reintento con la versión por defecto de RDS..."
  fi
  out=$(awsx "${args[@]}")
  info "RDS en creación: estado $out"
}

phase_rds_wait() {
  log "Fase 2 - RDS: esperando a que quede disponible (5 a 10 minutos)"
  awsx rds wait db-instance-available --db-instance-identifier "$DB_INSTANCE_ID"
  local host
  host=$(awsx rds describe-db-instances --db-instance-identifier "$DB_INSTANCE_ID" \
    --query 'DBInstances[0].Endpoint.Address' --output text)
  state_set DB_HOST "$host"
  info "Endpoint: $DB_HOST"
}

# ===========================================================================
# Fase 3 - NAT Gateway y subredes privadas (solo para ReservaService)
# ===========================================================================
ensure_subnet() { # nombre cidr az -> imprime el id
  local name="$1" cidr="$2" az="$3" id
  id=$(awsx ec2 describe-subnets \
    --filters "Name=vpc-id,Values=$VPC_ID" "Name=tag:Name,Values=$name" \
    --query 'Subnets[0].SubnetId' --output text)
  if is_empty "$id"; then
    id=$(awsx ec2 create-subnet --vpc-id "$VPC_ID" --cidr-block "$cidr" --availability-zone "$az" \
      --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=$name}]" \
      --query Subnet.SubnetId --output text)
    info "creada $name ($id, $cidr)" >&2
  else
    info "ya existe $name ($id)" >&2
  fi
  printf '%s' "$id"
}

phase_nat_create() {
  log "Fase 3 - NAT Gateway y subredes privadas: creación"
  if [ "$VPC_CIDR" != "172.31.0.0/16" ]; then
    warn "La VPC no es 172.31.0.0/16 ($VPC_CIDR). Revisa PRIVATE_CIDR_A y PRIVATE_CIDR_B en deploy.env."
  fi
  local id nat alloc
  id=$(ensure_subnet mimi-private-a "$PRIVATE_CIDR_A" "$AZ_A")
  state_set PRIVATE_A "$id"
  id=$(ensure_subnet mimi-private-b "$PRIVATE_CIDR_B" "$AZ_B")
  state_set PRIVATE_B "$id"

  nat=$(awsx ec2 describe-nat-gateways \
    --filter "Name=tag:Name,Values=mimi-nat" "Name=state,Values=pending,available" \
    --query 'NatGateways[0].NatGatewayId' --output text)
  if is_empty "$nat"; then
    alloc=$(awsx ec2 allocate-address --domain vpc --query AllocationId --output text)
    state_set EIP_ALLOC "$alloc"
    nat=$(awsx ec2 create-nat-gateway --subnet-id "$SUBNET_A" --allocation-id "$alloc" \
      --tag-specifications "ResourceType=natgateway,Tags=[{Key=Name,Value=mimi-nat}]" \
      --query NatGateway.NatGatewayId --output text)
    info "NAT Gateway en creación: $nat"
  else
    info "Ya existe el NAT Gateway $nat"
  fi
  state_set NAT_ID "$nat"
}

phase_nat_finish() {
  log "Fase 3 - NAT Gateway: esperando y configurando rutas"
  need NAT_ID PRIVATE_A PRIVATE_B
  awsx ec2 wait nat-gateway-available --nat-gateway-ids "$NAT_ID"

  local rt
  rt=$(awsx ec2 describe-route-tables \
    --filters "Name=vpc-id,Values=$VPC_ID" "Name=tag:Name,Values=mimi-private-rt" \
    --query 'RouteTables[0].RouteTableId' --output text)
  if is_empty "$rt"; then
    rt=$(awsx ec2 create-route-table --vpc-id "$VPC_ID" \
      --tag-specifications "ResourceType=route-table,Tags=[{Key=Name,Value=mimi-private-rt}]" \
      --query RouteTable.RouteTableId --output text)
    info "creada la tabla de rutas $rt"
  fi
  state_set ROUTE_TABLE "$rt"

  tolerate RouteAlreadyExists awsx ec2 create-route --route-table-id "$rt" \
    --destination-cidr-block 0.0.0.0/0 --nat-gateway-id "$NAT_ID"
  tolerate AlreadyAssociated awsx ec2 associate-route-table --route-table-id "$rt" --subnet-id "$PRIVATE_A"
  tolerate AlreadyAssociated awsx ec2 associate-route-table --route-table-id "$rt" --subnet-id "$PRIVATE_B"
  info "Las subredes privadas salen a internet por $NAT_ID"
}

# ===========================================================================
# Fase 4 - S3 (jars e imágenes)
# ===========================================================================
ensure_bucket() {
  local b="$1"
  if awsx s3api head-bucket --bucket "$b" >/dev/null 2>&1; then
    info "ya existe el bucket $b"
    return 0
  fi
  if [ "$REGION" = "us-east-1" ]; then
    awsx s3api create-bucket --bucket "$b" >/dev/null
  else
    awsx s3api create-bucket --bucket "$b" \
      --create-bucket-configuration "LocationConstraint=$REGION" >/dev/null
  fi
  info "creado el bucket $b"
}

phase_s3() {
  log "Fase 4 - S3"
  check_jars
  ensure_bucket "$BUCKET_JARS"
  ensure_bucket "$BUCKET_IMAGES"

  local s
  for s in "${SERVICES[@]}"; do
    info "subiendo $s.jar"
    awsx s3 cp "$(jar_path "$s")" "s3://$BUCKET_JARS/$s.jar" --only-show-errors
  done

  info "configurando el bucket de imágenes como público (solo lectura)"
  if awsx s3api put-public-access-block --bucket "$BUCKET_IMAGES" \
      --public-access-block-configuration \
      BlockPublicAcls=false,IgnorePublicAcls=false,BlockPublicPolicy=false,RestrictPublicBuckets=false; then
    jq -n --arg b "$BUCKET_IMAGES" '{
      Version: "2012-10-17",
      Statement: [{Effect: "Allow", Principal: "*", Action: "s3:GetObject",
                   Resource: ("arn:aws:s3:::" + $b + "/*")}]}' > "$TMP_DIR/policy.json"
    if ! awsx s3api put-bucket-policy --bucket "$BUCKET_IMAGES" --policy "file://$TMP_DIR/policy.json"; then
      warn "No se pudo aplicar la política pública al bucket de imágenes (¿el laboratorio lo impide?)."
    fi
  else
    warn "No se pudo desactivar el bloqueo de acceso público del bucket de imágenes."
  fi

  if [ -d "$IMAGES_SERVICIOS_DIR" ]; then
    info "subiendo imágenes de servicios"
    awsx s3 sync "$IMAGES_SERVICIOS_DIR" "s3://$BUCKET_IMAGES/servicios/" --only-show-errors
  else
    warn "No existe $IMAGES_SERVICIOS_DIR: súbelas a mano o define IMAGES_SERVICIOS_DIR en deploy.env."
  fi
  if [ -d "$IMAGES_PRODUCTOS_DIR" ]; then
    info "subiendo imágenes de productos"
    awsx s3 sync "$IMAGES_PRODUCTOS_DIR" "s3://$BUCKET_IMAGES/productos/" --only-show-errors
  else
    warn "No existe $IMAGES_PRODUCTOS_DIR: súbelas a mano o define IMAGES_PRODUCTOS_DIR en deploy.env."
  fi

  state_set IMAGES_BASE_URL "https://$BUCKET_IMAGES.s3.$REGION.amazonaws.com"
  info "URL base de imágenes: $IMAGES_BASE_URL"
}

# ===========================================================================
# Fase 5 - SQS
# ===========================================================================
phase_sqs() {
  log "Fase 5 - Colas SQS"
  local dlq_url dlq_arn main_url main_arn

  if ! dlq_url=$(awsx sqs get-queue-url --queue-name "$DLQ_NAME" --query QueueUrl --output text 2>/dev/null); then
    dlq_url=$(awsx sqs create-queue --queue-name "$DLQ_NAME" \
      --attributes "FifoQueue=true,ContentBasedDeduplication=true,MessageRetentionPeriod=1209600" \
      --query QueueUrl --output text)
    info "creada la DLQ $DLQ_NAME"
  else
    info "ya existe la DLQ $DLQ_NAME"
  fi
  dlq_arn=$(awsx sqs get-queue-attributes --queue-url "$dlq_url" \
    --attribute-names QueueArn --query Attributes.QueueArn --output text)

  jq -n --arg arn "$dlq_arn" --arg vt "$QUEUE_VISIBILITY" --argjson max "$QUEUE_MAX_RECEIVES" '{
      FifoQueue: "true",
      ContentBasedDeduplication: "true",
      VisibilityTimeout: $vt,
      RedrivePolicy: ({deadLetterTargetArn: $arn, maxReceiveCount: $max} | tojson)}' > "$TMP_DIR/queue-attrs.json"

  if main_url=$(awsx sqs get-queue-url --queue-name "$MAIN_QUEUE" --query QueueUrl --output text 2>/dev/null); then
    info "ya existe la cola $MAIN_QUEUE: actualizo sus atributos"
    jq 'del(.FifoQueue)' "$TMP_DIR/queue-attrs.json" > "$TMP_DIR/queue-attrs-set.json"
    awsx sqs set-queue-attributes --queue-url "$main_url" --attributes "file://$TMP_DIR/queue-attrs-set.json"
  else
    main_url=$(awsx sqs create-queue --queue-name "$MAIN_QUEUE" \
      --attributes "file://$TMP_DIR/queue-attrs.json" --query QueueUrl --output text)
    info "creada la cola $MAIN_QUEUE"
  fi
  main_arn=$(awsx sqs get-queue-attributes --queue-url "$main_url" \
    --attribute-names QueueArn --query Attributes.QueueArn --output text)

  state_set QUEUE_URL "$main_url"
  state_set QUEUE_ARN "$main_arn"
  info "URL de la cola: $QUEUE_URL"
}

# ===========================================================================
# Fase 7 - API Gateway (HTTP API)
# ===========================================================================
cors_json() { # origen...
  local origins
  origins=$(printf '%s\n' "$@" | jq -R . | jq -sc .)
  jq -nc --argjson o "$origins" '{
    AllowOrigins: $o,
    AllowMethods: ["GET","POST","PUT","PATCH","DELETE","OPTIONS"],
    AllowHeaders: ["content-type","authorization"],
    MaxAge: 300}'
}

phase_apigw() {
  log "Fase 7 - API Gateway (HTTP API mimi-api)"
  local id="" out
  if [ -n "${API_ID:-}" ] && awsx apigatewayv2 get-api --api-id "$API_ID" >/dev/null 2>&1; then
    id="$API_ID"
    info "API existente: $id"
  else
    id=$(awsx apigatewayv2 get-apis --query "Items[?Name=='mimi-api'].ApiId | [0]" --output text)
    if is_empty "$id"; then
      out=$(awsx apigatewayv2 create-api --name mimi-api --protocol-type HTTP \
        --cors-configuration "$(cors_json '*')" --output json)
      id=$(jq -r .ApiId <<<"$out")
      info "API creada: $id"
    else
      info "API existente: $id"
    fi
  fi
  state_set API_ID "$id"

  local endpoint
  endpoint=$(awsx apigatewayv2 get-api --api-id "$API_ID" --query ApiEndpoint --output text)
  state_set API_URL "${endpoint%/}"

  # shellcheck disable=SC2016  # '$default' es el nombre literal del stage
  if ! awsx apigatewayv2 get-stage --api-id "$API_ID" --stage-name '$default' >/dev/null 2>&1; then
    awsx apigatewayv2 create-stage --api-id "$API_ID" --stage-name '$default' --auto-deploy >/dev/null
    info "stage \$default creado con auto-deploy"
  fi
  info "URL del API: $API_URL"
}

# Conecta una Lambda al API: integración (payload 1.0), rutas y permiso de invocación.
apigw_attach() { # nombre-de-la-funcion
  local fn="$1" fn_arn integ prefix key rid
  need API_ID
  fn_arn="arn:aws:lambda:$REGION:$ACCOUNT_ID:function:$fn"

  integ=$(awsx apigatewayv2 get-integrations --api-id "$API_ID" \
    --query "Items[?IntegrationUri=='$fn_arn'].IntegrationId | [0]" --output text)
  if is_empty "$integ"; then
    integ=$(awsx apigatewayv2 create-integration --api-id "$API_ID" --integration-type AWS_PROXY \
      --integration-uri "$fn_arn" --integration-method POST --payload-format-version 1.0 \
      --query IntegrationId --output text)
    info "integración creada para $fn"
  else
    awsx apigatewayv2 update-integration --api-id "$API_ID" --integration-id "$integ" \
      --payload-format-version 1.0 >/dev/null
  fi

  for prefix in ${FN_ROUTES[$fn]}; do
    for key in "ANY $prefix" "ANY $prefix/{proxy+}"; do
      rid=$(awsx apigatewayv2 get-routes --api-id "$API_ID" \
        --query "Items[?RouteKey=='$key'].RouteId | [0]" --output text)
      if is_empty "$rid"; then
        awsx apigatewayv2 create-route --api-id "$API_ID" --route-key "$key" \
          --target "integrations/$integ" >/dev/null
      else
        awsx apigatewayv2 update-route --api-id "$API_ID" --route-id "$rid" \
          --target "integrations/$integ" >/dev/null
      fi
    done
    info "rutas $prefix y $prefix/{proxy+} -> $fn"
  done

  tolerate ResourceConflict awsx lambda add-permission --function-name "$fn" \
    --statement-id apigw-invoke --action lambda:InvokeFunction --principal apigateway.amazonaws.com \
    --source-arn "arn:aws:execute-api:$REGION:$ACCOUNT_ID:$API_ID/*/*"
}

# ===========================================================================
# Lambdas
# ===========================================================================
COMMON_ENV=()
build_common_env() {
  need DB_HOST
  need_db_password
  COMMON_ENV=("DB_HOST=$DB_HOST" "DB_USERNAME=$DB_USERNAME" "DB_PASSWORD=$DB_PASSWORD"
    "JAVA_TOOL_OPTIONS=$JAVA_OPTS" "SPRING_JPA_SHOW_SQL=false")
}

lambda_deploy() { # nombre handler jar timeout vpc|none env-json
  local name="$1" handler="$2" key="$3" timeout="$4" vpc="$5" envjson="$6"
  local envfile="$TMP_DIR/env-$name.json"
  printf '%s' "$envjson" > "$envfile"
  local vpcargs=()
  if [ "$vpc" != "none" ]; then
    vpcargs=(--vpc-config "$vpc")
  fi

  if awsx lambda get-function --function-name "$name" >/dev/null 2>&1; then
    info "$name ya existe: actualizo código y configuración"
    awsx lambda update-function-code --function-name "$name" \
      --s3-bucket "$BUCKET_JARS" --s3-key "$key" >/dev/null
    awsx lambda wait function-updated-v2 --function-name "$name"
    awsx lambda update-function-configuration --function-name "$name" \
      --handler "$handler" --timeout "$timeout" --memory-size "$LAMBDA_MEMORY" \
      --environment "file://$envfile" "${vpcargs[@]}" >/dev/null
    awsx lambda wait function-updated-v2 --function-name "$name"
  else
    info "creando $name"
    awsx lambda create-function --function-name "$name" --runtime java21 --architectures x86_64 \
      --role "$LAMBDA_ROLE_ARN" --handler "$handler" \
      --code "S3Bucket=$BUCKET_JARS,S3Key=$key" \
      --timeout "$timeout" --memory-size "$LAMBDA_MEMORY" \
      --environment "file://$envfile" "${vpcargs[@]}" >/dev/null
    awsx lambda wait function-active-v2 --function-name "$name"
  fi
}

# Invoca la Lambda con un evento GET y muestra el statusCode. La primera invocación
# crea las tablas y carga los datos iniciales (puede tardar 20 a 40 segundos).
smoke() { # nombre ruta [codigos-esperados...]
  local name="$1" path="$2"
  shift 2
  local ev="$TMP_DIR/event.json" out="$TMP_DIR/out-$name.json" meta code
  jq -n --arg p "$path" '{httpMethod:"GET",path:$p,headers:{Accept:"application/json"},requestContext:{identity:{}}}' > "$ev"
  info "probando $name (GET $path)... la primera vez tarda"
  if ! meta=$(awsx lambda invoke --function-name "$name" --cli-read-timeout 300 \
      --cli-binary-format raw-in-base64-out --payload "fileb://$ev" "$out" 2>&1); then
    warn "No se pudo invocar $name:"
    printf '%s\n' "$meta" >&2
    return 0
  fi
  if jq -e '.FunctionError' <<<"$meta" >/dev/null 2>&1; then
    warn "$name falló al arrancar. Revisa sus logs en CloudWatch (busca 'Caused by'):"
    jq -r '.errorMessage // empty' "$out" >&2 || true
    return 0
  fi
  code=$(jq -r '.statusCode // "?"' "$out")
  if [ "$#" -eq 0 ]; then
    set -- 200 204
  fi
  local ok=""
  for e in "$@"; do
    if [ "$code" = "$e" ]; then ok=1; fi
  done
  if [ -n "$ok" ]; then
    info "$name respondió $code"
  else
    warn "$name respondió $code (se esperaba: $*)"
  fi
}

phase_lambdas_api() {
  log "Fase 6 - Lambdas de API (UserService, ServicioService y ProductService)"
  need LAMBDA_SG
  need API_ID
  build_common_env
  local vpc="SubnetIds=$SUBNET_A,$SUBNET_B,SecurityGroupIds=$LAMBDA_SG"

  lambda_deploy mimi-user-service "com.mimi.UserService.StreamLambdaHandler::handleRequest" \
    UserService.jar "$LAMBDA_TIMEOUT" "$vpc" "$(env_json "${COMMON_ENV[@]}")"
  apigw_attach mimi-user-service
  smoke mimi-user-service /api/roles

  need IMAGES_BASE_URL
  lambda_deploy mimi-servicio-service "com.mimi.ServicioService.StreamLambdaHandler::handleRequest" \
    ServicioService.jar "$LAMBDA_TIMEOUT" "$vpc" \
    "$(env_json "${COMMON_ENV[@]}" "APP_IMAGES_BASE_URL=$IMAGES_BASE_URL")"
  apigw_attach mimi-servicio-service
  smoke mimi-servicio-service /api/servicios

  lambda_deploy mimi-product-service "com.mimi.ProductService.StreamLambdaHandler::handleRequest" \
    ProductService.jar "$LAMBDA_TIMEOUT" "$vpc" "$(env_json "${COMMON_ENV[@]}")"
  apigw_attach mimi-product-service
  smoke mimi-product-service /api/products
}

phase_lambdas_auth_reserva() {
  log "Fase 8 - Lambdas de AuthService y ReservaService"
  need LAMBDA_SG API_ID API_URL QUEUE_URL PRIVATE_A PRIVATE_B
  build_common_env

  lambda_deploy mimi-auth-service "com.mimi.AuthService.StreamLambdaHandler::handleRequest" \
    AuthService.jar "$LAMBDA_TIMEOUT" none \
    "$(env_json "USERSERVICE_URL=$API_URL" "JAVA_TOOL_OPTIONS=$JAVA_OPTS" "APP_KAFKA_ENABLED=$KAFKA_ENABLED")"
  apigw_attach mimi-auth-service
  smoke mimi-auth-service /api/auth/prueba 401 403 404 405

  local vpc="SubnetIds=$PRIVATE_A,$PRIVATE_B,SecurityGroupIds=$LAMBDA_SG"
  lambda_deploy mimi-reserva-service "com.mimi.ReservaService.StreamLambdaHandler::handleRequest" \
    ReservaService.jar "$LAMBDA_TIMEOUT" "$vpc" \
    "$(env_json "${COMMON_ENV[@]}" "USERSERVICE_URL=$API_URL" "SERVICIOSERVICE_URL=$API_URL" \
        "SQS_RESERVA_PRODUCT_QUEUE_URL=$QUEUE_URL" "APP_KAFKA_ENABLED=$KAFKA_ENABLED")"
  apigw_attach mimi-reserva-service
  smoke mimi-reserva-service /api/reservas/all
}

phase_lambdas() {
  phase_lambdas_api
  phase_lambdas_auth_reserva
}

phase_consumer() {
  log "Fase 9 - Consumidor de SQS (mimi-product-consumer)"
  need LAMBDA_SG QUEUE_ARN
  build_common_env
  local name="mimi-product-consumer" vpc uuid state=""
  vpc="SubnetIds=$SUBNET_A,$SUBNET_B,SecurityGroupIds=$LAMBDA_SG"

  lambda_deploy "$name" "org.springframework.cloud.function.adapter.aws.FunctionInvoker::handleRequest" \
    ProductService.jar "$CONSUMER_TIMEOUT" "$vpc" \
    "$(env_json "${COMMON_ENV[@]}" \
        "MAIN_CLASS=com.mimi.ProductService.ProductServiceApplication" \
        "SPRING_CLOUD_FUNCTION_DEFINITION=reservaEventHandler" \
        "SPRING_AUTOCONFIGURE_EXCLUDE=org.springframework.cloud.function.serverless.web.ServerlessAutoConfiguration")"

  uuid=$(awsx lambda list-event-source-mappings --function-name "$name" \
    --event-source-arn "$QUEUE_ARN" --query 'EventSourceMappings[0].UUID' --output text)
  if is_empty "$uuid"; then
    uuid=$(awsx lambda create-event-source-mapping --function-name "$name" \
      --event-source-arn "$QUEUE_ARN" --batch-size 10 \
      --function-response-types ReportBatchItemFailures --query UUID --output text)
    info "trigger de SQS creado ($uuid)"
  else
    info "el trigger de SQS ya existía ($uuid)"
  fi
  for _ in $(seq 1 24); do
    state=$(awsx lambda get-event-source-mapping --uuid "$uuid" --query State --output text)
    if [ "$state" = "Enabled" ]; then break; fi
    sleep 5
  done
  if [ "$state" = "Enabled" ]; then
    info "trigger Enabled con Report batch item failures activado"
  else
    warn "El trigger sigue en estado '$state'. Revísalo en la consola de Lambda."
  fi
}

# ===========================================================================
# Pruebas y utilidades
# ===========================================================================
phase_probar() {
  log "Pruebas de punta a punta"
  need API_URL
  local pass p res
  for pass in 1 2; do
    info "--- Pasada $pass (la primera calienta las Lambdas) ---"
    for p in /api/users/workers /api/users/all /api/roles /api/servicios /api/categorias \
             /api/products /api/reservas/all; do
      res=$(curl -s -m 90 -o /dev/null -w '%{http_code} (%{time_total}s)' "$API_URL$p" || true)
      info "$p -> $res"
    done
  done

  info "--- Crear una reserva ---"
  local fecha hora code try body="$TMP_DIR/reserva.json"
  fecha=$(date -d '+7 days' +%F)
  for try in 1 2 3 4 5 6; do
    hora=$(printf '%02d:00' $((8 + RANDOM % 10)))
    code=$(curl -s -m 90 -o "$body" -w '%{http_code}' -X POST "$API_URL/api/reservas/crear" \
      -H 'Content-Type: application/json' \
      -d "{\"idUsuario\":$TEST_USER_ID,\"idTrabajador\":$TEST_WORKER_ID,\"idServicio\":$TEST_SERVICE_ID,\"fecha\":\"$fecha\",\"hora\":\"$hora\"}" || true)
    if [ "$code" = "201" ]; then
      info "Reserva creada ($fecha $hora): HTTP 201"
      break
    fi
    info "intento $try: HTTP $code (${hora}) -> $(head -c 200 "$body" 2>/dev/null || true)"
    if [ "$code" != "400" ]; then break; fi
  done

  info "Esperando 20 segundos para leer los logs del consumidor..."
  sleep 20
  awsx logs tail /aws/lambda/mimi-product-consumer --since 10m --filter-pattern ReservaCreated \
    --format short || warn "No se pudieron leer los logs del consumidor."
  info "Si aparece 'Received ReservaCreated event', el mensaje viajó por SQS hasta ProductService."
}

phase_cors() { # https://dominio-amplify [otro-origen...]
  need API_ID
  if [ "$#" -lt 1 ]; then
    die "Uso: ./desplegar.sh cors https://prod.XXXX.amplifyapp.com [otro-origen...]"
  fi
  local origins=() o
  for o in "$@"; do
    origins+=("${o%/}")
  done
  origins+=("$LOCAL_ORIGIN")
  log "CORS del API: ${origins[*]}"
  awsx apigatewayv2 update-api --api-id "$API_ID" --cors-configuration "$(cors_json "${origins[@]}")" >/dev/null
  info "CORS actualizado"
}

phase_resumen() {
  log "Resumen"
  cat >&2 <<EOF
    API Gateway ........ ${API_URL:-?}
    Endpoint de RDS .... ${DB_HOST:-?}
    Cola principal ..... ${QUEUE_URL:-?}
    Imágenes (base) .... ${IMAGES_BASE_URL:-?}

    Pasos manuales que quedan (Amplify):
      1. En Amplify, variables de entorno ANTES del build:
           VITE_API_BASE_URL     = ${API_URL:-?}
           VITE_IMAGES_BASE_URL  = ${IMAGES_BASE_URL:-?}
      2. Regla de reescritura del router (200 Rewrite hacia /index.html).
      3. Con el dominio que te dé Amplify:
           ./desplegar.sh cors https://prod.XXXX.amplifyapp.com
      4. Probar todo:  ./desplegar.sh probar
      5. Al terminar:  ./destruir.sh nat   (el NAT Gateway cobra por hora)
EOF
}

phase_estado() {
  log "Estado guardado ($STATE_FILE)"
  cat "$STATE_FILE" >&2
}

phase_all() {
  phase_sg
  phase_apigw
  phase_rds_create
  phase_nat_create
  phase_s3
  phase_sqs
  phase_rds_wait
  phase_nat_finish
  phase_lambdas_api
  phase_lambdas_auth_reserva
  phase_consumer
  phase_resumen
}

usage() {
  cat <<EOF
Uso: ./desplegar.sh <fase> [argumentos]

  all                Ejecuta todas las fases en el orden correcto (1 a 1,5 horas)
  sg                 Fase 1: security groups
  rds                Fase 2: crea RDS y espera a que esté disponible
  nat                Fase 3: NAT Gateway, subredes privadas y rutas
  s3                 Fase 4: buckets, jars e imágenes
  sqs                Fase 5: cola principal y DLQ
  apigw              Fase 7: API Gateway (se crea antes que las Lambdas)
  lambdas            Fases 6 y 8: User, Servicio, Product, Auth y Reserva
  consumer           Fase 9: Lambda consumidora de SQS y su trigger
  probar             Calienta los servicios, crea una reserva y lee los logs del consumidor
  cors <origen...>   Actualiza el CORS del API con el dominio de Amplify
  resumen            Muestra las URLs y los pasos manuales que quedan
  estado             Muestra los valores guardados (.deploy-state)
  limpiar-estado     Borra los valores guardados (úsalo tras reiniciar el laboratorio)

Variables útiles: DB_PASSWORD (si no, se pide por teclado), DEPLOY_CONFIG (otro deploy.env).
EOF
}

main() {
  local cmd="${1:-ayuda}"
  if [ "$#" -gt 0 ]; then shift; fi
  case "$cmd" in
    ayuda|-h|--help|help) usage; return 0 ;;
    limpiar-estado) : > "$STATE_FILE"; info "Estado borrado."; return 0 ;;
    estado) phase_estado; return 0 ;;
  esac

  preflight
  case "$cmd" in
    all) phase_all ;;
    sg) phase_sg ;;
    rds) phase_rds_create; phase_rds_wait ;;
    nat) phase_nat_create; phase_nat_finish ;;
    s3) phase_s3 ;;
    sqs) phase_sqs ;;
    apigw) phase_apigw ;;
    lambdas) phase_lambdas ;;
    consumer) phase_consumer ;;
    probar) phase_probar ;;
    cors) phase_cors "$@" ;;
    resumen) phase_resumen ;;
    *) usage; die "Fase desconocida: $cmd" ;;
  esac
}

main "$@"
