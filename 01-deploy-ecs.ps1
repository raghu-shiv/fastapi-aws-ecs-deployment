[CmdletBinding()]
param(
    [string]$Profile = "developwithshiven",
    [string]$Region = "us-east-1",
    [string]$TaskDefinitionFile = ".\ecs-task-definition.json",
    [string]$ServiceConfigFile = ".\ecs-service.json",
    [switch]$SkipTaskDefinitionRegistration,
    [ValidateRange(60, 1800)]
    [int]$HealthTimeoutSeconds = 600
)

$ErrorActionPreference = "Stop"

# ============================================================
# CONFIGURATION
# ============================================================

$Account = "557075685313"
$Cluster = "fastapi-prod-cluster"
$Service = "fastapi-prod-api-service"
$TaskFamily = "fastapi-prod-api-task"
$Repository = "fastapi-prod-api"
$AlbName = "fastapi-prod-alb"

$TargetGroupArn = "arn:aws:elasticloadbalancing:us-east-1:557075685313:targetgroup/fastapi-prod-api-tg/ad7f3e4f293e5428"

$ExpectedContainer = "fastapi-api"
$ExpectedPort = 8000

$Aws = (Get-Command aws -ErrorAction Stop).Source

# ============================================================
# AWS HELPERS
# ============================================================

function AwsText([string[]]$ArgsList) {

    $result = & $Aws @ArgsList

    if ($LASTEXITCODE -ne 0) {
        throw "AWS CLI failed: aws $($ArgsList -join ' ')"
    }

    return ($result -join "`n")
}

function AwsJson([string[]]$ArgsList) {

    $result = AwsText $ArgsList

    if ([string]::IsNullOrWhiteSpace($result)) {
        return $null
    }

    return ($result | ConvertFrom-Json)
}

function Write-Pass([string]$Message) {
    Write-Host "[PASS] $Message" -ForegroundColor Green
}

function Assert-Condition(
    [bool]$Condition,
    [string]$Message
) {
    if (-not $Condition) {
        throw $Message
    }
}

# ============================================================
# START
# ============================================================

Write-Host "`n============================================" -ForegroundColor Cyan
Write-Host "       FastAPI ECS Deployment" -ForegroundColor Cyan
Write-Host "============================================" -ForegroundColor Cyan

# ============================================================
# 1. AWS ACCOUNT VALIDATION
# ============================================================

Write-Host "`n[1/7] Validating AWS identity..." -ForegroundColor Cyan

$identity = AwsJson @(
    "sts", "get-caller-identity",
    "--profile", $Profile,
    "--region", $Region,
    "--output", "json"
)

Assert-Condition (
    $identity.Account -eq $Account
) "Unexpected AWS account. Expected $Account, received $($identity.Account)."

Write-Pass "AWS account: $Account"

# ============================================================
# 2. LOCAL CONFIGURATION VALIDATION
# ============================================================

Write-Host "`n[2/7] Validating local configuration..." -ForegroundColor Cyan

foreach ($file in @($TaskDefinitionFile, $ServiceConfigFile)) {

    Assert-Condition (
        Test-Path -LiteralPath $file -PathType Leaf
    ) "Required configuration file not found: $file"
}

$task = Get-Content -LiteralPath $TaskDefinitionFile -Raw |
    ConvertFrom-Json

$serviceConfig = Get-Content -LiteralPath $ServiceConfigFile -Raw |
    ConvertFrom-Json

Assert-Condition (
    $task.family -eq $TaskFamily
) "Unexpected task definition family."

Assert-Condition (
    $task.networkMode -eq "awsvpc"
) "Task definition must use awsvpc networking."

Assert-Condition (
    $task.requiresCompatibilities -contains "FARGATE"
) "Task definition must support FARGATE."

Assert-Condition (
    $task.containerDefinitions.Count -eq 1
) "Expected exactly one container definition."

$container = $task.containerDefinitions[0]

Assert-Condition (
    $container.name -eq $ExpectedContainer
) "Unexpected container name."

Assert-Condition (
    $container.portMappings[0].containerPort -eq $ExpectedPort
) "Unexpected container port."

Assert-Condition (
    $serviceConfig.cluster -eq $Cluster -and
    $serviceConfig.serviceName -eq $Service
) "Service configuration does not match the expected cluster and service."

Assert-Condition (
    $serviceConfig.networkConfiguration.awsvpcConfiguration.assignPublicIp -eq "DISABLED"
) "ECS tasks must not receive public IP addresses."

Assert-Condition (
    $serviceConfig.desiredCount -ge 1
) "Desired ECS task count must be at least one."

# Validate the configured image URI.

$imagePattern = "^$([regex]::Escape($Account)).dkr.ecr.$([regex]::Escape($Region)).amazonaws.com/$([regex]::Escape($Repository)):([^:]+)$"

$imageMatch = [regex]::Match(
    $container.image,
    $imagePattern
)

Assert-Condition (
    $imageMatch.Success
) "Container image must reference the expected ECR repository and region."

$imageTag = $imageMatch.Groups[1].Value

Assert-Condition (
    -not [string]::IsNullOrWhiteSpace($imageTag)
) "Container image tag is missing."

