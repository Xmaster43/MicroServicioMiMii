#!/usr/bin/env bash
# Crea las colas SQS (principal FIFO + DLQ) en LocalStack para MicroServicioMiMii.
#
# Uso:        ./scripts/sqs-local.sh
# Requisitos: AWS CLI instalado y LocalStack corriendo
#             (docker compose up -d localstack)

set -euo pipefail

ENDPOINT="${LOCALSTACK_ENDPOINT:-http://localhost:4566}"
REGION="sa-east-1"
AWS_PROFILE_NAME="localstack"
MAIN_QUEUE="reserva-to-product.fifo"
DLQ_QUEUE="reserva-to-product-dlq.fifo"
MAX_RECEIVES=3
VISIBILITY_TIMEOUT=300

awsl() {
  aws --endpoint-url "$ENDPOINT" --profile "$AWS_PROFILE_NAME" --region "$REGION" "$@"
}

if ! command -v aws >/dev/null 2>&1; then
  echo "ERROR: no se encontro el AWS CLI. Instalalo e intenta de nuevo." >&2
  exit 1
fi

# 1. Perfil de prueba (no toca tu perfil 'default')
echo "==> Configurando el perfil '$AWS_PROFILE_NAME' con credenciales de prueba"
aws configure set aws_access_key_id test --profile "$AWS_PROFILE_NAME"
aws configure set aws_secret_access_key test --profile "$AWS_PROFILE_NAME"
aws configure set region "$REGION" --profile "$AWS_PROFILE_NAME"
aws configure set output json --profile "$AWS_PROFILE_NAME"

# 2. Esperar a LocalStack
echo "==> Comprobando LocalStack en $ENDPOINT"
for i in $(seq 1 30); do
  if curl -fs "$ENDPOINT/_localstack/health" >/dev/null 2>&1; then
    break
  fi
  if [ "$i" -eq 30 ]; then
    echo "ERROR: LocalStack no responde. Levantalo con: docker compose up -d localstack" >&2
    exit 1
  fi
  sleep 1
done

# 3. DLQ
echo "==> Creando la DLQ: $DLQ_QUEUE"
DLQ_URL=$(awsl sqs create-queue \
  --queue-name "$DLQ_QUEUE" \
  --attributes FifoQueue=true \
  --query QueueUrl --output text)

DLQ_ARN=$(awsl sqs get-queue-attributes \
  --queue-url "$DLQ_URL" \
  --attribute-names QueueArn \
  --query Attributes.QueueArn --output text)

# 4. Cola principal (los atributos van en un archivo temporal para evitar
#    problemas de comillas en el JSON del RedrivePolicy)
echo "==> Creando la cola principal: $MAIN_QUEUE"
ATTR_FILE=$(mktemp)
trap 'rm -f "$ATTR_FILE"' EXIT

cat > "$ATTR_FILE" <<EOF
{
  "FifoQueue": "true",
  "ContentBasedDeduplication": "true",
  "VisibilityTimeout": "$VISIBILITY_TIMEOUT",
  "RedrivePolicy": "{\"deadLetterTargetArn\":\"$DLQ_ARN\",\"maxReceiveCount\":\"$MAX_RECEIVES\"}"
}
EOF

MAIN_URL=$(awsl sqs create-queue \
  --queue-name "$MAIN_QUEUE" \
  --attributes "file://$ATTR_FILE" \
  --query QueueUrl --output text)

# 5. Verificacion
echo "==> Verificando la cola principal"
awsl sqs get-queue-attributes \
  --queue-url "$MAIN_URL" \
  --attribute-names RedrivePolicy VisibilityTimeout ContentBasedDeduplication FifoQueue

echo
echo "Listo. Colas creadas en LocalStack:"
echo "  Principal: $MAIN_URL"
echo "  DLQ:       $DLQ_URL"
echo
echo "Para ejecutar los microservicios contra estas colas, en cada terminal:"
echo "  bash/zsh:  export AWS_PROFILE=$AWS_PROFILE_NAME"
echo "  fish:      set -x AWS_PROFILE $AWS_PROFILE_NAME"
echo "  y, con el MySQL del docker-compose:  DB_PASSWORD=root"
