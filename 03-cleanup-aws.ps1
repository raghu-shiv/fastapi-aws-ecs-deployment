[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [string]$Profile = 'developwithshiven',
    [ValidateSet('us-east-1')][string]$Region = 'us-east-1',
    [switch]$Execute,
    [string]$ConfirmCleanup,
    [switch]$DeleteSecret
)

# FastAPI ECS tutorial cleanup. Windows PowerShell 5.1 compatible.
# Default mode is read-only. This script never deletes ALB-managed EIPs,
# the GitHub OIDC provider, task-definition revisions, or the ECS service-linked role.
$ErrorActionPreference = 'Stop'
$Account = '557075685313'
$Vpc = 'vpc-068b50f5344a21e3e'
$ProjectTag = 'FastAPI-AWS-ECS'
$EnvironmentTag = 'Tutorial'
$ManagedByTag = 'Manual'
$Cluster = 'fastapi-prod-cluster'
$Service = 'fastapi-prod-api-service'
$AlbName = 'fastapi-prod-alb'
$TgArn = 'arn:aws:elasticloadbalancing:us-east-1:557075685313:targetgroup/fastapi-prod-api-tg/ad7f3e4f293e5428'
$Nat = 'nat-08546395b56ebcef9'
$NatEip = 'eipalloc-094acf2aa3c996c16'
$PrivateRt = 'rtb-05faa67b786c3a559'
$PublicRt = 'rtb-0dac92422e8b31f7b'
$MainRt = 'rtb-03cfec094750a1c6a'
$Igw = 'igw-0f44ba76be3e568c9'
$Subnets = @('subnet-0b13ff7d8edb3e60c','subnet-0e080722bd4f05a1f','subnet-0307970877171c114','subnet-0ca241a6dd606d7d9')
$AlbSg = 'sg-0381f6bbd6790ca24'
$EcsSg = 'sg-0eab39cc6286eb80d'
$Sgs = @($AlbSg,$EcsSg)
$Repository = 'fastapi-prod-api'
$LogGroup = '/ecs/fastapi-prod-api'
$Secret = 'arn:aws:secretsmanager:us-east-1:557075685313:secret:fastapi-prod/app-CsMhoN'
$ExecutionRole = 'fastapi-prod-execution-role'
$TaskRole = 'fastapi-prod-task-role'
$GitHubRole = 'fastapi-prod-github-deploy-role'
$GitHubPolicy = 'arn:aws:iam::557075685313:policy/fastapi-prod-github-deploy-policy'
$Aws = (Get-Command aws -ErrorAction Stop).Source

