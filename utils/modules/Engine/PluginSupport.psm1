#requires -Version 7.0
#requires -PSEdition Core

function Get-RepoUtilsSrcDirectory {
    return (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent)
}

function Get-RepoUtilsModulesDirectory {
    return Split-Path $PSScriptRoot -Parent
}

if (-not (Get-Command Write-Log -ErrorAction SilentlyContinue)) {
    $loggingModulePath = Join-Path (Get-RepoUtilsModulesDirectory) "Logging.psm1"
    if (Test-Path $loggingModulePath -PathType Leaf) {
        Import-Module $loggingModulePath -Force
    }
}

function Test-IsEngineRuntimeModuleName {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ModuleName
    )

    # Host engine runtime under modules/ (and optional modules/Extensions/) — never dual-homed under plugins/.
    $engineNames = [System.Collections.Generic.HashSet[string]]::new(
        [string[]]@(
            'ChangelogSupport',
            'ExternalCommandSupport',
            'GitTools',
            'Logging',
            'ScriptConfig',
            'TestRunner',
            'EngineContext',
            'PluginSupport',
            'VaultSupport',
            'ReleaseSupport',
            'TestSupport'
        ),
        [System.StringComparer]::OrdinalIgnoreCase
    )

    return $engineNames.Contains($ModuleName)
}

function Get-PluginDependencyGroupDirectories {
    param(
        [Parameter(Mandatory = $true)]
        [string]$PluginsRoot
    )

    if (-not (Test-Path -LiteralPath $PluginsRoot -PathType Container)) {
        return @()
    }

    # Prefer Shared (helpers), then stock host groups; any other plugins/{Group}/ is discovered.
    $preferred = @('Shared', 'Platform', 'DotNet', 'Npm', 'Desktop')
    $dirs = [System.Collections.Generic.List[string]]::new()
    foreach ($name in $preferred) {
        $path = Join-Path $PluginsRoot $name
        if (Test-Path -LiteralPath $path -PathType Container) {
            $dirs.Add($path)
        }
    }

    Get-ChildItem -LiteralPath $PluginsRoot -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notin $preferred } |
        Sort-Object Name |
        ForEach-Object { $dirs.Add($_.FullName) }

    return @($dirs)
}

function Import-PluginDependency {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ModuleName,

        [Parameter(Mandatory = $true)]
        [string]$RequiredCommand
    )

    if (Get-Command $RequiredCommand -ErrorAction SilentlyContinue) {
        return
    }

    $modulesDir = Get-RepoUtilsModulesDirectory
    $engineModuleDir = $PSScriptRoot
    $srcDir = Get-RepoUtilsSrcDirectory
    $pluginsRoot = Join-Path $srcDir 'plugins'
    $candidatePaths = [System.Collections.Generic.List[string]]::new()

    if (Test-IsEngineRuntimeModuleName -ModuleName $ModuleName) {
        # Engine runtime: modules/ only (no plugins/ fallback). Optional Extensions/ for layered hosts.
        $candidatePaths.Add((Join-Path $modulesDir "$ModuleName.psm1"))
        $candidatePaths.Add((Join-Path $engineModuleDir "$ModuleName.psm1"))
        $extensionsDir = Join-Path $modulesDir 'Extensions'
        $candidatePaths.Add((Join-Path $extensionsDir "$ModuleName.psm1"))
    }
    else {
        # Plugin helpers: plugins/{Group}/ only (no modules/ legacy shadow). Groups are discovered.
        foreach ($groupDir in Get-PluginDependencyGroupDirectories -PluginsRoot $pluginsRoot) {
            $candidatePaths.Add((Join-Path $groupDir "$ModuleName.psm1"))
        }
    }

    foreach ($modulePath in $candidatePaths) {
        if (Test-Path -LiteralPath $modulePath -PathType Leaf) {
            Import-Module $modulePath -Force -Global -ErrorAction Stop
            break
        }
    }

    if (-not (Get-Command $RequiredCommand -ErrorAction SilentlyContinue)) {
        throw "Required command '$RequiredCommand' is still unavailable after importing module '$ModuleName'."
    }
}

function Get-ConfiguredPlugins {
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$Settings
    )

    if (-not $Settings.PSObject.Properties['plugins'] -or $null -eq $Settings.plugins) {
        return @()
    }

    if ($Settings.plugins -is [System.Collections.IEnumerable] -and -not ($Settings.plugins -is [string])) {
        return @($Settings.plugins)
    }

    return @($Settings.plugins)
}

function Get-PluginStageLabel {
    param(
        [Parameter(Mandatory = $true)]
        $Plugin
    )

    if (-not $Plugin.PSObject.Properties['stageLabel'] -or [string]::IsNullOrWhiteSpace([string]$Plugin.stageLabel)) {
        return 'release'
    }

    return [string]$Plugin.stageLabel
}

