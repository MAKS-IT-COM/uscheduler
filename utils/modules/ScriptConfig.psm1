#requires -Version 7.0
#requires -PSEdition Core

function Remove-JsonCommentsFromText {
    <#
    .SYNOPSIS
        Strips // line comments and /* block comments */ outside of JSON string literals.

    .DESCRIPTION
        scriptSettings.json is JSONC: comments are allowed, trailing commas are not.
        String contents (including URLs such as http://host) are never touched.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Text
    )

    $builder = [System.Text.StringBuilder]::new($Text.Length)
    $length = $Text.Length
    $index = 0
    $inString = $false

    while ($index -lt $length) {
        $char = $Text[$index]

        if ($inString) {
            [void]$builder.Append($char)
            if ($char -eq '\' -and ($index + 1) -lt $length) {
                $index++
                [void]$builder.Append($Text[$index])
            }
            elseif ($char -eq '"') {
                $inString = $false
            }

            $index++
            continue
        }

        if ($char -eq '"') {
            $inString = $true
            [void]$builder.Append($char)
            $index++
            continue
        }

        if ($char -eq '/' -and ($index + 1) -lt $length) {
            $next = $Text[$index + 1]
            if ($next -eq '/') {
                $index += 2
                while ($index -lt $length -and $Text[$index] -ne "`n" -and $Text[$index] -ne "`r") {
                    $index++
                }

                continue
            }

            if ($next -eq '*') {
                $index += 2
                while ($index -lt $length -and -not ($Text[$index] -eq '*' -and ($index + 1) -lt $length -and $Text[$index + 1] -eq '/')) {
                    # Keep line breaks so parse errors still report sensible line numbers.
                    if ($Text[$index] -eq "`n") {
                        [void]$builder.Append("`n")
                    }

                    $index++
                }

                if ($index -ge $length) {
                    throw "scriptSettings JSONC: unterminated /* comment."
                }

                $index += 2
                continue
            }
        }

        [void]$builder.Append($char)
        $index++
    }

    return $builder.ToString()
}

function ConvertFrom-ScriptSettingsJson {
    <#
    .SYNOPSIS
        Parses scriptSettings JSON text (JSONC comments allowed) and rejects legacy root keys.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Raw,

        [Parameter(Mandatory = $false)]
        [string]$SourceName = 'scriptSettings.json'
    )

    $stripped = Remove-JsonCommentsFromText -Text $Raw
    try {
        $settings = $stripped | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "${SourceName} is not valid JSON/JSONC: $($_.Exception.Message)"
    }

    if ($null -eq $settings) {
        throw "${SourceName} is empty."
    }

    Assert-RepoUtilsLegacyRootSettingsAbsent -Settings $settings -SourceName $SourceName
    return $settings
}

function Read-ScriptSettingsFile {
    <#
    .SYNOPSIS
        Reads a scriptSettings JSON/JSONC file from disk.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Settings file not found: $Path"
    }

    return ConvertFrom-ScriptSettingsJson -Raw (Get-Content -LiteralPath $Path -Raw) -SourceName $Path
}

function Assert-RepoUtilsLegacyRootSettingsAbsent {
    <#
    .SYNOPSIS
        Throws when scriptSettings still uses pre-catalog root keys (useVault, repoUtilsSecrets, ...).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        $Settings,

        [Parameter(Mandatory = $false)]
        [string]$SourceName = 'scriptSettings.json'
    )

    if ($null -eq $Settings) {
        return
    }

    $legacy = @{
        useVault                  = 'secretProviders.providers.Vault (plugins opt in with secretProvider: "Vault")'
        vaultOrganization         = 'secretProviders.secretScope.organization'
        vaultApplication          = 'secretProviders.secretScope.application'
        vaultConnectionSecret     = 'secretProviders.providers.Vault.apiKeyEnv'
        vaultRepoUtilsApplication = 'secretProviders.secretScope.sharedApplication'
        repoUtilsSecretsShared    = 'secretProviders.providers.EnvVars.sharedEnv'
        repoUtilsSecrets          = 'secretProviders.providers.EnvVars.overlayEnv'
    }

    $names = @()
    if ($Settings -is [System.Collections.IDictionary]) {
        $names = @($Settings.Keys | ForEach-Object { [string]$_ })
    }
    else {
        $names = @($Settings.PSObject.Properties | ForEach-Object { [string]$_.Name })
    }

    foreach ($name in $legacy.Keys) {
        if ($names -contains $name) {
            throw "${SourceName}: root key '$name' is no longer supported. Use $($legacy[$name]). See README (Credentials) and CHANGELOG 2.0.0."
        }
    }
}

function Get-ScriptSettings {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ScriptDir,

        [Parameter(Mandatory = $false)]
        [string]$SettingsFileName = 'scriptSettings.json'
    )

    $settingsPath = Join-Path $ScriptDir $SettingsFileName
    return Read-ScriptSettingsFile -Path $settingsPath
}

function Assert-Command {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Command
    )

    if (-not (Get-Command $Command -ErrorAction SilentlyContinue)) {
        throw "Required command '$Command' is missing. Aborting."
    }
}

Export-ModuleMember -Function Get-ScriptSettings, Assert-Command, Remove-JsonCommentsFromText, ConvertFrom-ScriptSettingsJson, Read-ScriptSettingsFile, Assert-RepoUtilsLegacyRootSettingsAbsent