function Invoke-Aws {
    param([Parameter(Mandatory)][string[]]$Arguments)
    $argsToRun = @($Arguments)
    if ($argsToRun -notcontains '--profile') { $argsToRun += @('--profile',$Profile) }
    if ($argsToRun -notcontains '--region') { $argsToRun += @('--region',$Region) }
    $oldEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = & $Aws @argsToRun 2>&1
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $oldEap }
    if ($code -ne 0) {
        $detail = ($output | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine
        throw "AWS CLI exit code $code`naws $($argsToRun -join ' ')`n$detail"
    }
    return (($output | Out-String).Trim())
}
function Get-AwsJson {
    param([Parameter(Mandatory)][string[]]$Arguments)
    $raw = Invoke-Aws -Arguments ($Arguments + @('--output','json'))
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    return ($raw | ConvertFrom-Json)
}
function Test-AwsNotFound {
    param([string]$Message)
    return ($Message -match '(?i)notfound|not found|does not exist|no such entity|invalidallocationid\.notfound|invalidgroup\.notfound|invalidsubnet\.id\.notfound|invalidvpc\.id\.notfound|invalidroutetable\.id\.notfound|invalidinternetgateway\.id\.notfound|invalidnatgateway\.id\.notfound|loadbalancernotfound|targetgroupnotfound|resourcenotfound')
}
function Get-OptionalAwsJson {
    param([Parameter(Mandatory)][string[]]$Arguments)

    try {
        return Get-AwsJson -Arguments $Arguments
    }
    catch {
        $errorText = $_.ToString()

        if ($errorText -match '(?i)NoSuchEntity|ResourceNotFoundException|NotFound|does not exist|cannot be found') {
            Write-Host "Optional resource already absent: $($Arguments -join ' ')"
            return $null
        }

        throw
    }
}
function Wait-Until {
    param([scriptblock]$Condition,[string]$Description,[int]$TimeoutSeconds = 1800)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        if (& $Condition) { return }
        Start-Sleep -Seconds 10
    } while ((Get-Date) -lt $deadline)
    throw "Timed out waiting for $Description."
}
function Get-TagValue {
    param($Tags,[string]$Key)
    $t = @($Tags | Where-Object { $_.Key -ceq $Key } | Select-Object -First 1)
    if ($t.Count -eq 1) { return [string]$t[0].Value }
    return $null
}
function Assert-ProjectTags {
    param($Tags,[string]$Resource,[switch]$AllowMissingManagedBy)
    $managedBy = Get-TagValue $Tags 'ManagedBy'
    if ((Get-TagValue $Tags 'Project') -cne $ProjectTag -or
        (Get-TagValue $Tags 'Environment') -cne $EnvironmentTag -or
        ((-not $AllowMissingManagedBy) -and $managedBy -cne $ManagedByTag) -or
        ($AllowMissingManagedBy -and $null -ne $managedBy -and $managedBy -cne $ManagedByTag)) {
        throw "Ownership tags missing or unexpected on $Resource; refusing deletion."
    }
}
function Assert-Vpc {
    param($Resource,[string]$Name)
    if ($null -ne $Resource -and $Resource.VpcId -cne $Vpc) { throw "$Name is not in expected VPC $Vpc; refusing cleanup." }
}
function Assert-NoProjectEnis {
    $nis = Get-AwsJson @('ec2','describe-network-interfaces','--filters',"Name=vpc-id,Values=$Vpc")
    $remaining = @($nis.NetworkInterfaces)
    if ($remaining.Count -gt 0) {
        $summary = ($remaining | ForEach-Object { "$($_.NetworkInterfaceId):$($_.InterfaceType):$($_.Status):$($_.Description)" }) -join '; '
        throw "Network interfaces remain in the VPC. No subnet/VPC deletion will be attempted: $summary"
    }
}
function Remove-ProjectRole {
    param([string]$Name,[string[]]$AllowedManaged,[string[]]$AllowedInline)
    $r = Get-OptionalAwsJson @('iam','get-role','--role-name',$Name)
    if ($null -eq $r) { Write-Host "Role already absent: $Name"; return }
    Assert-ProjectTags $r.Role.Tags "IAM role $Name"
    if ($r.Role.PermissionsBoundary) { throw "Role $Name has a permissions boundary; refusing automatic deletion." }
    $attached = Get-AwsJson @('iam','list-attached-role-policies','--role-name',$Name)
    foreach ($p in @($attached.AttachedPolicies)) {
        if ($AllowedManaged -notcontains $p.PolicyArn) { throw "Unexpected managed policy $($p.PolicyArn) on $Name." }
    }
    $inline = Get-AwsJson @('iam','list-role-policies','--role-name',$Name)
    foreach ($p in @($inline.PolicyNames)) {
        if ($AllowedInline -notcontains $p) { throw "Unexpected inline policy '$p' on $Name." }
    }
    $profiles = Get-AwsJson @('iam','list-instance-profiles-for-role','--role-name',$Name)
    if (@($profiles.InstanceProfiles).Count -gt 0) { throw "Instance profile references role $Name; refusing deletion." }
    foreach ($p in @($attached.AttachedPolicies)) { Invoke-Aws @('iam','detach-role-policy','--role-name',$Name,'--policy-arn',$p.PolicyArn) | Out-Null }
    foreach ($p in @($inline.PolicyNames)) { Invoke-Aws @('iam','delete-role-policy','--role-name',$Name,'--policy-name',$p) | Out-Null }
    Invoke-Aws @('iam','delete-role','--role-name',$Name) | Out-Null
}

Write-Host "`nFASTAPI AWS CLEANUP PLAN" -ForegroundColor Yellow
Write-Host "Account: $Account | Region: $Region | Profile: $Profile"
@(
 'Delete the dedicated ECS service and cluster.',
 'Delete the ALB and target group; allow AWS to remove ALB-managed ENIs and EIPs.',
 'Remove the private NAT route, delete the NAT Gateway, then release only its tagged EIP.',
 'Delete the tagged CloudWatch log group and ECR repository.',
 'Delete the three tagged project IAM roles and dedicated customer-managed policy.',
 'Delete the two custom route tables, four subnets, two project security groups, IGW, and VPC.',
 'Preserve the VPC main route table until VPC deletion.',
 'Retain the GitHub OIDC provider and Secrets Manager secret by default.'
) | ForEach-Object { Write-Host " - $_" }
if ($DeleteSecret) { Write-Warning 'Secret deletion selected; a 7-day recovery window will be used.' }
if (-not $Execute) { Write-Host "`nPLAN ONLY - no AWS resources changed." -ForegroundColor Green; Write-Host 'After reviewing, use -Execute and the exact confirmation phrase.'; return }
if ($ConfirmCleanup -cne 'DELETE FASTAPI TUTORIAL RESOURCES') { throw 'Confirmation phrase mismatch. No cleanup actions performed.' }
if (-not $PSCmdlet.ShouldProcess("$Account/$Region",'Delete dedicated FastAPI tutorial resources')) { Write-Host 'Cancelled.'; return }