function Get-PluginBranches {
    param(
        [Parameter(Mandatory = $true)]
        $Plugin
    )

    if (-not $Plugin.PSObject.Properties['branches'] -or $null -eq $Plugin.branches) {
        return @()
    }

    if ($Plugin.branches -is [System.Collections.IEnumerable] -and -not ($Plugin.branches -is [string])) {
        return @($Plugin.branches | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    }

    if ([string]::IsNullOrWhiteSpace([string]$Plugin.branches)) {
        return @()
    }

    return @([string]$Plugin.branches)
}

function Test-PluginAllowedOnBranch {
    param(
        [Parameter(Mandatory = $true)]
        $Plugin,

        [Parameter(Mandatory = $true)]
        [string]$CurrentBranch
    )

    $allowedBranches = Get-PluginBranches -Plugin $Plugin
    if ($allowedBranches.Count -eq 0) {
        return $true
    }

    if ($allowedBranches -contains '*') {
        return $true
    }

    return $allowedBranches -contains $CurrentBranch
}

function Get-PluginMetadataObject {
    param(
        [Parameter(Mandatory = $true)]
        $Plugin,

        [Parameter(Mandatory = $true)]
        [string]$EngineDirectory
    )

    $modulePath = Resolve-PluginModulePath -Plugin $Plugin -EngineDirectory $EngineDirectory
    if (-not (Test-Path $modulePath -PathType Leaf)) {
        return $null
    }

    try {
        $moduleInfo = Import-Module $modulePath -Force -PassThru -ErrorAction Stop
        $metadataCommand = Get-Command -Name 'Get-PluginMetadata' -Module $moduleInfo.Name -ErrorAction SilentlyContinue
        if (-not $metadataCommand) {
            return $null
        }

        return & $metadataCommand
    }
    catch {
        return $null
    }
}

function Test-PluginCompatible {
    <#
    .SYNOPSIS
        Applies an optional compatibility policy supplied by an extension.
    #>
    param(
        [Parameter(Mandatory = $true)]
        $Plugin,

        [Parameter(Mandatory = $true)]
        [string]$EngineDirectory,

        [Parameter(Mandatory = $false)]
        [bool]$WriteLogs = $true
    )

    $extensionTest = Get-Command Test-ExtensionPluginCompatibility -ErrorAction SilentlyContinue
    if ($extensionTest) {
        return & $extensionTest @PSBoundParameters
    }

    return $true
}

function Test-PluginMutatesRemote {
    param(
        [Parameter(Mandatory = $true)]
        $Plugin,

        [Parameter(Mandatory = $false)]
        [string]$EngineDirectory
    )

    if ($null -eq $Plugin -or [string]::IsNullOrWhiteSpace([string]$Plugin.name)) {
        return $false
    }

    if ([string]::IsNullOrWhiteSpace($EngineDirectory)) {
        if ($Plugin.PSObject.Properties.Name -contains 'context' -and $null -ne $Plugin.context -and $Plugin.context.scriptDir) {
            $EngineDirectory = [string]$Plugin.context.scriptDir
        }
        elseif ($Plugin.PSObject.Properties.Name -contains 'scriptDir' -and -not [string]::IsNullOrWhiteSpace([string]$Plugin.scriptDir)) {
            $EngineDirectory = [string]$Plugin.scriptDir
        }
    }

    if ([string]::IsNullOrWhiteSpace($EngineDirectory)) {
        return $false
    }

    $modulePath = Resolve-PluginModulePath -Plugin $Plugin -EngineDirectory $EngineDirectory
    if (-not (Test-Path $modulePath -PathType Leaf)) {
        return $false
    }

    try {
        $moduleInfo = Import-Module $modulePath -Force -PassThru -ErrorAction Stop
        $metadataCommand = Get-Command -Name 'Get-PluginMetadata' -Module $moduleInfo.Name -ErrorAction SilentlyContinue
        if (-not $metadataCommand) {
            return $false
        }

        $metadata = & $metadataCommand
        if ($null -eq $metadata) {
            return $false
        }

        if ($metadata.PSObject.Properties.Name -contains 'mutatesRemote') {
            return [bool]$metadata.mutatesRemote
        }
    }
    catch {
        return $false
    }

    return $false
}

function Get-RepoUtilsEnvironmentVariable {
    <#
    .SYNOPSIS
        Reads a named environment variable from Process, then Windows User, then Machine.

    .DESCRIPTION
        Process wins (CICD sandbox inject, `$env:Name`, explicit session values). When the
        current process was started before a User-level pack was set, User/Machine still
        apply so laptop releases do not require a new shell. An explicit process value —
        including empty JSON `{}` — shadows User/Machine.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name
    )

    if ([string]::IsNullOrWhiteSpace($Name)) {
        throw "Environment variable name is required."
    }

    $processValue = [Environment]::GetEnvironmentVariable($Name, 'Process')
    # Empty string is what SetEnvironmentVariable($null, Process) leaves behind;
    # treat it as unset so Windows User packs still apply. Explicit '{}' shadows User.
    if (-not [string]::IsNullOrWhiteSpace($processValue)) {
        return $processValue
    }

    foreach ($target in @('User', 'Machine')) {
        try {
            $value = [Environment]::GetEnvironmentVariable($Name, $target)
        }
        catch {
            continue
        }

        if (-not [string]::IsNullOrWhiteSpace($value)) {
            return $value
        }
    }

    return $null
}

function Get-SettingsMemberValue {
    <#
    .SYNOPSIS
        Reads a named member from a pscustomobject or dictionary; $null when absent.
    #>
    param(
        $Object,

        [Parameter(Mandatory = $true)]
        [string]$Name
    )

    if ($null -eq $Object) {
        return $null
    }

    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) {
            return $Object[$Name]
        }

        return $null
    }

    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) {
        return $null
    }

    return $property.Value
}

function Get-SettingsMemberNames {
    param($Object)

    if ($null -eq $Object) {
        return @()
    }

    if ($Object -is [System.Collections.IDictionary]) {
        return @($Object.Keys | ForEach-Object { [string]$_ })
    }

    return @(
        $Object.PSObject.Properties |
            Where-Object { $_.MemberType -in @('NoteProperty', 'Property') } |
            ForEach-Object { [string]$_.Name }
    )
}

function Test-SettingsObjectValue {
    param($Value)

    return ($null -ne $Value) -and
        -not ($Value -is [string]) -and
        -not ($Value -is [ValueType]) -and
        -not ($Value -is [System.Collections.IEnumerable])
}

function Get-RepoUtilsSecretProvidersConfig {
    <#
    .SYNOPSIS
        Returns the secretProviders root from scriptSettings / engine context (throws when missing).
    #>
    param(
        [Parameter(Mandatory = $false)]
        $Settings
    )

    $config = Get-SettingsMemberValue -Object $Settings -Name 'secretProviders'
    if (-not (Test-SettingsObjectValue -Value $config)) {
        throw "scriptSettings.json must declare 'secretProviders' ({ secretScope, providers: { Vault, EnvVars } })."
    }

    return $config
}

function Get-RepoUtilsSecretProviderEntry {
    <#
    .SYNOPSIS
        Returns secretProviders.providers.<Key> (Vault or EnvVars).
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$Key,

        [Parameter(Mandatory = $false)]
        $Settings
    )

    if ($Key -cnotin @('Vault', 'EnvVars')) {
        throw "secretProvider '$Key' is not supported (use Vault or EnvVars)."
    }

    $config = Get-RepoUtilsSecretProvidersConfig -Settings $Settings
    $providers = Get-SettingsMemberValue -Object $config -Name 'providers'
    if (-not (Test-SettingsObjectValue -Value $providers)) {
        throw "secretProviders.providers is required (declare Vault and/or EnvVars)."
    }

    $entry = $null
    foreach ($name in (Get-SettingsMemberNames -Object $providers)) {
        if ([string]::Equals($name, $Key, [System.StringComparison]::Ordinal)) {
            $entry = Get-SettingsMemberValue -Object $providers -Name $name
            break
        }
    }

    if (-not (Test-SettingsObjectValue -Value $entry)) {
        throw "secretProviders.providers.$Key is not declared in scriptSettings.json."
    }

    return $entry
}

