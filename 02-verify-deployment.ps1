[CmdletBinding()]
param(
    [string]$Profile = "developwithshiven",
    [string]$Region = "us-east-1"
)

$ErrorActionPreference = "Stop"

# ============================================================
# CONFIGURATION
# ============================================================

$Account = "557075685313"
$Cluster = "fastapi-prod-cluster"
$Service = "fastapi-prod-api-service"
$AlbName = "fastapi-prod-alb"
$TargetGroupArn = "arn:aws:elasticloadbalancing:us-east-1:557075685313:targetgroup/fastapi-prod-api-tg/ad7f3e4f293e5428"

$ExpectedContainer = "fastapi-api"
$ExpectedServiceName = "fastapi-api"

$Aws = (Get-Command aws -ErrorAction Stop).Source

# ============================================================
# HELPERS
# ============================================================

function AwsJson([string[]]$ArgsList) {

    $result = & $Aws @ArgsList

    if ($LASTEXITCODE -ne 0) {
        throw "AWS CLI failed: aws $($ArgsList -join ' ')"
    }

    return (($result -join "`n") | ConvertFrom-Json)
}

function Assert-Condition(
    [bool]$Condition,
    [string]$Message
) {
    if (-not $Condition) {
        throw $Message
    }
}

function Write-Pass([string]$Message) {
    Write-Host "[PASS] $Message" -ForegroundColor Green
}

# ============================================================
# START
# ============================================================

Write-Host "`n============================================" -ForegroundColor Cyan
Write-Host "       FastAPI ECS Deployment Verification" -ForegroundColor Cyan
Write-Host "============================================" -ForegroundColor Cyan

# ============================================================
# 1. AWS ACCOUNT
# ============================================================

Write-Host "`n[1/7] Checking AWS identity..." -ForegroundColor Cyan

$identity = AwsJson @(
    "sts", "get-caller-identity",
    "--profile", $Profile,
    "--region", $Region,
    "--output", "json"
)

Assert-Condition (
    $identity.Account -eq $Account
) "Unexpected AWS account. Expected $Account, received $($identity.Account)."

Write-Pass "AWS account verified: $Account"

# ============================================================
# 2. ECS CLUSTER
# ============================================================

Write-Host "`n[2/7] Checking ECS cluster..." -ForegroundColor Cyan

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

# ============================================================
# 3. ECS SERVICE
# ============================================================

Write-Host "`n[3/7] Checking ECS service..." -ForegroundColor Cyan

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
) "ECS service not found."

Assert-Condition (
    $serviceResult.failures.Count -eq 0
) "ECS returned service lookup failures."

$svc = $serviceResult.services[0]

Write-Host (
    "ECS: $($svc.status) | Desired=$($svc.desiredCount) Running=$($svc.runningCount) Pending=$($svc.pendingCount)"
)

Assert-Condition (
    $svc.status -eq "ACTIVE" -and
    $svc.desiredCount -ge 1 -and
    $svc.runningCount -eq $svc.desiredCount -and
    $svc.pendingCount -eq 0
) "ECS service is not running at its desired count."

$primaryDeployment = @(
    $svc.deployments |
    Where-Object { $_.status -eq "PRIMARY" }
)

Assert-Condition (
    $primaryDeployment.Count -eq 1 -and
    $primaryDeployment[0].rolloutState -eq "COMPLETED"
) "Primary ECS deployment has not completed."

Write-Pass "ECS service is stable."

# ============================================================
# 4. RUNNING TASKS AND CONTAINERS
# ============================================================

Write-Host "`n[4/7] Checking running tasks and containers..." -ForegroundColor Cyan

$taskList = AwsJson @(
    "ecs", "list-tasks",
    "--cluster", $Cluster,
    "--service-name", $Service,
    "--desired-status", "RUNNING",
    "--profile", $Profile,
    "--region", $Region,
    "--output", "json"
)

