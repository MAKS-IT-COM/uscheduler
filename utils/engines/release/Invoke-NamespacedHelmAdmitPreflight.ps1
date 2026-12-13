#requires -Version 7.0
#requires -PSEdition Core

<#
.SYNOPSIS
    Package + helm template + BGP admit intents for CICD Namespaced cap preflight (no image build/push).

.DESCRIPTION
    Writes .maksit/helm-admit/manifests.yaml under the repo root for maksit-cicd admit.
    When scriptSettings has no enabled HelmSelfDeploy, writes an empty manifests file and exits 0 (SKIP).

.PARAMETER Version
    Bare semver (no leading v) used to stamp Chart.yaml for helm package/template.

.PARAMETER DeployMode
    single or ha — selects values.{mode}.yaml for HelmSelfDeploy chart entries.
#>
param(
    [Parameter(Mandatory = $true)]
    [string]$Version,

    [Parameter(Mandatory = $false)]
    [ValidateSet('single', 'ha')]
    [string]$DeployMode = 'ha'
)

$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

$srcDir = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
. (Join-Path $srcDir 'modules/Engine/Import-EngineModules.ps1')
Import-EngineModules -Engine Release

Import-Module (Join-Path $srcDir 'plugins/Shared/HelmDeploySupport.psm1') -Force -ErrorAction Stop
Import-Module (Join-Path $srcDir 'modules/ExternalCommandSupport.psm1') -Force -ErrorAction Stop

$chartVersion = ([string]$Version).Trim() -replace '^[vV]', ''
if ([string]::IsNullOrWhiteSpace($chartVersion) -or $chartVersion -eq '0.0.0') {
    throw "Namespaced admit preflight requires a real semver -Version (got '$Version')."
}

Assert-Command helm

$settings = Get-ScriptSettings -ScriptDir $PSScriptRoot
$plugins = @(Get-ConfiguredPlugins -Settings $settings)
$helmSelf = @($plugins | Where-Object {
        [string]$_.name -eq 'HelmSelfDeploy' -and (
            -not $_.PSObject.Properties['enabled'] -or [bool]$_.enabled
        )
    }) | Select-Object -First 1

$repoRoot = Split-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) -Parent
$admitDir = Join-Path $repoRoot '.maksit/helm-admit'
New-Item -ItemType Directory -Force -Path $admitDir | Out-Null
$manifestPath = Join-Path $admitDir 'manifests.yaml'
if (Test-Path -LiteralPath $manifestPath) {
    Remove-Item -LiteralPath $manifestPath -Force
}

if ($null -eq $helmSelf) {
    Set-Content -LiteralPath $manifestPath -Value '' -Encoding utf8
    Write-Log -Level 'INFO' -Message 'Namespaced admit preflight SKIP: no enabled HelmSelfDeploy plugin.'
    exit 0
}

$helmPush = @($plugins | Where-Object {
        [string]$_.name -eq 'HelmPush' -and (
            -not $_.PSObject.Properties['enabled'] -or [bool]$_.enabled
        )
    }) | Select-Object -First 1

if ($null -eq $helmPush -or [string]::IsNullOrWhiteSpace([string]$helmPush.chartPath)) {
    throw 'Namespaced admit preflight requires an enabled HelmPush plugin with chartPath.'
}

$namespace = [string]$helmSelf.namespace
if ([string]::IsNullOrWhiteSpace($namespace)) {
    throw 'HelmSelfDeploy plugin requires namespace for Namespaced admit preflight.'
}

$allowedNamespaces = [string]$env:MAKSIT_ALLOWED_NAMESPACES
if (-not [string]::IsNullOrWhiteSpace($allowedNamespaces) -and $namespace -ne $allowedNamespaces) {
    throw "HelmSelfDeploy namespace '$namespace' is not in MAKSIT_ALLOWED_NAMESPACES ('$allowedNamespaces')."
}