function Get-RepoUtilsSecretsEnvNames {
    <#
    .SYNOPSIS
        Reads declared pack environment variable names from secretProviders.providers.EnvVars.

    .DESCRIPTION
        EnvVars.sharedEnv is the org/shared pack variable (merged first); EnvVars.overlayEnv is
        the per-repo overlay (merged second). The same names are the Vault secret names when the
        Vault provider loads the packs.
    #>
    param(
        [Parameter(Mandatory = $false)]
        $Settings
    )

    $sharedName = ''
    $packName = ''
    $config = Get-SettingsMemberValue -Object $Settings -Name 'secretProviders'
    $providers = Get-SettingsMemberValue -Object $config -Name 'providers'
    $envVars = Get-SettingsMemberValue -Object $providers -Name 'EnvVars'
    if (Test-SettingsObjectValue -Value $envVars) {
        $sharedRaw = Get-SettingsMemberValue -Object $envVars -Name 'sharedEnv'
        $packRaw = Get-SettingsMemberValue -Object $envVars -Name 'overlayEnv'
        $sharedName = if ($null -eq $sharedRaw) { '' } else { ([string]$sharedRaw).Trim() }
        $packName = if ($null -eq $packRaw) { '' } else { ([string]$packRaw).Trim() }
    }

    if ([string]::IsNullOrWhiteSpace($sharedName) -or [string]::IsNullOrWhiteSpace($packName)) {
        throw "scriptSettings.json must declare secretProviders.providers.EnvVars.sharedEnv and overlayEnv (environment variable names, e.g. RepoUtilsSecretsShared / RepoUtilsSecrets)."
    }

    return [pscustomobject]@{
        SharedEnv = $sharedName
        PackEnv   = $packName
    }
}

function ConvertFrom-RepoUtilsSecretsPackJson {
    <#
    .SYNOPSIS
        Parses a RepoUtilsSecrets JSON object. Empty input is {}. Bare non-JSON throws.
    #>
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$Raw,

        [Parameter(Mandatory = $true)]
        [string]$SourceName
    )

    if ([string]::IsNullOrWhiteSpace($Raw)) {
        return [pscustomobject]@{}
    }

    $trimmed = $Raw.Trim()
    if (-not $trimmed.StartsWith('{')) {
        throw "${SourceName} must be a JSON object (RepoUtilsSecrets pack), not a bare string."
    }

    try {
        $parsed = $trimmed | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "${SourceName} is not valid JSON: $($_.Exception.Message)"
    }

    if ($null -eq $parsed -or $parsed -is [System.Collections.IEnumerable]) {
        throw "${SourceName} JSON must be an object."
    }

    return $parsed
}

function ConvertTo-OrdinalPropertyMap {
    param($Object)

    $map = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    if ($null -eq $Object) {
        return $map
    }

    if ($Object -is [System.Collections.IDictionary]) {
        foreach ($key in @($Object.Keys)) {
            $name = [string]$key
            if ([string]::IsNullOrWhiteSpace($name)) {
                continue
            }

            $map[$name] = $Object[$key]
        }

        return $map
    }

    foreach ($property in $Object.PSObject.Properties) {
        if ($property.MemberType -notin @('NoteProperty', 'Property')) {
            continue
        }

        $map[[string]$property.Name] = $property.Value
    }

    return $map
}

function ConvertFrom-OrdinalPropertyMap {
    param(
        [Parameter(Mandatory = $true)]
        [System.Collections.Generic.Dictionary[string, object]]$Map
    )

    $properties = [ordered]@{}
    foreach ($key in $Map.Keys) {
        $properties[$key] = $Map[$key]
    }

    return [pscustomobject]$properties
}

function Expand-RetiredContainerRegistryPackSlot {
    <#
    .SYNOPSIS
        Migration shim: promote ContainerRegistry.{Harbor|InCluster|...} string slots to top-level,
        then drop the nested map. Existing top-level keys win.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [System.Collections.Generic.Dictionary[string, object]]$Map,

        [Parameter(Mandatory = $true)]
        [string]$SourceName
    )

    if (-not $Map.ContainsKey('ContainerRegistry')) {
        return
    }

    $nested = $Map['ContainerRegistry']
    if ($null -eq $nested) {
        [void]$Map.Remove('ContainerRegistry')
        return
    }

    $nestedMap = ConvertTo-OrdinalPropertyMap -Object $nested
    foreach ($key in @($nestedMap.Keys)) {
        if (-not (Test-ContainerRegistryCatalogKey -Key $key)) {
            throw "RepoUtilsSecrets 'ContainerRegistry.$key' in $SourceName must be PascalCase."
        }

        $value = $nestedMap[$key]
        if (-not (($null -eq $value) -or ($value -is [string]) -or ($value -is [ValueType]))) {
            throw "RepoUtilsSecrets 'ContainerRegistry.$key' in $SourceName must be a Base64(user:pass) string."
        }

        if (-not $Map.ContainsKey($key)) {
            $Map[$key] = $value
        }
    }

    [void]$Map.Remove('ContainerRegistry')
}

function Assert-RepoUtilsSecretsPackScalarMap {
    <#
    .SYNOPSIS
        Pack slots are top-level scalars (token, Base64 credentials). Nested objects are rejected
        after expanding the retired ContainerRegistry map.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [System.Collections.Generic.Dictionary[string, object]]$Map,

        [Parameter(Mandatory = $true)]
        [string]$SourceName
    )

    Expand-RetiredContainerRegistryPackSlot -Map $Map -SourceName $SourceName

    foreach ($key in @($Map.Keys)) {
        if (-not (Test-ContainerRegistryCatalogKey -Key $key)) {
            throw "RepoUtilsSecrets pack key '$key' in $SourceName must be PascalCase (e.g. GitClone, Harbor, NuGet)."
        }

        $value = $Map[$key]
        $isScalar = ($null -eq $value) -or ($value -is [string]) -or ($value -is [ValueType])
        if ($isScalar) {
            continue
        }

        throw "RepoUtilsSecrets pack key '$key' in $SourceName must be a scalar string (nested objects are not supported; use top-level slots)."
    }
}