Write-Pass "Task definition and service configuration validated."
Write-Host "Image tag: $imageTag"

# ============================================================
# 3. AWS RESOURCE PREFLIGHT
# ============================================================

Write-Host "`n[3/7] Checking prerequisite AWS resources..." -ForegroundColor Cyan

# ECS cluster

$clusterResult = AwsJson @(
    "ecs", "describe-clusters",
    "--clusters", $Cluster,
    "--profile", $Profile,
    "--region", $Region,
    "--output", "json"
)

Assert-Condition (
    $clusterResult.clusters.Count -eq 1 -and
    $clusterResult.clusters[0].status -eq "ACTIVE"
) "ECS cluster is missing or not ACTIVE."

Write-Pass "ECS cluster is ACTIVE."

# ECR repository

$repositoryResult = AwsJson @(
    "ecr", "describe-repositories",
    "--repository-names", $Repository,
    "--profile", $Profile,
    "--region", $Region,
    "--output", "json"
)

Assert-Condition (
    $repositoryResult.repositories.Count -eq 1
) "ECR repository not found."

# Exact image tag

$imageResult = AwsJson @(
    "ecr", "describe-images",
    "--repository-name", $Repository,
    "--image-ids", "imageTag=$imageTag",
    "--profile", $Profile,
    "--region", $Region,
    "--output", "json"
)

Assert-Condition (
    $imageResult.imageDetails.Count -ge 1
) "The configured image tag does not exist in ECR."

Write-Pass "ECR repository and image tag verified."

# ALB target group

$targetResult = AwsJson @(
    "elbv2", "describe-target-groups",
    "--target-group-arns", $TargetGroupArn,
    "--profile", $Profile,
    "--region", $Region,
    "--output", "json"
)

Assert-Condition (
    $targetResult.TargetGroups.Count -eq 1
) "ALB target group not found."

Assert-Condition (
    $targetResult.TargetGroups[0].TargetType -eq "ip" -and
    $targetResult.TargetGroups[0].Port -eq $ExpectedPort
) "ALB target group configuration is incorrect."

Write-Pass "ALB target group verified."

# CloudWatch log group

$logResult = AwsJson @(
    "logs", "describe-log-groups",
    "--log-group-name-prefix", "/ecs/fastapi-prod-api",
    "--profile", $Profile,
    "--region", $Region,
    "--output", "json"
)

$matchingLogs = @(
    $logResult.logGroups |
    Where-Object { $_.logGroupName -eq "/ecs/fastapi-prod-api" }
)

Assert-Condition (
    $matchingLogs.Count -eq 1
) "CloudWatch log group not found."

Write-Pass "CloudWatch log group verified."

# ALB

$albResult = AwsJson @(
    "elbv2", "describe-load-balancers",
    "--names", $AlbName,
    "--profile", $Profile,
    "--region", $Region,
    "--output", "json"
)

Assert-Condition (
    $albResult.LoadBalancers.Count -eq 1 -and
    $albResult.LoadBalancers[0].State.Code -eq "active"
) "Application Load Balancer is missing or not active."

Write-Pass "Application Load Balancer is active."

# ============================================================
# 4. REGISTER TASK DEFINITION
# ============================================================

Write-Host "`n[4/7] Registering task definition..." -ForegroundColor Cyan

if ($SkipTaskDefinitionRegistration) {

    $taskResult = AwsJson @(
        "ecs", "describe-task-definition",
        "--task-definition", $TaskFamily,
        "--profile", $Profile,
        "--region", $Region,
        "--output", "json"
    )

    Assert-Condition (
        $taskResult.taskDefinition.status -eq "ACTIVE"
    ) "Existing task definition is not ACTIVE."

    Assert-Condition (
        $taskResult.taskDefinition.containerDefinitions[0].image -eq $container.image
    ) "Existing task definition image does not match the local configuration."

    $taskArn = $taskResult.taskDefinition.taskDefinitionArn
}
else {

    $taskPath = (Resolve-Path -LiteralPath $TaskDefinitionFile).Path

    $taskArn = (
        AwsText @(
            "ecs", "register-task-definition",
            "--cli-input-json", "file://$taskPath",
            "--profile", $Profile,
            "--region", $Region,
            "--query", "taskDefinition.taskDefinitionArn",
            "--output", "text"
        )
    ).Trim()
}

Assert-Condition (
    $taskArn -match "^arn:aws:ecs:$([regex]::Escape($Region)):${Account}:task-definition/${TaskFamily}:\d+$"
) "Unexpected task definition ARN: $taskArn"

Write-Pass "Task definition registered or verified."
Write-Host "Task definition: $taskArn"

# ============================================================
# 5. CREATE OR UPDATE ECS SERVICE
# ============================================================

Write-Host "`n[5/7] Creating or updating ECS service..." -ForegroundColor Cyan

$existing = AwsJson @(
    "ecs", "describe-services",
    "--cluster", $Cluster,
    "--services", $Service,
    "--profile", $Profile,
    "--region", $Region,
    "--output", "json"
)

