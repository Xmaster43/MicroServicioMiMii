# Crea las colas SQS (principal FIFO + DLQ) en LocalStack para MicroServicioMiMii.
#
# Uso:        powershell -ExecutionPolicy Bypass -File .\scripts\sqs-local.ps1
# Requisitos: AWS CLI instalado y LocalStack corriendo
#             (docker compose up -d localstack)
#
# Nota: mantener este archivo solo con caracteres ASCII (sin tildes) para que
# Windows PowerShell 5.1 lo lea bien.

$ErrorActionPreference = "Stop"

$Endpoint = if ($env:LOCALSTACK_ENDPOINT) { $env:LOCALSTACK_ENDPOINT } else { "http://localhost:4566" }
$Region = "sa-east-1"
$AwsProfile = "localstack"
$MainQueue = "reserva-to-product.fifo"
$DlqQueue = "reserva-to-product-dlq.fifo"
$MaxReceives = 3
$VisibilityTimeout = 300

function Invoke-AwsLocal {
    $result = & aws --endpoint-url $Endpoint --profile $AwsProfile --region $Region @args
    if ($LASTEXITCODE -ne 0) {
        throw "Fallo el comando: aws $args"
    }
    return $result
}

if (-not (Get-Command aws -ErrorAction SilentlyContinue)) {
    Write-Error "No se encontro el AWS CLI. Instalalo e intenta de nuevo."
    exit 1
}

# 1. Perfil de prueba (no toca tu perfil 'default')
Write-Host "==> Configurando el perfil '$AwsProfile' con credenciales de prueba"
& aws configure set aws_access_key_id test --profile $AwsProfile
& aws configure set aws_secret_access_key test --profile $AwsProfile
& aws configure set region $Region --profile $AwsProfile
& aws configure set output json --profile $AwsProfile

# 2. Esperar a LocalStack
Write-Host "==> Comprobando LocalStack en $Endpoint"
$ready = $false
for ($i = 1; $i -le 30; $i++) {
    try {
        Invoke-WebRequest -Uri "$Endpoint/_localstack/health" -UseBasicParsing -TimeoutSec 2 | Out-Null
        $ready = $true
        break
    } catch {
        Start-Sleep -Seconds 1
    }
}
if (-not $ready) {
    Write-Error "LocalStack no responde. Levantalo con: docker compose up -d localstack"
    exit 1
}

# 3. DLQ
Write-Host "==> Creando la DLQ: $DlqQueue"
$DlqUrl = Invoke-AwsLocal sqs create-queue `
    --queue-name $DlqQueue `
    --attributes FifoQueue=true `
    --query QueueUrl --output text

$DlqArn = Invoke-AwsLocal sqs get-queue-attributes `
    --queue-url $DlqUrl `
    --attribute-names QueueArn `
    --query Attributes.QueueArn --output text

# 4. Cola principal (los atributos van en un archivo temporal para evitar
#    problemas de comillas en el JSON del RedrivePolicy)
Write-Host "==> Creando la cola principal: $MainQueue"
$json = @"
{
  "FifoQueue": "true",
  "ContentBasedDeduplication": "true",
  "VisibilityTimeout": "$VisibilityTimeout",
  "RedrivePolicy": "{\"deadLetterTargetArn\":\"$DlqArn\",\"maxReceiveCount\":\"$MaxReceives\"}"
}
"@

$attrFile = [System.IO.Path]::GetTempFileName()
try {
    # WriteAllText escribe UTF-8 sin BOM, que es lo que espera el AWS CLI
    [System.IO.File]::WriteAllText($attrFile, $json)

    $MainUrl = Invoke-AwsLocal sqs create-queue `
        --queue-name $MainQueue `
        --attributes "file://$attrFile" `
        --query QueueUrl --output text
}
finally {
    Remove-Item $attrFile -ErrorAction SilentlyContinue
}

# 5. Verificacion
Write-Host "==> Verificando la cola principal"
Invoke-AwsLocal sqs get-queue-attributes `
    --queue-url $MainUrl `
    --attribute-names RedrivePolicy VisibilityTimeout ContentBasedDeduplication FifoQueue

Write-Host ""
Write-Host "Listo. Colas creadas en LocalStack:"
Write-Host "  Principal: $MainUrl"
Write-Host "  DLQ:       $DlqUrl"
Write-Host ""
Write-Host "Para ejecutar los microservicios contra estas colas, en cada terminal:"
Write-Host "  `$env:AWS_PROFILE = `"$AwsProfile`""
Write-Host "  y, con el MySQL del docker-compose:  `$env:DB_PASSWORD = `"root`""