function Merge-RepoUtilsSecretsPackObjects {
    <#
    .SYNOPSIS
        Appsettings-style merge: org-pack first, slug overlay replaces by top-level slot name.
        Nested ContainerRegistry maps are flattened; other nested objects are rejected.
    #>
    param(
        $Base,
        $Overlay
    )

    $result = ConvertTo-OrdinalPropertyMap -Object $Base
    $overlayMap = ConvertTo-OrdinalPropertyMap -Object $Overlay
    Assert-RepoUtilsSecretsPackScalarMap -Map $result -SourceName 'shared pack'
    Assert-RepoUtilsSecretsPackScalarMap -Map $overlayMap -SourceName 'overlay pack'

    foreach ($key in @($overlayMap.Keys)) {
        $result[$key] = $overlayMap[$key]
    }

    return ConvertFrom-OrdinalPropertyMap -Map $result
}

function Get-MergedRepoUtilsSecretsPack {
    <#
    .SYNOPSIS
        Merges the EnvVars shared pack then overlay pack (names from secretProviders.providers.EnvVars).
    #>
    param(
        [Parameter(Mandatory = $false)]
        $Settings
    )

    $names = Get-RepoUtilsSecretsEnvNames -Settings $Settings
    $sharedRaw = Get-RepoUtilsEnvironmentVariable -Name $names.SharedEnv
    $packRaw = Get-RepoUtilsEnvironmentVariable -Name $names.PackEnv
    $sharedObject = ConvertFrom-RepoUtilsSecretsPackJson -Raw $sharedRaw -SourceName $names.SharedEnv
    $packObject = ConvertFrom-RepoUtilsSecretsPackJson -Raw $packRaw -SourceName $names.PackEnv
    return Merge-RepoUtilsSecretsPackObjects -Base $sharedObject -Overlay $packObject
}

function Get-RepoUtilsSecretSlot {
    <#
    .SYNOPSIS
        Reads a scalar pack slot (GitClone, Harbor, InCluster, NuGet, Npm, CosignKey, ...) after merge.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name,

        [Parameter(Mandatory = $false)]
        $Settings,

        [switch]$AllowMissing
    )

    if ([string]::IsNullOrWhiteSpace($Name) -or -not (Test-ContainerRegistryCatalogKey -Key $Name)) {
        throw "RepoUtilsSecrets slot '$Name' must be PascalCase (e.g. GitClone, NuGet, Harbor)."
    }

    $merged = Get-MergedRepoUtilsSecretsPack -Settings $Settings
    $match = $null
    foreach ($property in $merged.PSObject.Properties) {
        if ($property.MemberType -notin @('NoteProperty', 'Property')) {
            continue
        }

        if ([string]::Equals([string]$property.Name, $Name, [System.StringComparison]::Ordinal)) {
            $match = $property
            break
        }
    }

    if ($null -eq $match) {
        if ($AllowMissing) {
            return $null
        }

        throw "RepoUtilsSecrets slot '$Name' is missing after merging org-pack and slug-pack."
    }

    $value = $match.Value
    if ($value -is [string] -or $null -eq $value -or $value -is [ValueType]) {
        $text = if ($null -eq $value) { '' } else { [string]$value }
        if ([string]::IsNullOrWhiteSpace($text) -and -not $AllowMissing) {
            throw "RepoUtilsSecrets slot '$Name' is empty."
        }

        if ([string]::IsNullOrWhiteSpace($text)) {
            return $null
        }

        return $text
    }

    throw "RepoUtilsSecrets slot '$Name' must be a scalar string (nested objects are not supported)."
}

function Copy-RepoUtilsSecretsEnvNamesToContext {
    <#
    .SYNOPSIS
        Copies catalog roots (secretProviders, containerRegistries, nugetRegistries, npmRegistries)
        from scriptSettings onto the engine context so plugins can resolve secrets and registries.
    #>
    param(
        [Parameter(Mandatory = $true)]
        $Context,

        [Parameter(Mandatory = $false)]
        $Settings
    )

    if ($null -eq $Settings) {
        return $Context
    }

    foreach ($name in @('secretProviders', 'containerRegistries', 'nugetRegistries', 'npmRegistries')) {
        $value = Get-SettingsMemberValue -Object $Settings -Name $name
        if ($null -ne $value) {
            $Context | Add-Member -NotePropertyName $name -NotePropertyValue $value -Force
        }
    }

    return $Context
}

function Test-ContainerRegistryCatalogKey {
    <#
    .SYNOPSIS
        True when Key is PascalCase (Harbor, InCluster), matching env-slot / pack-slot names.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Key
    )

    return $Key -cmatch '^[A-Z][A-Za-z0-9]*$'
}

function Resolve-PluginSecretName {
    <#
    .SYNOPSIS
        Reads a plugin setting that names a RepoUtilsSecrets pack slot.

    .DESCRIPTION
        Settings such as githubSecret / cosignKeySecret / cosignKeyPasswordSecret hold the PascalCase
        pack slot to read (e.g. GitClone, CosignKey). They are not environment variable names and
        not registry catalog keys.

    .PARAMETER PluginSettings
        Plugin settings object from scriptSettings.json.

    .PARAMETER PropertyName
        Settings property that holds the pack slot name (e.g. 'githubSecret').

    .PARAMETER PluginDisplayName
        Plugin name used in required/validation errors.

    .PARAMETER Required
        Throw when the property is missing or blank.
    #>
    param(
        [Parameter(Mandatory = $true)]
        $PluginSettings,

        [Parameter(Mandatory = $true)]
        [string]$PropertyName,

        [Parameter(Mandatory = $false)]
        [string]$PluginDisplayName,

        [switch]$Required
    )

    $display = if ([string]::IsNullOrWhiteSpace($PluginDisplayName)) { 'Plugin' } else { $PluginDisplayName }
    $value = $null
    if ($null -ne $PluginSettings -and $PluginSettings.PSObject.Properties.Name -contains $PropertyName) {
        $raw = [string]$PluginSettings.$PropertyName
        if (-not [string]::IsNullOrWhiteSpace($raw)) {
            $value = $raw.Trim()
        }
    }

    if ([string]::IsNullOrWhiteSpace($value)) {
        if ($Required) {
            throw "$display requires '$PropertyName' (PascalCase pack slot, e.g. GitClone, CosignKey)."
        }

        return $null
    }

    if (-not (Test-ContainerRegistryCatalogKey -Key $value)) {
        throw "$display '$PropertyName' '$value' must be PascalCase (e.g. GitClone, CosignKey)."
    }

    return $value
}