# Global preflight: account, VPC, exact resource identities and ownership.
$identity = Get-AwsJson @('sts','get-caller-identity')
if ($identity.Account -cne $Account) { throw "Wrong account. Expected $Account; received $($identity.Account)." }
$v = Get-AwsJson @('ec2','describe-vpcs','--vpc-ids',$Vpc)
$preflightVpcs = @()

if ($null -ne $v -and $null -ne $v.Vpcs) {
    $preflightVpcs = @($v.Vpcs)
}

if ($preflightVpcs.Count -ne 1) {
    throw 'Expected exactly one project VPC; refusing cleanup.'
}

if ((Get-TagValue $preflightVpcs[0].Tags 'Project') -cne $ProjectTag) {
    throw 'Project VPC ownership tag mismatch; refusing cleanup.'
}
# Validate project subnets.
foreach ($id in $Subnets) {
    $x = Get-OptionalAwsJson @(
        'ec2', 'describe-subnets', '--subnet-ids', $id
    )

    if ($null -ne $x -and
        $null -ne $x.Subnets -and
        $x.Subnets.Count -gt 0) {

        Assert-Vpc $x.Subnets[0] "Subnet $id"
    }
}

# Validate project security groups.
foreach ($id in $Sgs) {
    $x = Get-OptionalAwsJson @(
        'ec2', 'describe-security-groups', '--group-ids', $id
    )

    if ($null -ne $x -and
        $null -ne $x.SecurityGroups -and
        $x.SecurityGroups.Count -gt 0) {

        Assert-Vpc $x.SecurityGroups[0] "Security group $id"
    }
}

