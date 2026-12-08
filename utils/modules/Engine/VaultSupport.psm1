#requires -Version 7.0
#requires -PSEdition Core

function Get-RepoUtilsVaultProviderSettings {
    <#
    .SYNOPSIS
        Returns validated secretProviders.providers.Vault { url, apiKeyEnv }.
    #>
    param(
        [Parameter(Mandatory = $true)]
        $Settings
    )

    $entry = Get-RepoUtilsSecretProviderEntry -Key 'Vault' -Settings $Settings
    foreach ($name in (Get-SettingsMemberNames -Object $entry)) {
        if ($name -cnotin @('url', 'apiKeyEnv')) {
            throw "secretProviders.providers.Vault.$name is not supported (allowed: url, apiKeyEnv)."
        }
    }

    $url = [string](Get-SettingsMemberValue -Object $entry -Name 'url')
    $url = if ($null -eq $url) { '' } else { $url.Trim().TrimEnd('/') }
    if ([string]::IsNullOrWhiteSpace($url)) {
        throw "secretProviders.providers.Vault.url is required (Vault base address, e.g. http://172.16.0.14)."
    }

    $apiKeyEnv = [string](Get-SettingsMemberValue -Object $entry -Name 'apiKeyEnv')
    $apiKeyEnv = if ($null -eq $apiKeyEnv) { '' } else { $apiKeyEnv.Trim() }
    if ([string]::IsNullOrWhiteSpace($apiKeyEnv)) {
        throw "secretProviders.providers.Vault.apiKeyEnv is required (name of the environment variable that holds the Vault API key)."
    }

    if ($apiKeyEnv -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') {
        throw "secretProviders.providers.Vault.apiKeyEnv must be an environment variable name (got '$apiKeyEnv'). Put the Vault address in secretProviders.providers.Vault.url."
    }

    return [pscustomobject]@{
        Url       = $url
        ApiKeyEnv = $apiKeyEnv
    }
}

function Get-RepoUtilsVaultConnection {
    <#
    .SYNOPSIS
        Builds the Vault connection: url from providers.Vault.url, API key ONLY from env[apiKeyEnv].
    #>
    param(
        [Parameter(Mandatory = $true)]
        $Settings
    )

    $provider = Get-RepoUtilsVaultProviderSettings -Settings $Settings
    $apiKey = Get-RepoUtilsEnvironmentVariable -Name $provider.ApiKeyEnv
    if ([string]::IsNullOrWhiteSpace($apiKey)) {
        throw "Vault secretProvider is selected but environment variable '$($provider.ApiKeyEnv)' (secretProviders.providers.Vault.apiKeyEnv) is not set. It must contain the Vault API key only."
    }

    $apiKey = $apiKey.Trim()
    if ($apiKey.Contains('|')) {
        throw "Environment variable '$($provider.ApiKeyEnv)' must contain the Vault API key only. The 'baseAddress|apiKey' pipe format is no longer supported; set the address in secretProviders.providers.Vault.url."
    }

    return [pscustomobject]@{
        BaseAddress = $provider.Url
        ApiKey      = $apiKey
    }
}

function Get-RepoUtilsVaultScope {
    <#
    .SYNOPSIS
        Vault organization/application scope from secretProviders.secretScope.

    .DESCRIPTION
        MAKSIT_VAULT_ORGANIZATION / MAKSIT_VAULT_APPLICATION (Process env) override
        secretScope.organization / secretScope.application. sharedApplication always comes from settings.
    #>
    param(
        [Parameter(Mandatory = $true)]
        $Settings
    )

    $config = Get-RepoUtilsSecretProvidersConfig -Settings $Settings
    $scope = Get-SettingsMemberValue -Object $config -Name 'secretScope'
    if (-not (Test-SettingsObjectValue -Value $scope)) {
        throw "secretProviders.secretScope is required for the Vault provider ({ organization, sharedApplication, application })."
    }

    foreach ($name in (Get-SettingsMemberNames -Object $scope)) {
        if ($name -cnotin @('organization', 'sharedApplication', 'application')) {
            throw "secretProviders.secretScope.$name is not supported (allowed: organization, sharedApplication, application)."
        }
    }

    $organization = [Environment]::GetEnvironmentVariable('MAKSIT_VAULT_ORGANIZATION')
    if ([string]::IsNullOrWhiteSpace($organization)) {
        $organization = [string](Get-SettingsMemberValue -Object $scope -Name 'organization')
    }

    $application = [Environment]::GetEnvironmentVariable('MAKSIT_VAULT_APPLICATION')
    if ([string]::IsNullOrWhiteSpace($application)) {
        $application = [string](Get-SettingsMemberValue -Object $scope -Name 'application')
    }

    $sharedApplication = [string](Get-SettingsMemberValue -Object $scope -Name 'sharedApplication')

    $organization = if ($null -eq $organization) { '' } else { $organization.Trim() }
    $application = if ($null -eq $application) { '' } else { $application.Trim() }
    $sharedApplication = if ($null -eq $sharedApplication) { '' } else { $sharedApplication.Trim() }

    if ([string]::IsNullOrWhiteSpace($organization) -or [string]::IsNullOrWhiteSpace($application)) {
        throw "Vault organization/application are not set. Set secretProviders.secretScope.organization/application in scriptSettings.json or MAKSIT_VAULT_ORGANIZATION / MAKSIT_VAULT_APPLICATION."
    }

    if ([string]::IsNullOrWhiteSpace($sharedApplication)) {
        throw "secretProviders.secretScope.sharedApplication is required for the Vault provider (Vault application for the org-pack, e.g. Shared)."
    }

    return [pscustomobject]@{
        Organization      = $organization
        Application       = $application
        SharedApplication = $sharedApplication
    }
}