function Resolve-PluginCatalogKey {
    <#
    .SYNOPSIS
        Reads a plugin setting that holds a PascalCase catalog key string (containerRegistry,
        nugetRegistry, npmRegistry, secretProvider).

    .DESCRIPTION
        The value must be a JSON string. Legacy nested objects (for example the old
        charts[].containerRegistry { registryUrl, ... } shape) are rejected with a clear error.
    #>
    param(
        [Parameter(Mandatory = $true)]
        $PluginSettings,

        [Parameter(Mandatory = $true)]
        [string]$PropertyName,

        [Parameter(Mandatory = $false)]
        [string]$PluginDisplayName,

        [switch]$Required
    )

    $display = if ([string]::IsNullOrWhiteSpace($PluginDisplayName)) { 'Plugin' } else { $PluginDisplayName }
    $raw = Get-SettingsMemberValue -Object $PluginSettings -Name $PropertyName
    if ($null -ne $raw -and -not ($raw -is [string])) {
        throw "$display '$PropertyName' must be a PascalCase key string (e.g. Harbor), not an object or array. Declare url and options under the matching root catalog (containerRegistries / nugetRegistries / npmRegistries / secretProviders)."
    }

    $value = if ($null -eq $raw) { '' } else { ([string]$raw).Trim() }
    if ([string]::IsNullOrWhiteSpace($value)) {
        if ($Required) {
            throw "$display requires '$PropertyName' (PascalCase catalog key, e.g. Harbor)."
        }

        return $null
    }

    if (-not (Test-ContainerRegistryCatalogKey -Key $value)) {
        throw "$display '$PropertyName' '$value' must be PascalCase (e.g. Harbor, InCluster, NuGet, Npm, Vault, EnvVars)."
    }

    return $value
}

function Resolve-PluginSecretProvider {
    <#
    .SYNOPSIS
        Reads plugin.secretProvider (Vault or EnvVars) and verifies it is declared under secretProviders.providers.
    #>
    param(
        [Parameter(Mandatory = $true)]
        $PluginSettings,

        [Parameter(Mandatory = $false)]
        $SharedSettings,

        [Parameter(Mandatory = $false)]
        [string]$PluginDisplayName,

        [switch]$Required
    )

    $key = Resolve-PluginCatalogKey -PluginSettings $PluginSettings -PropertyName 'secretProvider' -PluginDisplayName $PluginDisplayName -Required:$Required
    if ([string]::IsNullOrWhiteSpace($key)) {
        return $null
    }

    $display = if ([string]::IsNullOrWhiteSpace($PluginDisplayName)) { 'Plugin' } else { $PluginDisplayName }
    try {
        [void](Get-RepoUtilsSecretProviderEntry -Key $key -Settings $SharedSettings)
    }
    catch {
        throw "${display}: $($_.Exception.Message)"
    }

    return $key
}

function Resolve-SettingsCatalogEntry {
    <#
    .SYNOPSIS
        Resolves one registry entry from a root catalog in scriptSettings / engine context.

    .DESCRIPTION
        containerRegistries.registries.<Key> -> { url, chartsProject?, insecure? }
        nugetRegistries.registries.<Key>     -> { url }
        npmRegistries.registries.<Key>       -> { url }

        Key is the PascalCase catalog key and also the RepoUtilsSecrets pack slot name
        (Harbor, InCluster, NuGet, Npm). Matching is ordinal. Catalog entries never carry secrets.

    .OUTPUTS
        pscustomobject with CatalogName, Key, Url, ChartsProject, Insecure.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('containerRegistries', 'nugetRegistries', 'npmRegistries')]
        [string]$CatalogName,

        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Key,

        [Parameter(Mandatory = $true)]
        $Settings
    )

    if ([string]::IsNullOrWhiteSpace($Key) -or -not (Test-ContainerRegistryCatalogKey -Key $Key)) {
        throw "$CatalogName key '$Key' must be PascalCase (e.g. Harbor, InCluster, NuGet, Npm)."
    }

    $catalog = Get-SettingsMemberValue -Object $Settings -Name $CatalogName
    if (-not (Test-SettingsObjectValue -Value $catalog)) {
        throw "scriptSettings.json must declare '$CatalogName' ({ registries: { ${Key}: { url } } })."
    }

    foreach ($rootName in (Get-SettingsMemberNames -Object $catalog)) {
        if ($rootName -cne 'registries') {
            throw "$CatalogName.$rootName is not supported (only 'registries'). Catalog entries do not carry secrets; credentials are RepoUtilsSecrets pack slots named after the key."
        }
    }

    $registries = Get-SettingsMemberValue -Object $catalog -Name 'registries'
    if (-not (Test-SettingsObjectValue -Value $registries)) {
        throw "$CatalogName.registries is required."
    }

    $entry = $null
    foreach ($name in (Get-SettingsMemberNames -Object $registries)) {
        if ([string]::Equals($name, $Key, [System.StringComparison]::Ordinal)) {
            $entry = Get-SettingsMemberValue -Object $registries -Name $name
            break
        }
    }

    if (-not (Test-SettingsObjectValue -Value $entry)) {
        throw "$CatalogName.registries.$Key was not found (ordinal PascalCase match)."
    }

    $allowed = if ($CatalogName -eq 'containerRegistries') { @('url', 'chartsProject', 'insecure') } else { @('url') }
    foreach ($propertyName in (Get-SettingsMemberNames -Object $entry)) {
        if ($allowed -cnotcontains $propertyName) {
            throw "$CatalogName.registries.$Key.$propertyName is not supported (allowed: $($allowed -join ', '))."
        }
    }

    $url = [string](Get-SettingsMemberValue -Object $entry -Name 'url')
    $url = if ($null -eq $url) { '' } else { $url.Trim().TrimEnd('/') }
    if ([string]::IsNullOrWhiteSpace($url)) {
        throw "$CatalogName.registries.$Key.url is required."
    }

    $chartsProject = ''
    $insecure = $false
    if ($CatalogName -eq 'containerRegistries') {
        $chartsRaw = Get-SettingsMemberValue -Object $entry -Name 'chartsProject'
        if ($null -ne $chartsRaw -and -not [string]::IsNullOrWhiteSpace([string]$chartsRaw)) {
            $chartsProject = ([string]$chartsRaw).Trim().Trim('/').Replace('\', '/')
        }

        $insecureRaw = Get-SettingsMemberValue -Object $entry -Name 'insecure'
        if ($null -ne $insecureRaw -and "$insecureRaw" -ne '') {
            $insecure = [bool]$insecureRaw
        }
    }

    return [pscustomobject]@{
        CatalogName   = $CatalogName
        Key           = $Key
        Url           = $url
        ChartsProject = $chartsProject
        Insecure      = $insecure
    }
}