$chartDir = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot ([string]$helmPush.chartPath)))
$chartYaml = Join-Path $chartDir 'Chart.yaml'
if (-not (Test-Path -LiteralPath $chartYaml -PathType Leaf)) {
    throw "Chart.yaml not found at: $chartYaml"
}

$chartNameLine = Select-String -LiteralPath $chartYaml -Pattern '^\s*name:\s*(.+)\s*$' | Select-Object -First 1
if (-not $chartNameLine -or $chartNameLine.Matches.Count -lt 1) {
    throw "Could not read chart name from Chart.yaml."
}
$chartName = $chartNameLine.Matches[0].Groups[1].Value.Trim()

$shared = [pscustomobject]@{
    ScriptDir          = $PSScriptRoot
    Workspace          = $repoRoot
    version            = $chartVersion
    tag                = "v$chartVersion"
    deployMode         = $DeployMode
    helmPackagedCharts = @{}
}

# Catalogs from scriptSettings are needed for helmSet registry resolution when present.
foreach ($prop in @($settings.PSObject.Properties)) {
    if ($prop.Name -in @('plugins', 'description', 'name')) {
        continue
    }
    if (-not ($shared.PSObject.Properties.Name -contains $prop.Name)) {
        $shared | Add-Member -NotePropertyName $prop.Name -NotePropertyValue $prop.Value -Force
    }
}

$backupPath = "$chartYaml.bak"
Copy-Item -LiteralPath $chartYaml -Destination $backupPath -Force
$chartPackage = $null

try {
    $chartYamlRaw = Get-Content -LiteralPath $chartYaml -Raw
    $stamped = $chartYamlRaw `
        -replace '(?m)^\s*version:\s*.*$', "version: $chartVersion" `
        -replace '(?m)^\s*appVersion:\s*.*$', "appVersion: `"$chartVersion`""
    Set-Content -LiteralPath $chartYaml -Value $stamped -Encoding utf8

    Write-Log -Level 'STEP' -Message "Namespaced admit preflight: packaging chart '$chartName' $chartVersion ..."
    $packageOutput = (Invoke-ExternalCommand -Name helm -ArgumentList @('package', $chartDir, '--destination', $PSScriptRoot) -MergeErrorOutput -ThrowOnError:$false | Out-String)
    if ($LASTEXITCODE -ne 0) {
        throw "helm package failed. Output: $packageOutput"
    }

    $chartPackage = Join-Path $PSScriptRoot "$chartName-$chartVersion.tgz"
    if (-not (Test-Path -LiteralPath $chartPackage -PathType Leaf)) {
        throw "Expected chart package not found: $chartPackage"
    }

    $shared.helmPackagedCharts = @{ $chartName = (Resolve-Path -LiteralPath $chartPackage).Path }

    foreach ($chart in @($helmSelf.charts)) {
        if ($chart.source -and [string]$chart.source -ne 'remote') {
            continue
        }

        Write-Log -Level 'STEP' -Message "Namespaced admit preflight: helm template '$($chart.releaseName)' ..."
        Invoke-HelmChartLocalDryRunValidation `
            -Namespace $namespace `
            -Chart $chart `
            -ChartVersion $chartVersion `
            -DeploySettingsDir $PSScriptRoot `
            -SharedSettings $shared `
            -PluginSettings $helmSelf `
            -ManifestOutputPath $manifestPath
    }

    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
        Set-Content -LiteralPath $manifestPath -Value '' -Encoding utf8
    }

    Add-NamespacedBgpAdmitIntents `
        -ManifestPath $manifestPath `
        -Namespace $namespace `
        -PluginSettings $helmSelf `
        -ScriptDir $PSScriptRoot

    Write-Log -Level 'INFO' -Message "Namespaced admit preflight wrote manifests to '$manifestPath'."
}
finally {
    if ($chartPackage -and (Test-Path -LiteralPath $chartPackage -PathType Leaf)) {
        Remove-Item -LiteralPath $chartPackage -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path -LiteralPath $backupPath -PathType Leaf) {
        Move-Item -LiteralPath $backupPath -Destination $chartYaml -Force
    }
}