if ($existing.services.Count -gt 0) {

    $existingService = $existing.services[0]

    Assert-Condition (
        $existingService.status -eq "ACTIVE"
    ) "An existing service was found but is not ACTIVE. Inspect it before proceeding."

    $null = AwsJson @(
        "ecs", "update-service",
        "--cluster", $Cluster,
        "--service", $Service,
        "--task-definition", $taskArn,
        "--force-new-deployment",
        "--profile", $Profile,
        "--region", $Region,
        "--output", "json"
    )

    Write-Pass "Existing ECS service updated."
}
else {

    $serviceConfig.taskDefinition = $taskArn

    $temp = Join-Path (
        [IO.Path]::GetTempPath()
    ) (
        "ecs-service-" + [guid]::NewGuid().ToString("N") + ".json"
    )

    try {

        [IO.File]::WriteAllText(
            $temp,
            ($serviceConfig | ConvertTo-Json -Depth 20),
            [Text.UTF8Encoding]::new($false)
        )

        $null = AwsJson @(
            "ecs", "create-service",
            "--cli-input-json", "file://$temp",
            "--profile", $Profile,
            "--region", $Region,
            "--output", "json"
        )

        Write-Pass "ECS service created."

    }
    finally {

        if (Test-Path $temp) {
            Remove-Item $temp -Force
        }
    }
}

# ============================================================
# 6. WAIT FOR ECS AND ALB HEALTH
# ============================================================

Write-Host "`n[6/7] Waiting for ECS service stability..." -ForegroundColor Cyan

$null = AwsText @(
    "ecs", "wait", "services-stable",
    "--cluster", $Cluster,
    "--services", $Service,
    "--profile", $Profile,
    "--region", $Region
)

$serviceResult = AwsJson @(
    "ecs", "describe-services",
    "--cluster", $Cluster,
    "--services", $Service,
    "--profile", $Profile,
    "--region", $Region,
    "--output", "json"
)

Assert-Condition (
    $serviceResult.services.Count -eq 1
) "ECS service could not be retrieved."

$svc = $serviceResult.services[0]

Assert-Condition (
    $svc.status -eq "ACTIVE" -and
    $svc.runningCount -eq $svc.desiredCount -and
    $svc.runningCount -ge 1
) "ECS service is not running at its desired count."

$primaryDeployment = @(
    $svc.deployments |
    Where-Object { $_.status -eq "PRIMARY" }
)

Assert-Condition (
    $primaryDeployment.Count -eq 1 -and
    $primaryDeployment[0].rolloutState -eq "COMPLETED"
) "Primary ECS deployment has not completed successfully."

Write-Pass "ECS service is stable."

# Wait for healthy ALB target.

Write-Host "Waiting for a healthy ALB target..."

$deadline = (Get-Date).AddSeconds($HealthTimeoutSeconds)
$healthy = $false

while ((Get-Date) -lt $deadline) {

    $targetHealth = AwsJson @(
        "elbv2", "describe-target-health",
        "--target-group-arn", $TargetGroupArn,
        "--profile", $Profile,
        "--region", $Region,
        "--output", "json"
    )

    $healthyTargets = @(
        $targetHealth.TargetHealthDescriptions |
        Where-Object {
            $_.TargetHealth.State -eq "healthy"
        }
    )

    if ($healthyTargets.Count -ge 1) {
        $healthy = $true
        break
    }

    Start-Sleep -Seconds 10
}

Assert-Condition (
    $healthy
) "No healthy ALB target within $HealthTimeoutSeconds seconds."

Write-Pass "ALB target is healthy."

# ============================================================
# 7. APPLICATION ENDPOINT VALIDATION
# ============================================================

Write-Host "`n[7/7] Testing application endpoints..." -ForegroundColor Cyan

$alb = AwsJson @(
    "elbv2", "describe-load-balancers",
    "--names", $AlbName,
    "--profile", $Profile,
    "--region", $Region,
    "--output", "json"
)

$base = "http://$($alb.LoadBalancers[0].DNSName)"

$healthResponse = Invoke-RestMethod `
    -Uri "$base/health" `
    -TimeoutSec 20

Assert-Condition (
    $healthResponse.status -eq "healthy"
) "Application health endpoint returned an unexpected response."

Write-Pass "/health endpoint."

$statusResponse = Invoke-RestMethod `
    -Uri "$base/api/v1/status" `
    -TimeoutSec 20

Assert-Condition (
    $statusResponse.status -eq "operational" -and
    $statusResponse.service -eq "fastapi-api"
) "Application status endpoint returned an unexpected response."

Write-Pass "/api/v1/status endpoint."

# ============================================================
# COMPLETED
# ============================================================

Write-Host "`n============================================" -ForegroundColor Green
Write-Host "       DEPLOYMENT SUCCESSFUL" -ForegroundColor Green
Write-Host "============================================" -ForegroundColor Green

Write-Host "Application URL: $base"
Write-Host "Health:          $($healthResponse.status)"
Write-Host "Application:     $($statusResponse.status)"
Write-Host "Task definition: $taskArn"
Write-Host "Running tasks:   $($svc.runningCount)"
Write-Host "Healthy targets: $($healthyTargets.Count)"