function Assert-RetiredContainerRegistrySettingsAbsent {
    <#
    .SYNOPSIS
        Throws when obsolete registry/secret/vault settings are present on a plugin or chart object.
    #>
    param(
        $Object,
        [Parameter(Mandatory = $true)]
        [string]$Context
    )

    if ($null -eq $Object) {
        return
    }

    $retired = [ordered]@{
        imagesCredentialsSecret           = 'declare containerRegistry (PascalCase key) and a root containerRegistries catalog'
        additionalImageRegistries         = 'declare containerRegistry per image / chart'
        additionalImageRegistryUrls       = 'declare containerRegistry per image / chart'
        additionalImagesCredentialsSecret = 'declare containerRegistry per image / chart'
        helmOciCredentialsSecret          = 'declare containerRegistry on the chart'
        useVault                          = 'set plugin secretProvider: "Vault" and declare secretProviders.providers.Vault'
        vaultOrganization                 = 'secretProviders.secretScope.organization'
        vaultApplication                  = 'secretProviders.secretScope.application'
        vaultConnectionSecret             = 'secretProviders.providers.Vault.apiKeyEnv'
        vaultRepoUtilsApplication         = 'secretProviders.secretScope.sharedApplication'
        repoUtilsSecretsShared            = 'secretProviders.providers.EnvVars.sharedEnv'
        repoUtilsSecrets                  = 'secretProviders.providers.EnvVars.overlayEnv'
        registryUrl                       = 'containerRegistries.registries.<Key>.url (select with containerRegistry)'
        helmRegistryUrl                   = 'containerRegistries.registries.<Key>.url (select with containerRegistry)'
        imagesRegistryUrl                 = 'containerRegistries.registries.<Key>.url (select per image with containerRegistry)'
        containerRegistryKey              = 'containerRegistry (PascalCase catalog key)'
        helmRegistryKey                   = 'containerRegistry (PascalCase catalog key)'
        containerRegistrySecret           = 'containerRegistry (the catalog key is also the pack slot, e.g. Harbor)'
        imagePullSecretName               = 'removed; pull secrets are named pull-{key} automatically (none for InCluster)'
        imageRegistries                   = 'images[] with containerRegistry per service'
        ociChartsProject                  = 'containerRegistries.registries.<Key>.chartsProject'
        ociRepository                     = 'containerRegistry + containerRegistries.registries.<Key>.chartsProject'
        npmSecret                         = 'npmRegistry (PascalCase key; the key is also the pack slot, e.g. Npm)'
        nugetSecret                       = 'nugetRegistry (PascalCase key; the key is also the pack slot, e.g. NuGet)'
        secret                            = 'catalog entries carry no secrets; credentials are top-level RepoUtilsSecrets slots'
        secrets                           = 'catalog entries carry no secrets; credentials are top-level RepoUtilsSecrets slots'
    }

    $present = Get-SettingsMemberNames -Object $Object
    foreach ($name in $retired.Keys) {
        if ($present -contains $name) {
            throw "${Context}: '$name' is not supported. Use $($retired[$name]). See README (Credentials) and CHANGELOG 2.0.0."
        }
    }
}

function ConvertFrom-RegistryCredentialPayload {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Payload,

        [Parameter(Mandatory = $true)]
        [string]$ContextName
    )

    try {
        $decoded = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Payload.Trim()))
    }
    catch {
        throw "Failed to decode '$ContextName' as Base64 (expected base64('username:password')): $($_.Exception.Message)"
    }

    $parts = $decoded -split ':', 2
    if ($parts.Count -ne 2 -or [string]::IsNullOrWhiteSpace($parts[0]) -or [string]::IsNullOrWhiteSpace($parts[1])) {
        throw "Decoded '$ContextName' must be in the form 'username:password'."
    }

    return @{ User = $parts[0]; Password = $parts[1] }
}

function Get-RegistryCredentialsFromRuntime {
    <#
    .SYNOPSIS
        Loads container-registry username/password from a top-level RepoUtilsSecrets pack slot.

    .DESCRIPTION
        The catalog key (Harbor, InCluster, ...) is the pack slot name. The slot value is
        Base64(username:password) after org-pack + slug-pack merge (ordinal PascalCase match).

    .PARAMETER Key
        PascalCase catalog key / pack slot (e.g. Harbor). Required.

    .PARAMETER SharedSettings
        Engine shared context (must declare secretProviders.providers.EnvVars).

    .OUTPUTS
        Hashtable with User and Password keys (decoded credential material).
    #>
    param(
        # Omitted arguments must throw. Mandatory prompts on an interactive host and stalls tests and release runs.
        [AllowEmptyString()]
        [string]$Key,

        [psobject]$SharedSettings
    )

    if ([string]::IsNullOrWhiteSpace($Key)) {
        throw "Pass -Key (PascalCase, e.g. Harbor) to select the registry credential pack slot."
    }

    if (-not (Test-ContainerRegistryCatalogKey -Key $Key)) {
        throw "Registry key '$Key' must be PascalCase (e.g. Harbor, InCluster)."
    }

    $payload = Get-RepoUtilsSecretSlot -Name $Key -Settings $SharedSettings
    return ConvertFrom-RegistryCredentialPayload -Payload $payload -ContextName $Key
}

