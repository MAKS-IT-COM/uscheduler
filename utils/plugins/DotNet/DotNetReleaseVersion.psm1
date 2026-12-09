#requires -Version 7.0
#requires -PSEdition Core

<#
.SYNOPSIS
    Loads release version from an SDK-style .csproj into shared context.

.DESCRIPTION
    Dedicated version-loading plugin. Configure exactly one version-carrier path in
    projectFiles (the .csproj that owns <Version>, or inherits it from the nearest
    Directory.Build.props). Extra projectFiles entries are ignored for version and
    for the shared dotnet.projectFiles fact - put pack/publish targets on DotNetPack /
    DotNetPublish instead. Accepts SemVer prerelease (0.1.0-alpha.1 / beta / rc).
    Declares providesVersion = $true so the engine can discover it as the single
    release version source.

    Suite nested WebUI package.json is not a version source; stamp VITE_APP_VERSION
    in .env / .env.prod via ImagePush versionEnvFiles from shared.version instead.
#>

if (-not (Get-Command Import-PluginDependency -ErrorAction SilentlyContinue)) {
    $srcDir = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
        $pluginSupportModulePath = Join-Path $srcDir "modules/Engine/PluginSupport.psm1"
    if (Test-Path $pluginSupportModulePath -PathType Leaf) {
        Import-Module $pluginSupportModulePath -Force -Global -ErrorAction Stop
    }
}

function ConvertTo-MsbuildPropertyStringInternal {
    param(
        $Value
    )

    if ($null -eq $Value) {
        return $null
    }

    if ($Value -is [System.Xml.XmlElement]) {
        return [string]$Value.InnerText
    }

    return [string]$Value
}

function Get-CsprojPropertyValueInternal {
    param(
        [Parameter(Mandatory = $true)]
        [xml]$Csproj,

        [Parameter(Mandatory = $true)]
        [string]$PropertyName
    )

    # SDK-style .csproj files can have multiple PropertyGroup nodes.
    # Use the first group that defines the requested property.
    $propNode = $Csproj.Project.PropertyGroup |
        Where-Object { $_.$PropertyName } |
        Select-Object -First 1

    if ($propNode) {
        return ConvertTo-MsbuildPropertyStringInternal -Value $propNode.$PropertyName
    }

    return $null
}

function Get-DirectoryBuildPropsVersionInternal {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectPath
    )

    # MSBuild uses the first Directory.Build.props found walking up from the project directory.
    $dir = [System.IO.Path]::GetDirectoryName((Resolve-Path -LiteralPath $ProjectPath))
    while (-not [string]::IsNullOrWhiteSpace($dir)) {
        $propsPath = Join-Path $dir 'Directory.Build.props'
        if (Test-Path -LiteralPath $propsPath -PathType Leaf) {
            [xml]$props = Get-Content -LiteralPath $propsPath
            return Get-CsprojPropertyValueInternal -Csproj $props -PropertyName 'Version'
        }

        $parent = [System.IO.Directory]::GetParent($dir)
        if ($null -eq $parent) {
            break
        }

        $dir = $parent.FullName
    }

    return $null
}

function Get-CsprojVersionInternal {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectPath
    )

    if (-not (Test-Path $ProjectPath -PathType Leaf)) {
        throw "DotNetReleaseVersion: project file not found at '$ProjectPath'."
    }

    if ([System.IO.Path]::GetExtension($ProjectPath) -ne ".csproj") {
        throw "DotNetReleaseVersion: configured project file is not a .csproj file: '$ProjectPath'."
    }

    [xml]$csproj = Get-Content $ProjectPath
    $version = Get-CsprojPropertyValueInternal -Csproj $csproj -PropertyName "Version"
    if (-not [string]::IsNullOrWhiteSpace([string]$version)) {
        return [string]$version
    }

    $version = Get-DirectoryBuildPropsVersionInternal -ProjectPath $ProjectPath
    if (-not [string]::IsNullOrWhiteSpace([string]$version)) {
        return [string]$version
    }

    throw "DotNetReleaseVersion: <Version> not found in '$ProjectPath' or a parent Directory.Build.props."
}

function Get-PluginMetadata {
    return [pscustomobject]@{ providesVersion = $true }
}

function Invoke-Plugin {
    param(
        [Parameter(Mandatory = $true)]
        $Settings
    )

    Import-PluginDependency -ModuleName "Logging" -RequiredCommand "Write-Log"
    Import-PluginDependency -ModuleName "EngineContext" -RequiredCommand "Set-EngineState"

    $shared = $Settings.context
    $projectFiles = @(Resolve-RelativePaths -Value $Settings.projectFiles -BasePath $shared.scriptDir)
    if ($projectFiles.Count -eq 0) {
        throw "DotNetReleaseVersion plugin requires 'projectFiles' (single .csproj version carrier) in scriptSettings.json."
    }
    if ($projectFiles.Count -gt 1) {
        Write-Log -Level "WARN" -Message "DotNetReleaseVersion.projectFiles has $($projectFiles.Count) entries; only the first is the version carrier. Move pack/publish targets to DotNetPack / DotNetPublish.projectFiles."
    }

    $versionCarrier = $projectFiles[0]
    Write-Log -Level "INFO" -Message "Reading version from SDK-style project file (version carrier)..."
    $version = Get-CsprojVersionInternal -ProjectPath $versionCarrier
    Import-PluginDependency -ModuleName "ChangelogSupport" -RequiredCommand "Test-ReleaseSemver"
    if (-not (Test-ReleaseSemver -Version $version)) {
        throw "DotNetReleaseVersion: version '$version' is not a valid semver (X.Y.Z or X.Y.Z-prerelease)."
    }

    Set-EngineState -Context $shared -Name 'version' -Value $version
    # Version plugin exposes only the carrier; pack/publish plugins must list their own projectFiles.
    Set-EngineFact -Context $shared -Namespace 'dotnet' -Name 'projectFiles' -Value @($versionCarrier) -Overwrite Replace -LegacyProperty 'projectFiles'
    Write-Log -Level "OK" -Message "  Release version loaded by DotNetReleaseVersion plugin: $version (carrier: $versionCarrier)"
}

Export-ModuleMember -Function Invoke-Plugin, Get-PluginMetadata