function Get-VaultNameFilterExpression {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name
    )

    $escaped = $Name.Replace('\', '\\').Replace('"', '\"')
    return "Name == `"$escaped`""
}

function Import-RepoUtilsVaultClientModule {
    $modulePath = [Environment]::GetEnvironmentVariable('MAKSIT_VAULT_MODULE_PATH')
    if (-not [string]::IsNullOrWhiteSpace($modulePath)) {
        Import-Module $modulePath -Force -ErrorAction Stop
        return
    }

    if (Get-Command Connect-Vault -ErrorAction SilentlyContinue) {
        return
    }

    Import-Module 'MaksIT.Vault.Client.PowerShell' -ErrorAction SilentlyContinue
}

function Find-RepoUtilsVaultSecretMatch {
    param(
        [Parameter(Mandatory = $true)]
        [string]$OrganizationName,

        [Parameter(Mandatory = $true)]
        [string]$ApplicationName,

        [Parameter(Mandatory = $true)]
        [string]$SecretName,

        [Parameter(Mandatory = $true)]
        [pscustomobject]$Connection,

        [Parameter(Mandatory = $true)]
        [ValidateSet('Cmdlet', 'Rest')]
        [string]$Mode
    )

    $orgFilter = Get-VaultNameFilterExpression -Name $OrganizationName
    $appFilter = Get-VaultNameFilterExpression -Name $ApplicationName
    $pageNumber = 1

    while ($true) {
        $items = @()
        $hasNext = $false

        if ($Mode -eq 'Cmdlet') {
            $response = Search-VaultSecrets -PageNumber $pageNumber -PageSize 100 `
                -OrganizationFilters $orgFilter -ApplicationFilters $appFilter
            if ($null -ne $response -and $null -ne $response.Items) {
                $items = @($response.Items)
            }
            if ($null -ne $response) {
                $hasNext = [bool]$response.HasNextPage
            }
        }
        else {
            $body = @{
                pageNumber          = $pageNumber
                pageSize            = 100
                organizationFilters = $orgFilter
                applicationFilters  = $appFilter
            } | ConvertTo-Json -Compress
            $uri = "$($Connection.BaseAddress)/api/vault/secrets"
            $headers = @{ 'X-API-KEY' = $Connection.ApiKey }
            $response = Invoke-RestMethod -Method Post -Uri $uri -Headers $headers -ContentType 'application/json' -Body $body
            if ($null -ne $response.items) {
                $items = @($response.items)
            }
            elseif ($null -ne $response.Items) {
                $items = @($response.Items)
            }
            $hasNext = [bool]($response.hasNextPage)
            if (-not $hasNext) {
                $hasNext = [bool]($response.HasNextPage)
            }
        }

        foreach ($item in $items) {
            $itemName = [string]$(if ($item.PSObject.Properties.Name -contains 'Name') { $item.Name } else { $item.name })
            if ([string]::Equals($itemName, $SecretName, [System.StringComparison]::Ordinal)) {
                return $item
            }
        }

        if (-not $hasNext) {
            break
        }

        $pageNumber++
    }

    return $null
}