function Resolve-EngineDirectoryFromSharedSettings {
    param(
        [Parameter(Mandatory = $true)]
        $SharedSettings
    )

    if ($SharedSettings.PSObject.Properties.Name -contains 'engineScriptDir' -and -not [string]::IsNullOrWhiteSpace([string]$SharedSettings.engineScriptDir)) {
        return [string]$SharedSettings.engineScriptDir
    }

    return [string]$SharedSettings.scriptDir
}

function Test-PluginSkipsRemoteMutation {
    param(
        [Parameter(Mandatory = $true)]
        $Plugin,

        [Parameter(Mandatory = $true)]
        [psobject]$SharedSettings
    )

    $engineDirectory = Resolve-EngineDirectoryFromSharedSettings -SharedSettings $SharedSettings
    if (-not (Test-PluginMutatesRemote -Plugin $Plugin -EngineDirectory $engineDirectory)) {
        return $false
    }

    return ($Plugin.PSObject.Properties.Name -contains 'dryRun' -and $null -ne $Plugin.dryRun -and [bool]$Plugin.dryRun)
}

function Test-IsPublishPlugin {
    param(
        [Parameter(Mandatory = $true)]
        $Plugin,

        [Parameter(Mandatory = $false)]
        [string]$EngineDirectory
    )

    return Test-PluginMutatesRemote -Plugin $Plugin -EngineDirectory $EngineDirectory
}

function Get-PluginSettingValue {
    param(
        [Parameter(Mandatory = $true)]
        [object[]]$Plugins,

        [Parameter(Mandatory = $true)]
        [string]$PropertyName
    )

    foreach ($plugin in $Plugins) {
        if ($null -eq $plugin -or [string]::IsNullOrWhiteSpace($plugin.name)) {
            continue
        }

        if (-not $plugin.PSObject.Properties[$PropertyName]) {
            continue
        }

        $value = $plugin.$PropertyName
        if ($null -eq $value) {
            continue
        }

        if ($value -is [string] -and [string]::IsNullOrWhiteSpace($value)) {
            continue
        }

        return $value
    }

    return $null
}

function Get-PluginPathListSetting {
    param(
        [Parameter(Mandatory = $true)]
        [object[]]$Plugins,

        [Parameter(Mandatory = $true)]
        [string]$PropertyName,

        [Parameter(Mandatory = $true)]
        [string]$BasePath
    )

    $rawPaths = @()
    $value = Get-PluginSettingValue -Plugins $Plugins -PropertyName $PropertyName

    if ($null -eq $value) {
        return @()
    }

    if ($value -is [System.Collections.IEnumerable] -and -not ($value -is [string])) {
        $rawPaths += $value
    }
    else {
        $rawPaths += $value
    }

    $resolvedPaths = @()
    foreach ($path in $rawPaths) {
        if ([string]::IsNullOrWhiteSpace([string]$path)) {
            continue
        }

        $resolvedPaths += [System.IO.Path]::GetFullPath((Join-Path $BasePath ([string]$path)))
    }

    return @($resolvedPaths)
}

function Get-PluginPathSetting {
    param(
        [Parameter(Mandatory = $true)]
        [object[]]$Plugins,

        [Parameter(Mandatory = $true)]
        [string]$PropertyName,

        [Parameter(Mandatory = $true)]
        [string]$BasePath
    )

    $value = Get-PluginSettingValue -Plugins $Plugins -PropertyName $PropertyName
    if ($null -eq $value -or [string]::IsNullOrWhiteSpace([string]$value)) {
        return $null
    }

    return [System.IO.Path]::GetFullPath((Join-Path $BasePath ([string]$value)))
}

function Get-ArchiveNamePattern {
    param(
        [Parameter(Mandatory = $true)]
        [object[]]$Plugins,

        [Parameter(Mandatory = $true)]
        [string]$CurrentBranch
    )

    foreach ($plugin in $Plugins) {
        if ($null -eq $plugin -or [string]::IsNullOrWhiteSpace($plugin.name)) {
            continue
        }

        if (-not $plugin.enabled) {
            continue
        }

        if (-not (Test-PluginAllowedOnBranch -Plugin $plugin -CurrentBranch $CurrentBranch)) {
            continue
        }

        if ($plugin.PSObject.Properties['zipNamePattern'] -and -not [string]::IsNullOrWhiteSpace([string]$plugin.zipNamePattern)) {
            return [string]$plugin.zipNamePattern
        }
    }

    return "release-{version}.zip"
}

function Resolve-PluginModulePath {
    param(
        [Parameter(Mandatory = $true)]
        $Plugin,

        [Parameter(Mandatory = $true)]
        [string]$EngineDirectory
    )

    $srcDir = Split-Path (Split-Path $EngineDirectory -Parent) -Parent
    $pluginsRoot = Join-Path $srcDir "plugins"
    $pluginFileName = "{0}.psm1" -f $Plugin.name
    $candidatePaths = [System.Collections.Generic.List[string]]::new()
    $candidatePaths.Add((Join-Path (Join-Path $EngineDirectory "custom") $pluginFileName))

    $preferredGroups = @('Platform', 'DotNet', 'Npm', 'Desktop')
    $candidatePaths.Add((Join-Path (Join-Path $pluginsRoot $preferredGroups[0]) $pluginFileName))

    if (Get-Command Get-ExtensionPluginModulePaths -ErrorAction SilentlyContinue) {
        foreach ($extensionPath in Get-ExtensionPluginModulePaths -PluginsRoot $pluginsRoot -PluginFileName $pluginFileName) {
            $candidatePaths.Add($extensionPath)
        }
    }

    foreach ($group in $preferredGroups[1..($preferredGroups.Count - 1)]) {
        $candidatePaths.Add((Join-Path (Join-Path $pluginsRoot $group) $pluginFileName))
    }

    $reservedPluginDirs = @($preferredGroups + @('Shared'))
    if (Test-Path -LiteralPath $pluginsRoot -PathType Container) {
        Get-ChildItem -LiteralPath $pluginsRoot -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -notin $reservedPluginDirs } |
            Sort-Object Name |
            ForEach-Object {
                $candidatePaths.Add((Join-Path $_.FullName $pluginFileName))
            }
    }

    foreach ($candidatePath in $candidatePaths) {
        if (Test-Path $candidatePath -PathType Leaf) {
            return $candidatePath
        }
    }

    return $candidatePaths[0]
}