# Validate custom route tables.
foreach ($id in @($PrivateRt, $PublicRt)) {
    $x = Get-OptionalAwsJson @(
        'ec2', 'describe-route-tables', '--route-table-ids', $id
    )

    if ($null -ne $x -and
        $null -ne $x.RouteTables -and
        $x.RouteTables.Count -gt 0) {

        $routeTable = $x.RouteTables[0]

        Assert-Vpc $routeTable "Route table $id"

        Assert-ProjectTags $routeTable.Tags `
            "route table $id" -AllowMissingManagedBy

        if (@($routeTable.Associations | Where-Object Main).Count -gt 0) {
            throw "$id is main route table; refusing."
        }
    }
}
$alb=Get-OptionalAwsJson @('elbv2','describe-load-balancers','--names',$AlbName)
if (
    $null -ne $alb -and
    $null -ne $alb.LoadBalancers -and
    $alb.LoadBalancers.Count -gt 0
) {
    $a = $alb.LoadBalancers[0]

    Assert-Vpc $a 'ALB'

    if (@($a.AvailabilityZones | Where-Object {
        $Subnets -notcontains $_.SubnetId
    }).Count -gt 0) {
        throw 'ALB references an unexpected subnet.'
    }

    if (@($a.SecurityGroups | Where-Object {
        $Sgs -notcontains $_
    }).Count -gt 0) {
        throw 'ALB references an unexpected security group.'
    }
}
$tg=Get-OptionalAwsJson @('elbv2','describe-target-groups','--target-group-arns',$TgArn)
if (
    $null -ne $tg -and
    $null -ne $tg.TargetGroups -and
    $tg.TargetGroups.Count -gt 0
) {
    $existingTg = $tg.TargetGroups[0]

    Assert-Vpc $existingTg 'Target group'

    $expectedAlbArn = 'arn:aws:elasticloadbalancing:us-east-1:557075685313:loadbalancer/app/fastapi-prod-alb/f112d492c05f619f'

    if (@($existingTg.LoadBalancerArns | Where-Object {
        $_ -ne $expectedAlbArn
    }).Count -gt 0) {
        throw 'Target group has an unexpected ALB association.'
    }
}
# Validate NAT Gateway.
$natInfo = Get-OptionalAwsJson @(
    'ec2', 'describe-nat-gateways', '--nat-gateway-ids', $Nat
)

if ($null -ne $natInfo -and
    $null -ne $natInfo.NatGateways -and
    $natInfo.NatGateways.Count -gt 0) {

    $n = $natInfo.NatGateways[0]

    Assert-Vpc $n 'NAT Gateway'

    if ($n.SubnetId -cne $Subnets[2]) {
        throw 'NAT Gateway is not in the expected public subnet.'
    }

    Assert-ProjectTags $n.Tags 'NAT Gateway'
}

# Validate NAT Elastic IP.
$eipInfo = Get-OptionalAwsJson @(
    'ec2', 'describe-addresses', '--allocation-ids', $NatEip
)

if ($null -ne $eipInfo -and
    $null -ne $eipInfo.Addresses -and
    $eipInfo.Addresses.Count -gt 0) {

    $e = $eipInfo.Addresses[0]

    Assert-ProjectTags $e.Tags 'NAT EIP'

    if ($e.NetworkInterfaceId -and
        $e.NetworkInterfaceId -ne 'eni-08077630fa6543c12') {

        throw 'NAT EIP is associated with an unexpected ENI.'
    }
}

# Validate ECR repository.
$repo = Get-OptionalAwsJson @(
    'ecr', 'describe-repositories', '--repository-names', $Repository
)

if ($null -ne $repo -and
    $null -ne $repo.repositories -and
    $repo.repositories.Count -gt 0) {

    $repositoryArn = $repo.repositories[0].repositoryArn

    $tags = Get-AwsJson @(
        'ecr', 'list-tags-for-resource',
        '--resource-arn', $repositoryArn
    )

    Assert-ProjectTags $tags.tags 'ECR repository'
}

# Validate CloudWatch log group.
$lg = Get-OptionalAwsJson @(
    'logs', 'describe-log-groups',
    '--log-group-name-prefix', $LogGroup
)

$matchingLogGroup = @()

if ($null -ne $lg -and $null -ne $lg.logGroups) {
    $matchingLogGroup = @(
        $lg.logGroups |
        Where-Object { $_.logGroupName -ceq $LogGroup } |
        Select-Object -First 1
    )
}

if ($matchingLogGroup.Count -gt 0) {

    $logGroupArn = [string]$matchingLogGroup[0].logGroupArn

    if ([string]::IsNullOrWhiteSpace($logGroupArn)) {
        $logGroupArn = [string]$matchingLogGroup[0].arn
    }

    $logGroupArn = $logGroupArn -replace ':\*$', ''

    if ([string]::IsNullOrWhiteSpace($logGroupArn)) {
        throw 'Could not determine the CloudWatch log group ARN; refusing cleanup.'
    }

    $lt = Get-AwsJson @(
        'logs', 'list-tags-for-resource',
        '--resource-arn', $logGroupArn
    )

    $tagList = @()

    if ($null -ne $lt -and $null -ne $lt.tags) {
        $tagList = @(
            $lt.tags.PSObject.Properties |
            ForEach-Object {
                [pscustomobject]@{
                    Key   = $_.Name
                    Value = [string]$_.Value
                }
            }
        )
    }

    Assert-ProjectTags $tagList 'CloudWatch log group'
}
Write-Host 'Preflight checks passed.' -ForegroundColor Green

# 1. ECS
Write-Host "`n[1/7] ECS" -ForegroundColor Cyan
$s=Get-OptionalAwsJson @('ecs','describe-services','--cluster',$Cluster,'--services',$Service)
if (@($s.services | Where-Object status -eq 'ACTIVE').Count -gt 0) {
    Invoke-Aws @('ecs','update-service','--cluster',$Cluster,'--service',$Service,'--desired-count','0') | Out-Null
    Invoke-Aws @('ecs','wait','services-stable','--cluster',$Cluster,'--services',$Service) | Out-Null
    Invoke-Aws @('ecs','delete-service','--cluster',$Cluster,'--service',$Service) | Out-Null
    Invoke-Aws @('ecs','wait','services-inactive','--cluster',$Cluster,'--services',$Service) | Out-Null
}
$c=Get-OptionalAwsJson @('ecs','describe-clusters','--clusters',$Cluster)
if (@($c.clusters | Where-Object status -eq 'ACTIVE').Count -gt 0) {
    if ($c.clusters[0].runningTasksCount -ne 0 -or $c.clusters[0].pendingTasksCount -ne 0 -or $c.clusters[0].activeServicesCount -ne 0) { throw 'ECS cluster still has tasks or active services.' }
    Invoke-Aws @('ecs','delete-cluster','--cluster',$Cluster) | Out-Null
}

# 2. ALB and target group. ALB-managed EIPs are not manually released.
Write-Host "`n[2/7] ALB and target group" -ForegroundColor Cyan

# Check whether the ALB still exists.
$alb = Get-OptionalAwsJson @(
    'elbv2',
    'describe-load-balancers',
    '--names',
    $AlbName
)

$existingAlb = $null

if (
    $null -ne $alb -and
    $null -ne $alb.LoadBalancers -and
    $alb.LoadBalancers.Count -gt 0
) {
    $existingAlb = $alb.LoadBalancers[0]
}

# Delete ALB only when it exists.
if ($null -ne $existingAlb) {

    Write-Host "Deleting ALB: $AlbName"

    Invoke-Aws @(
        'elbv2',
        'delete-load-balancer',
        '--load-balancer-arn',
        $existingAlb.LoadBalancerArn
    ) | Out-Null

    Wait-Until -Description 'ALB deletion' -TimeoutSeconds 900 -Condition {
        $q = Get-OptionalAwsJson @(
            'elbv2',
            'describe-load-balancers',
            '--names',
            $AlbName
        )

        return (
            $null -eq $q -or
            $null -eq $q.LoadBalancers -or
            $q.LoadBalancers.Count -eq 0
        )
    }
}
else {
    Write-Host "ALB already deleted; skipping." -ForegroundColor DarkGray
}

# Ensure ALB-managed ENIs are gone before continuing.
Wait-Until -Description 'ALB-managed ENI removal' -TimeoutSeconds 900 -Condition {

    $q = Get-AwsJson @(
        'ec2',
        'describe-network-interfaces',
        '--filters',
        "Name=vpc-id,Values=$Vpc"
    )

    $albEnis = @()

    if ($null -ne $q -and $null -ne $q.NetworkInterfaces) {
        $albEnis = @(
            $q.NetworkInterfaces |
            Where-Object {
                $_.Description -like 'ELB app/fastapi-prod-alb/*'
            }
        )
    }

    return ($albEnis.Count -eq 0)
}

# Delete target group only when it still exists.
$tg = Get-OptionalAwsJson @(
    'elbv2',
    'describe-target-groups',
    '--target-group-arns',
    $TgArn
)

$existingTg = $null

if (
    $null -ne $tg -and
    $null -ne $tg.TargetGroups -and
    $tg.TargetGroups.Count -gt 0
) {
    $existingTg = $tg.TargetGroups[0]
}

if ($null -ne $existingTg) {

    if (@($existingTg.LoadBalancerArns).Count -gt 0) {
        throw 'Target group is still associated with a load balancer; refusing deletion.'
    }

    Write-Host "Deleting target group: $($existingTg.TargetGroupName)"

    Invoke-Aws @(
        'elbv2',
        'delete-target-group',
        '--target-group-arn',
        $TgArn
    ) | Out-Null
}
else {
    Write-Host "Target group already deleted; skipping." -ForegroundColor DarkGray
}

# 3. NAT Gateway and its one explicitly tagged EIP.
Write-Host "`n[3/7] NAT Gateway and EIP" -ForegroundColor Cyan

# Remove the private default route if the private route table exists.
$rt = Get-OptionalAwsJson @(
    'ec2', 'describe-route-tables', '--route-table-ids', $PrivateRt
)

if ($null -ne $rt -and
    $null -ne $rt.RouteTables -and
    $rt.RouteTables.Count -gt 0) {

    $routes = @(
        $rt.RouteTables[0].Routes |
        Where-Object {
            $_.DestinationCidrBlock -eq '0.0.0.0/0' -and
            $_.NatGatewayId -eq $Nat
        }
    )

    if ($routes.Count -gt 0) {
        Invoke-Aws @(
            'ec2', 'delete-route',
            '--route-table-id', $PrivateRt,
            '--destination-cidr-block', '0.0.0.0/0'
        ) | Out-Null
    }
}

# Check NAT Gateway state.
$ng = Get-OptionalAwsJson @(
    'ec2', 'describe-nat-gateways', '--nat-gateway-ids', $Nat
)

$existingNat = $null

if ($null -ne $ng -and
    $null -ne $ng.NatGateways -and
    $ng.NatGateways.Count -gt 0) {

    $existingNat = $ng.NatGateways[0]
}

if ($null -ne $existingNat) {

    if ($existingNat.State -notin @('deleted', 'deleting')) {

        Write-Host "Deleting NAT Gateway: $Nat"

        Invoke-Aws @(
            'ec2', 'delete-nat-gateway',
            '--nat-gateway-id', $Nat
        ) | Out-Null
    }

    Wait-Until -Description 'NAT Gateway deletion' -TimeoutSeconds 1800 -Condition {
        $q = Get-OptionalAwsJson @(
            'ec2', 'describe-nat-gateways',
            '--nat-gateway-ids', $Nat
        )

        if ($null -eq $q -or
            $null -eq $q.NatGateways -or
            $q.NatGateways.Count -eq 0) {
            return $true
        }

        return (@($q.NatGateways | Where-Object State -eq 'deleted').Count -gt 0)
    }
}
else {
    Write-Host 'NAT Gateway already deleted; skipping.' -ForegroundColor DarkGray
}

# Confirm the NAT Gateway ENI has disappeared.
Wait-Until -Description 'NAT Gateway ENI removal' -TimeoutSeconds 600 -Condition {

    $q = Get-AwsJson @(
        'ec2', 'describe-network-interfaces',
        '--filters', "Name=vpc-id,Values=$Vpc"
    )

    $natEnis = @()

    if ($null -ne $q -and $null -ne $q.NetworkInterfaces) {
        $natEnis = @(
            $q.NetworkInterfaces |
            Where-Object NetworkInterfaceId -eq 'eni-08077630fa6543c12'
        )
    }

    return ($natEnis.Count -eq 0)
}

# Release only the explicitly identified NAT EIP after verifying ownership.
$e = Get-OptionalAwsJson @(
    'ec2', 'describe-addresses', '--allocation-ids', $NatEip
)

if ($null -ne $e -and
    $null -ne $e.Addresses -and
    $e.Addresses.Count -gt 0) {

    $existingEip = $e.Addresses[0]

    Assert-ProjectTags $existingEip.Tags 'NAT EIP'

    if ($existingEip.AssociationId -or $existingEip.NetworkInterfaceId) {
        throw 'NAT EIP is still associated; refusing release.'
    }

    Invoke-Aws @(
        'ec2', 'release-address',
        '--allocation-id', $NatEip
    ) | Out-Null
}
else {
    Write-Host 'NAT EIP already released; skipping.' -ForegroundColor DarkGray
}

# 4. CloudWatch, ECR, optional secret.
Write-Host "`n[4/7] CloudWatch, ECR, and optional secret" -ForegroundColor Cyan

# CloudWatch log group.
$lg = Get-OptionalAwsJson @(
    'logs', 'describe-log-groups',
    '--log-group-name-prefix', $LogGroup
)

$matchingLogGroup = @()

if ($null -ne $lg -and $null -ne $lg.logGroups) {
    $matchingLogGroup = @(
        $lg.logGroups |
        Where-Object { $_.logGroupName -ceq $LogGroup }
    )
}

if ($matchingLogGroup.Count -gt 0) {
    Invoke-Aws @(
        'logs', 'delete-log-group',
        '--log-group-name', $LogGroup
    ) | Out-Null
}
else {
    Write-Host 'CloudWatch log group already deleted; skipping.' -ForegroundColor DarkGray
}

# ECR repository.
$r = Get-OptionalAwsJson @(
    'ecr', 'describe-repositories',
    '--repository-names', $Repository
)

if ($null -ne $r -and
    $null -ne $r.repositories -and
    $r.repositories.Count -gt 0) {

    Invoke-Aws @(
        'ecr', 'delete-repository',
        '--repository-name', $Repository,
        '--force'
    ) | Out-Null
}
else {
    Write-Host 'ECR repository already deleted; skipping.' -ForegroundColor DarkGray
}

# Secrets Manager: retain by default.
if ($DeleteSecret) {

    $ss = Get-OptionalAwsJson @(
        'secretsmanager', 'describe-secret',
        '--secret-id', $Secret
    )

    if ($null -ne $ss -and -not $ss.DeletedDate) {

        Invoke-Aws @(
            'secretsmanager', 'delete-secret',
            '--secret-id', $Secret,
            '--recovery-window-in-days', '7'
        ) | Out-Null

        Write-Warning 'Secret scheduled for deletion with a seven-day recovery window.'
    }
}
else {
    Write-Host 'Secrets Manager secret retained.' -ForegroundColor Green
}

# 5. IAM roles and policy.
Write-Host "`n[5/7] IAM roles and policy" -ForegroundColor Cyan

Remove-ProjectRole $ExecutionRole `
    @('arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy') `
    @('fastapi-prod-read-app-secret')

Remove-ProjectRole $TaskRole @() @()

Remove-ProjectRole $GitHubRole @($GitHubPolicy) @()

$p = Get-OptionalAwsJson @(
    'iam', 'get-policy',
    '--policy-arn', $GitHubPolicy
)

if ($null -ne $p -and $null -ne $p.Policy) {

    Assert-ProjectTags $p.Policy.Tags 'GitHub deployment policy'

    $entities = Get-AwsJson @(
        'iam', 'list-entities-for-policy',
        '--policy-arn', $GitHubPolicy
    )

    $policyRoles = @()
    $policyUsers = @()
    $policyGroups = @()

    if ($null -ne $entities.PolicyRoles) {
        $policyRoles = @($entities.PolicyRoles)
    }

    if ($null -ne $entities.PolicyUsers) {
        $policyUsers = @($entities.PolicyUsers)
    }

    if ($null -ne $entities.PolicyGroups) {
        $policyGroups = @($entities.PolicyGroups)
    }

    $unexpectedRoles = @(
        $policyRoles |
        Where-Object { $_.RoleName -ne $GitHubRole }
    )

    if (
        $unexpectedRoles.Count -gt 0 -or
        $policyUsers.Count -gt 0 -or
        $policyGroups.Count -gt 0
    ) {
        throw 'GitHub policy has unexpected attachments; refusing policy deletion.'
    }

    if ($policyRoles.Count -gt 0) {
        throw 'GitHub policy is still attached; refusing policy deletion.'
    }

    $vers = Get-AwsJson @(
        'iam', 'list-policy-versions',
        '--policy-arn', $GitHubPolicy
    )

    $policyVersions = @()

    if ($null -ne $vers -and $null -ne $vers.Versions) {
        $policyVersions = @(
            $vers.Versions |
            Where-Object { -not $_.IsDefaultVersion }
        )
    }

    foreach ($ver in $policyVersions) {
        Invoke-Aws @(
            'iam', 'delete-policy-version',
            '--policy-arn', $GitHubPolicy,
            '--version-id', $ver.VersionId
        ) | Out-Null
    }

    Invoke-Aws @(
        'iam', 'delete-policy',
        '--policy-arn', $GitHubPolicy
    ) | Out-Null
}
else {
    Write-Host 'GitHub deployment policy already deleted; skipping.' -ForegroundColor DarkGray
}

Write-Host 'GitHub OIDC provider retained.' -ForegroundColor Green

# 6. Network dependencies and ownership.
Write-Host "`n[6/7] Route tables, subnets, security groups, and IGW" -ForegroundColor Cyan

# Refuse to delete project SGs if any other SG in the VPC references them.
$allSg = Get-AwsJson @(
    'ec2', 'describe-security-groups',
    '--filters', "Name=vpc-id,Values=$Vpc"
)

$allSecurityGroups = @()

if ($null -ne $allSg -and $null -ne $allSg.SecurityGroups) {
    $allSecurityGroups = @($allSg.SecurityGroups)
}

$externalSecurityGroups = @(
    $allSecurityGroups |
    Where-Object { $Sgs -notcontains $_.GroupId }
)

foreach ($other in $externalSecurityGroups) {

    $permissions = @()

    if ($null -ne $other.IpPermissions) {
        $permissions += @($other.IpPermissions)
    }

    if ($null -ne $other.IpPermissionsEgress) {
        $permissions += @($other.IpPermissionsEgress)
    }

    foreach ($perm in $permissions) {

        $referencedGroups = @()

        if ($null -ne $perm.UserIdGroupPairs) {
            $referencedGroups = @(
                $perm.UserIdGroupPairs |
                Where-Object { $Sgs -contains $_.GroupId }
            )
        }

        if ($referencedGroups.Count -gt 0) {
            throw "External security group $($other.GroupId) references a project SG; refusing to remove project SGs."
        }
    }
}

# Project groups may reference each other.
# Revoke only those mutual SG references.
foreach ($id in $Sgs) {

    $q = Get-OptionalAwsJson @(
        'ec2', 'describe-security-groups',
        '--group-ids', $id
    )

    $existingGroups = @()

    if ($null -ne $q -and $null -ne $q.SecurityGroups) {
        $existingGroups = @($q.SecurityGroups)
    }

    if ($existingGroups.Count -eq 0) {
        continue
    }

    $g = $existingGroups[0]

    $directions = @(
        @{
            Rules = @($g.IpPermissions)
            Cmd   = 'revoke-security-group-ingress'
        },
        @{
            Rules = @($g.IpPermissionsEgress)
            Cmd   = 'revoke-security-group-egress'
        }
    )

    foreach ($direction in $directions) {

        foreach ($perm in $direction.Rules) {

            $pairs = @()

            if ($null -ne $perm.UserIdGroupPairs) {
                $pairs = @(
                    $perm.UserIdGroupPairs |
                    Where-Object { $Sgs -contains $_.GroupId }
                )
            }

            if ($pairs.Count -gt 0) {

                $entry = @{
                    IpProtocol        = $perm.IpProtocol
                    UserIdGroupPairs  = @(
                        $pairs | ForEach-Object {
                            $z = @{ GroupId = $_.GroupId }

                            if ($_.UserId) {
                                $z.UserId = $_.UserId
                            }

                            if ($_.VpcId) {
                                $z.VpcId = $_.VpcId
                            }

                            if ($_.VpcPeeringConnectionId) {
                                $z.VpcPeeringConnectionId = $_.VpcPeeringConnectionId
                            }

                            $z
                        }
                    )
                }

                if ($null -ne $perm.FromPort) {
                    $entry.FromPort = $perm.FromPort
                }

                if ($null -ne $perm.ToPort) {
                    $entry.ToPort = $perm.ToPort
                }

                $tmp = Join-Path $env:TEMP (
                    "fastapi-sg-" +
                    [guid]::NewGuid().ToString('N') +
                    '.json'
                )

                $json = ConvertTo-Json `
    -InputObject @($entry) `
    -Depth 10 `
    -Compress

[IO.File]::WriteAllText(
    $tmp,
    $json,
    (New-Object System.Text.UTF8Encoding($false))
)

                try {
                    Invoke-Aws @(
                        'ec2',
                        $direction.Cmd,
                        '--group-id', $id,
                        '--ip-permissions', "file://$tmp"
                    ) | Out-Null
                }
                finally {
                    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }
}

# Remove custom route tables only; preserve the main route table.
foreach ($id in @($PrivateRt, $PublicRt)) {

    $q = Get-OptionalAwsJson @(
        'ec2', 'describe-route-tables',
        '--route-table-ids', $id
    )

    $existingRouteTables = @()

    if ($null -ne $q -and $null -ne $q.RouteTables) {
        $existingRouteTables = @($q.RouteTables)
    }

    if ($existingRouteTables.Count -eq 0) {
        continue
    }

    $routeTable = $existingRouteTables[0]

    $mainAssociations = @()

    if ($null -ne $routeTable.Associations) {
        $mainAssociations = @(
            $routeTable.Associations |
            Where-Object { $_.Main }
        )
    }

    if ($mainAssociations.Count -gt 0) {
        throw "Refusing to delete main route table $id."
    }

    $associations = @()

    if ($null -ne $routeTable.Associations) {
        $associations = @(
            $routeTable.Associations |
            Where-Object {
                $_.SubnetId -or
                ($_.RouteTableAssociationId -and -not $_.Main)
            }
        )
    }

    foreach ($assoc in $associations) {

        if ($assoc.RouteTableAssociationId) {
            Invoke-Aws @(
                'ec2', 'disassociate-route-table',
                '--association-id', $assoc.RouteTableAssociationId
            ) | Out-Null
        }
    }

    Invoke-Aws @(
        'ec2', 'delete-route-table',
        '--route-table-id', $id
    ) | Out-Null
}

# Verify that no ENIs remain in the project VPC.
Assert-NoProjectEnis

# Delete project subnets.
foreach ($id in $Subnets) {

    $q = Get-OptionalAwsJson @(
        'ec2', 'describe-subnets',
        '--subnet-ids', $id
    )

    $existingSubnets = @()

    if ($null -ne $q -and $null -ne $q.Subnets) {
        $existingSubnets = @($q.Subnets)
    }

    if ($existingSubnets.Count -gt 0) {
        Invoke-Aws @(
            'ec2', 'delete-subnet',
            '--subnet-id', $id
        ) | Out-Null
    }
}

# Delete project security groups.
foreach ($id in $Sgs) {

    $q = Get-OptionalAwsJson @(
        'ec2', 'describe-security-groups',
        '--group-ids', $id
    )

    $existingGroups = @()

    if ($null -ne $q -and $null -ne $q.SecurityGroups) {
        $existingGroups = @($q.SecurityGroups)
    }

    if ($existingGroups.Count -gt 0) {
        Invoke-Aws @(
            'ec2', 'delete-security-group',
            '--group-id', $id
        ) | Out-Null
    }
}

# Detach and delete the project Internet Gateway.
$ig = Get-OptionalAwsJson @(
    'ec2', 'describe-internet-gateways',
    '--internet-gateway-ids', $Igw
)

$existingIgws = @()

if ($null -ne $ig -and $null -ne $ig.InternetGateways) {
    $existingIgws = @($ig.InternetGateways)
}

if ($existingIgws.Count -gt 0) {

    $attachments = @()

    if ($null -ne $existingIgws[0].Attachments) {
        $attachments = @(
            $existingIgws[0].Attachments |
            Where-Object { $_.VpcId -eq $Vpc }
        )
    }

    if ($attachments.Count -gt 0) {
        Invoke-Aws @(
            'ec2', 'detach-internet-gateway',
            '--internet-gateway-id', $Igw,
            '--vpc-id', $Vpc
        ) | Out-Null
    }

    Invoke-Aws @(
        'ec2', 'delete-internet-gateway',
        '--internet-gateway-id', $Igw
    ) | Out-Null
}
else {
    Write-Host 'Internet Gateway already deleted; skipping.' -ForegroundColor DarkGray
}

# 7. Delete the dedicated VPC.
Write-Host "`n[7/7] VPC" -ForegroundColor Cyan

Assert-NoProjectEnis

$left = Get-OptionalAwsJson @(
    'ec2', 'describe-vpcs',
    '--vpc-ids', $Vpc
)

$existingVpcs = @()

if ($null -ne $left -and $null -ne $left.Vpcs) {
    $existingVpcs = @($left.Vpcs)
}

if ($existingVpcs.Count -gt 0) {

    if ((Get-TagValue $existingVpcs[0].Tags 'Project') -cne $ProjectTag) {
        throw 'VPC ownership tag changed; refusing deletion.'
    }

    Invoke-Aws @(
        'ec2', 'delete-vpc',
        '--vpc-id', $Vpc
    ) | Out-Null
}
else {
    Write-Host 'VPC already deleted; skipping.' -ForegroundColor DarkGray
}

Write-Host "`nCleanup sequence completed." -ForegroundColor Green

Write-Warning 'Retained: GitHub OIDC provider, Secrets Manager secret unless -DeleteSecret, task-definition revisions, and AWS-managed ECS service-linked role.'

Write-Warning 'If AWS rejects a deletion, the script stops. Inspect remaining dependencies before rerunning.'