function Get-RepoUtilsVaultSecretValue {
    param(
        [Parameter(Mandatory = $true)]
        $Match,

        [Parameter(Mandatory = $true)]
        [pscustomobject]$Connection,

        [Parameter(Mandatory = $true)]
        [ValidateSet('Cmdlet', 'Rest')]
        [string]$Mode
    )

    $organizationId = if ($Match.PSObject.Properties.Name -contains 'OrganizationId') { $Match.OrganizationId } else { $Match.organizationId }
    $applicationId = if ($Match.PSObject.Properties.Name -contains 'ApplicationId') { $Match.ApplicationId } else { $Match.applicationId }
    $secretId = if ($Match.PSObject.Properties.Name -contains 'Id') { $Match.Id } else { $Match.id }

    if ($Mode -eq 'Cmdlet') {
        $version = Get-VaultSecret -OrganizationId $organizationId -ApplicationId $applicationId -SecretId $secretId -SecretVersion 'current'
        if ($null -eq $version -or [string]::IsNullOrWhiteSpace([string]$version.Value)) {
            return $null
        }
        return [string]$version.Value
    }

    $uri = "$($Connection.BaseAddress)/api/vault/organization/$organizationId/application/$applicationId/secret/$secretId" +
        '?secretVersion=current'
    $headers = @{ 'X-API-KEY' = $Connection.ApiKey }
    $version = Invoke-RestMethod -Method Get -Uri $uri -Headers $headers
    $value = if ($version.PSObject.Properties.Name -contains 'Value') { $version.Value } else { $version.value }
    if ([string]::IsNullOrWhiteSpace([string]$value)) {
        return $null
    }
    return [string]$value
}