function Test-PluginRunnable {
    param(
        [Parameter(Mandatory = $true)]
        $Plugin,

        [Parameter(Mandatory = $true)]
        [psobject]$SharedSettings,

        [Parameter(Mandatory = $true)]
        [string]$EngineDirectory,

        [Parameter(Mandatory = $false)]
        [bool]$WriteLogs = $true
    )

    if ($null -eq $Plugin -or [string]::IsNullOrWhiteSpace($Plugin.name)) {
        if ($WriteLogs) {
            Write-Log -Level "WARN" -Message "Skipping plugin entry with no name."
        }
        return $false
    }

    if (-not $Plugin.enabled) {
        if ($WriteLogs) {
            Write-Log -Level "WARN" -Message "Skipping plugin '$($Plugin.name)' (disabled)."
        }
        return $false
    }

    $pluginModulePath = Resolve-PluginModulePath -Plugin $Plugin -EngineDirectory $EngineDirectory
    if (-not (Test-Path $pluginModulePath -PathType Leaf)) {
        if ($WriteLogs) {
            Write-Log -Level "ERROR" -Message "Plugin module not found: $pluginModulePath"
        }
        return $false
    }

    return $true
}

function New-PluginInvocationSettings {
    param(
        [Parameter(Mandatory = $true)]
        $Plugin,

        [Parameter(Mandatory = $true)]
        [psobject]$SharedSettings
    )

    $properties = @{}
    foreach ($property in $Plugin.PSObject.Properties) {
        $properties[$property.Name] = $property.Value
    }

    $properties['context'] = $SharedSettings
    return [pscustomobject]$properties
}

function Invoke-ConfiguredPlugin {
    param(
        [Parameter(Mandatory = $true)]
        $Plugin,

        [Parameter(Mandatory = $true)]
        [psobject]$SharedSettings,

        [Parameter(Mandatory = $true)]
        [string]$EngineDirectory
    )

    if (-not (Test-PluginRunnable -Plugin $Plugin -SharedSettings $SharedSettings -EngineDirectory $EngineDirectory -WriteLogs:$true)) {
        if ($Plugin.enabled) {
            return $false
        }

        return $true
    }

    $metadata = Get-PluginMetadataObject -Plugin $Plugin -EngineDirectory $EngineDirectory
    if ($null -ne $metadata -and ($metadata.PSObject.Properties.Name -contains 'providesVersion') -and [bool]$metadata.providesVersion) {
        $versionAlreadySet = $false
        if (Get-Command Get-EngineState -ErrorAction SilentlyContinue) {
            $existingVersion = Get-EngineState -Context $SharedSettings -Name 'version' -ErrorAction SilentlyContinue
            $versionAlreadySet = -not [string]::IsNullOrWhiteSpace([string]$existingVersion)
        }
        elseif (($SharedSettings.PSObject.Properties.Name -contains 'version') -and -not [string]::IsNullOrWhiteSpace([string]$SharedSettings.version)) {
            $versionAlreadySet = $true
        }

        if ($versionAlreadySet) {
            Write-Log -Level "INFO" -Message "Skipping plugin '$($Plugin.name)' (version already resolved during New-EngineContext)."
            return $true
        }

        # Test engine (and other hosts) may not resolve version in New-EngineContext; run the plugin now.
    }

    if ((Test-IsPublishPlugin -Plugin $Plugin) -and ($SharedSettings.PSObject.Properties.Name -contains 'skipPublishPlugins') -and $SharedSettings.skipPublishPlugins) {
        Write-Log -Level "INFO" -Message "Skipping plugin '$($Plugin.name)' (ReleasePublishGuard suppressed publish)."
        return $true
    }

    if (-not (Test-PluginCompatible -Plugin $Plugin -EngineDirectory $EngineDirectory -WriteLogs:$true)) {
        return $true
    }

    $pluginModulePath = Resolve-PluginModulePath -Plugin $Plugin -EngineDirectory $EngineDirectory
    Write-Log -Level "STEP" -Message "Running plugin '$($Plugin.name)'..."

    # Sink plugin success-stream output to the host so it cannot pollute this
    # function's return value. Otherwise `return $false` after CLI stdout becomes
    # @("helm-line…", $false), which is truthy under `if (-not $result)` and
    # causes RELEASE COMPLETE / exit 0 after a failed plugin.
    try {
        $moduleInfo = Import-Module $pluginModulePath -Force -PassThru -ErrorAction Stop
        $invokeCommand = Get-Command -Name "Invoke-Plugin" -Module $moduleInfo.Name -ErrorAction Stop
        $pluginSettings = New-PluginInvocationSettings -Plugin $Plugin -SharedSettings $SharedSettings

        & $invokeCommand -Settings $pluginSettings | ForEach-Object { Write-Host $_ }
        Write-Log -Level "OK" -Message "  Plugin '$($Plugin.name)' completed."
        return $true
    }
    catch {
        Write-Log -Level "ERROR" -Message "  Plugin '$($Plugin.name)' failed: $($_.Exception.Message)"
        return $false
    }
}

Export-ModuleMember -Function Import-PluginDependency, Get-ConfiguredPlugins, Get-PluginStageLabel, Get-PluginBranches, Get-PluginMetadataObject, Test-PluginCompatible, Test-PluginMutatesRemote, Get-RepoUtilsEnvironmentVariable, Get-SettingsMemberValue, Get-SettingsMemberNames, Test-SettingsObjectValue, Get-RepoUtilsSecretProvidersConfig, Get-RepoUtilsSecretProviderEntry, Get-RepoUtilsSecretsEnvNames, ConvertFrom-RepoUtilsSecretsPackJson, Merge-RepoUtilsSecretsPackObjects, Get-MergedRepoUtilsSecretsPack, Get-RepoUtilsSecretSlot, Copy-RepoUtilsSecretsEnvNamesToContext, Resolve-PluginSecretName, Resolve-PluginCatalogKey, Resolve-PluginSecretProvider, Resolve-SettingsCatalogEntry, Test-ContainerRegistryCatalogKey, Assert-RetiredContainerRegistrySettingsAbsent, Get-RegistryCredentialsFromRuntime, Test-PluginSkipsRemoteMutation, Test-IsPublishPlugin, Get-PluginSettingValue, Get-PluginPathListSetting, Get-PluginPathSetting, Get-ArchiveNamePattern, Resolve-PluginModulePath, Test-PluginRunnable, New-PluginInvocationSettings, Invoke-ConfiguredPlugin