Assert-Condition (
    $taskList.taskArns.Count -eq $svc.runningCount
) "Running task count does not match ECS service running count."

$taskResult = AwsJson @(
    "ecs", "describe-tasks",
    "--cluster", $Cluster,
    "--tasks", $taskList.taskArns,
    "--profile", $Profile,
    "--region", $Region,
    "--output", "json"
)

Assert-Condition (
    $taskResult.failures.Count -eq 0
) "ECS returned task lookup failures."

foreach ($task in $taskResult.tasks) {

    Write-Host (
        "Task: $($task.lastStatus) | Health=$($task.healthStatus) | Platform=$($task.platformVersion)"
    )

    Assert-Condition (
        $task.lastStatus -eq "RUNNING"
    ) "An ECS task is not RUNNING."

    Assert-Condition (
        $task.healthStatus -eq "HEALTHY"
    ) "An ECS task is not HEALTHY."

    $container = @(
        $task.containers |
        Where-Object { $_.name -eq $ExpectedContainer }
    )

    Assert-Condition (
        $container.Count -eq 1
    ) "Expected container $ExpectedContainer not found."

    Assert-Condition (
        $container[0].lastStatus -eq "RUNNING" -and
        $container[0].healthStatus -eq "HEALTHY"
    ) "Application container is not healthy."

    Write-Pass "Container $ExpectedContainer is RUNNING and HEALTHY."
}

# ============================================================
# 5. ALB TARGET HEALTH
# ============================================================

Write-Host "`n[5/7] Checking ALB target health..." -ForegroundColor Cyan

$targetResult = AwsJson @(
    "elbv2", "describe-target-health",
    "--target-group-arn", $TargetGroupArn,
    "--profile", $Profile,
    "--region", $Region,
    "--output", "json"
)

$healthyTargets = @(
    $targetResult.TargetHealthDescriptions |
    Where-Object {
        $_.TargetHealth.State -eq "healthy"
    }
)

Assert-Condition (
    $healthyTargets.Count -ge 1
) "No healthy ALB targets found."

Write-Host "Healthy ALB targets: $($healthyTargets.Count)"

Write-Pass "ALB target health verified."

# ============================================================
# 6. ALB STATE
# ============================================================

Write-Host "`n[6/7] Checking Application Load Balancer..." -ForegroundColor Cyan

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
) "Application Load Balancer is not active."

$base = "http://$($albResult.LoadBalancers[0].DNSName)"

Write-Pass "Application Load Balancer is active."

# ============================================================
# 7. APPLICATION ENDPOINTS
# ============================================================

Write-Host "`n[7/7] Testing application endpoints..." -ForegroundColor Cyan

Write-Host "Testing $base/health"

$healthResponse = Invoke-RestMethod `
    -Uri "$base/health" `
    -TimeoutSec 20

Assert-Condition (
    $healthResponse.status -eq "healthy"
) "Health endpoint returned an unexpected response."

Write-Host ($healthResponse | ConvertTo-Json -Depth 5)

Write-Pass "/health endpoint."

Write-Host "`nTesting $base/api/v1/status"

$statusResponse = Invoke-RestMethod `
    -Uri "$base/api/v1/status" `
    -TimeoutSec 20

Assert-Condition (
    $statusResponse.service -eq $ExpectedServiceName -and
    $statusResponse.status -eq "operational"
) "Application status endpoint returned an unexpected response."

Write-Host ($statusResponse | ConvertTo-Json -Depth 5)

Write-Pass "/api/v1/status endpoint."

# ============================================================
# COMPLETED
# ============================================================

Write-Host "`n============================================" -ForegroundColor Green
Write-Host "       ALL DEPLOYMENT CHECKS PASSED" -ForegroundColor Green
Write-Host "============================================" -ForegroundColor Green

Write-Host "Application URL: $base"
Write-Host "ECS tasks:       $($svc.runningCount)"
Write-Host "Healthy targets: $($healthyTargets.Count)"
Write-Host "Application:     $($statusResponse.status)"