function Resolve-RepoUtilsVaultSecretValue {
    param(
        [Parameter(Mandatory = $true)]
        [string]$OrganizationName,

        [Parameter(Mandatory = $true)]
        [string]$ApplicationName,

        [Parameter(Mandatory = $true)]
        [string]$SecretName,

        [Parameter(Mandatory = $true)]
        [pscustomobject]$Connection,

        [Parameter(Mandatory = $true)]
        [string]$Mode
    )

    $match = Find-RepoUtilsVaultSecretMatch `
        -OrganizationName $OrganizationName `
        -ApplicationName $ApplicationName `
        -SecretName $SecretName `
        -Connection $Connection `
        -Mode $Mode
    if ($null -eq $match) {
        return $null
    }

    $value = Get-RepoUtilsVaultSecretValue -Match $match -Connection $Connection -Mode $Mode
    if ([string]::IsNullOrWhiteSpace($value)) {
        return $null
    }

    Write-Log -Level 'INFO' -Message "Resolved Vault secret '$SecretName' from $OrganizationName/$ApplicationName"
    return $value
}

function Get-RepoUtilsEnabledSecretProviderKeys {
    <#
    .SYNOPSIS
        Distinct secretProvider keys (Vault / EnvVars) declared on enabled plugins.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [object[]]$Plugins,

        [Parameter(Mandatory = $true)]
        $Settings
    )

    $keys = [System.Collections.Generic.List[string]]::new()
    foreach ($plugin in @($Plugins)) {
        if ($null -eq $plugin -or -not [bool](Get-SettingsMemberValue -Object $plugin -Name 'enabled')) {
            continue
        }

        $display = [string](Get-SettingsMemberValue -Object $plugin -Name 'name')
        $key = Resolve-PluginSecretProvider -PluginSettings $plugin -SharedSettings $Settings -PluginDisplayName $display
        if (-not [string]::IsNullOrWhiteSpace($key) -and -not $keys.Contains($key)) {
            [void]$keys.Add($key)
        }
    }

    return @($keys)
}

function Initialize-RepoUtilsVaultSecrets {
    <#
    .SYNOPSIS
        Ensures the RepoUtilsSecrets packs are available in Process env before plugins run.

    .DESCRIPTION
        1. Rejects legacy root keys early.
        2. If both EnvVars pack variables are already set on Process: validate JSON and return (CICD).
        3. If any enabled plugin selects secretProvider Vault: fetch packs from Vault using
           providers.Vault.url and env[apiKeyEnv] (API key only); scope from secretScope
           (MAKSIT_VAULT_ORGANIZATION / MAKSIT_VAULT_APPLICATION override).
        4. Otherwise use the EnvVars provider: both packs must exist on Process/User/Machine.
    #>
    param(
        [Parameter(Mandatory = $true)]
        $Settings,

        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        $Plugins
    )

    if (Get-Command Assert-RepoUtilsLegacyRootSettingsAbsent -ErrorAction SilentlyContinue) {
        Assert-RepoUtilsLegacyRootSettingsAbsent -Settings $Settings
    }

    foreach ($plugin in @($Plugins)) {
        if ($null -ne $plugin -and [bool](Get-SettingsMemberValue -Object $plugin -Name 'enabled')) {
            Assert-RetiredContainerRegistrySettingsAbsent -Object $plugin -Context "Plugin '$(Get-SettingsMemberValue -Object $plugin -Name 'name')'"
        }
    }

    $names = Get-RepoUtilsSecretsEnvNames -Settings $Settings
    $sharedRaw = [Environment]::GetEnvironmentVariable($names.SharedEnv, 'Process')
    $packRaw = [Environment]::GetEnvironmentVariable($names.PackEnv, 'Process')
    $sharedPresent = -not [string]::IsNullOrWhiteSpace($sharedRaw)
    $packPresent = -not [string]::IsNullOrWhiteSpace($packRaw)
    if ($sharedPresent -and $packPresent) {
        [void](ConvertFrom-RepoUtilsSecretsPackJson -Raw $sharedRaw -SourceName $names.SharedEnv)
        [void](ConvertFrom-RepoUtilsSecretsPackJson -Raw $packRaw -SourceName $names.PackEnv)
        Write-Log -Level 'INFO' -Message "Secret packs: env vars '$($names.SharedEnv)' and '$($names.PackEnv)' already set on Process; skipping provider fetch."
        return
    }

    $providerKeys = @(Get-RepoUtilsEnabledSecretProviderKeys -Plugins @($Plugins) -Settings $Settings)
    if ($providerKeys -notcontains 'Vault') {
        $sharedAny = Get-RepoUtilsEnvironmentVariable -Name $names.SharedEnv
        $packAny = Get-RepoUtilsEnvironmentVariable -Name $names.PackEnv
        $missing = @()
        if ([string]::IsNullOrWhiteSpace($sharedAny)) { $missing += $names.SharedEnv }
        if ([string]::IsNullOrWhiteSpace($packAny)) { $missing += $names.PackEnv }
        if ($missing.Count -gt 0) {
            throw "EnvVars secretProvider requires RepoUtilsSecrets packs in the environment (Process, User, or Machine). Missing: $($missing -join ', '). Set them to JSON objects (use {} for an empty pack) or select secretProvider 'Vault' on the plugins."
        }

        [void](ConvertFrom-RepoUtilsSecretsPackJson -Raw $sharedAny -SourceName $names.SharedEnv)
        [void](ConvertFrom-RepoUtilsSecretsPackJson -Raw $packAny -SourceName $names.PackEnv)
        Write-Log -Level 'INFO' -Message "Secret packs: EnvVars provider ('$($names.SharedEnv)' + '$($names.PackEnv)')."
        return
    }

    $connection = Get-RepoUtilsVaultConnection -Settings $Settings
    $scope = Get-RepoUtilsVaultScope -Settings $Settings

    Write-Log -Level 'INFO' -Message "Vault provider: loading RepoUtilsSecrets packs for $($scope.Organization)/$($scope.SharedApplication) and $($scope.Organization)/$($scope.Application)"

    $mode = 'Rest'
    try {
        Import-RepoUtilsVaultClientModule
        if (Get-Command Connect-Vault -ErrorAction SilentlyContinue) {
            Connect-Vault -BaseAddress $connection.BaseAddress -ApiKey $connection.ApiKey
            $mode = 'Cmdlet'
            Write-Log -Level 'INFO' -Message 'Connected to Vault with MaksIT.Vault.Client.PowerShell'
        }
        else {
            Write-Log -Level 'INFO' -Message 'MaksIT.Vault.Client.PowerShell not found; using Vault HTTP API'
        }
    }
    catch {
        Write-Log -Level 'INFO' -Message "Vault PowerShell module not loaded ($($_.Exception.Message)); using Vault HTTP API"
        $mode = 'Rest'
    }

    if (-not $sharedPresent) {
        $sharedValue = Resolve-RepoUtilsVaultSecretValue `
            -OrganizationName $scope.Organization `
            -ApplicationName $scope.SharedApplication `
            -SecretName $names.SharedEnv `
            -Connection $connection `
            -Mode $mode
        if ([string]::IsNullOrWhiteSpace($sharedValue)) {
            $sharedValue = '{}'
            Write-Log -Level 'INFO' -Message "Vault secret '$($names.SharedEnv)' was not found for $($scope.Organization)/$($scope.SharedApplication); using empty org-pack."
        }

        [Environment]::SetEnvironmentVariable($names.SharedEnv, $sharedValue, 'Process')
    }

    if (-not $packPresent) {
        $packValue = Resolve-RepoUtilsVaultSecretValue `
            -OrganizationName $scope.Organization `
            -ApplicationName $scope.Application `
            -SecretName $names.PackEnv `
            -Connection $connection `
            -Mode $mode
        if ([string]::IsNullOrWhiteSpace($packValue)) {
            $packValue = '{}'
            Write-Log -Level 'INFO' -Message "Vault secret '$($names.PackEnv)' was not found for $($scope.Organization)/$($scope.Application); using empty slug-pack."
        }

        [Environment]::SetEnvironmentVariable($names.PackEnv, $packValue, 'Process')
    }
}

Export-ModuleMember -Function @(
    'Get-RepoUtilsVaultProviderSettings',
    'Get-RepoUtilsVaultConnection',
    'Get-RepoUtilsVaultScope',
    'Get-RepoUtilsEnabledSecretProviderKeys',
    'Initialize-RepoUtilsVaultSecrets'
)
