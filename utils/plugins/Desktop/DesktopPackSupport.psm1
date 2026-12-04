#requires -Version 7.0
#requires -PSEdition Core

<#
.SYNOPSIS
    Helpers for Community desktop pack plugins (Windows MSI, Store MSIX, Linux Flatpak).
#>

function ConvertTo-WixIdentifier {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Value,

        [Parameter(Mandatory = $false)]
        [string]$Prefix = 'id'
    )

    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Value)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = [System.BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '')
    }
    finally {
        $sha.Dispose()
    }

    return ($Prefix + $hash.Substring(0, 16))
}

function Get-DesktopInstallFolderName {
    param(
        [Parameter(Mandatory = $true)]
        [string]$AppName,

        [Parameter(Mandatory = $false)]
        [string]$Manufacturer,

        [Parameter(Mandatory = $false)]
        [string]$InstallFolderName
    )

    if (-not [string]::IsNullOrWhiteSpace($InstallFolderName)) {
        return $InstallFolderName.Trim()
    }

    $name = $AppName.Trim()
    $mfr = if ([string]::IsNullOrWhiteSpace($Manufacturer)) { '' } else { $Manufacturer.Trim() }
    if ($mfr.Length -gt 0 -and $name.StartsWith($mfr, [System.StringComparison]::OrdinalIgnoreCase)) {
        $rest = $name.Substring($mfr.Length).TrimStart([char[]]@(' ', '-', '.'))
        if (-not [string]::IsNullOrWhiteSpace($rest)) {
            return $rest
        }
    }

    return $name
}

function Get-WixArchitectureFromRuntimeIdentifier {
    param(
        [Parameter(Mandatory = $false)]
        [string]$RuntimeIdentifier = ''
    )

    $rid = [string]$RuntimeIdentifier
    if ($rid -match '(?i)arm64') {
        return 'arm64'
    }

    if ($rid -match '(?i)(^|-)x86($|-)') {
        return 'x86'
    }

    return 'x64'
}

function Get-WixPerMachineProgramFilesFolderId {
    param(
        [Parameter(Mandatory = $false)]
        [string]$Architecture = 'x64'
    )

    if ($Architecture -eq 'x86') {
        return 'ProgramFilesFolder'
    }

    return 'ProgramFiles64Folder'
}

function Get-MsiProductVersion {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Version
    )

    $numeric = $Version
    $plusIndex = $numeric.IndexOf('+')
    if ($plusIndex -ge 0) {
        $numeric = $numeric.Substring(0, $plusIndex)
    }

    $hyphenIndex = $numeric.IndexOf('-')
    if ($hyphenIndex -ge 0) {
        $numeric = $numeric.Substring(0, $hyphenIndex)
    }

    $parts = @($numeric.Split('.') | Where-Object { $_ -match '^\d+$' })
    if ($parts.Count -lt 2) {
        throw "Cannot derive an MSI ProductVersion from '$Version'. Expected semver with at least major.minor."
    }

    while ($parts.Count -lt 3) {
        $parts += '0'
    }

    if ($parts.Count -gt 4) {
        $parts = $parts[0..3]
    }

    return ($parts -join '.')
}

function Get-PluginPropertyValue {
    param(
        [Parameter(Mandatory = $true)]
        $PluginSettings,

        [Parameter(Mandatory = $true)]
        [string]$Name,

        [Parameter(Mandatory = $false)]
        $Default = $null
    )

    if ($PluginSettings.PSObject.Properties[$Name] -and $null -ne $PluginSettings.$Name) {
        $value = $PluginSettings.$Name
        if ($value -is [string] -and [string]::IsNullOrWhiteSpace($value)) {
            return $Default
        }

        return $value
    }

    return $Default
}

function Resolve-DesktopPublishDirectory {
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$Context,

        [Parameter(Mandatory = $true)]
        [string]$RuntimeIdentifier,

        [Parameter(Mandatory = $false)]
        [string]$PublishDir,

        [Parameter(Mandatory = $false)]
        [string]$ScriptDir
    )

    if (-not [string]::IsNullOrWhiteSpace($PublishDir)) {
        $resolved = $PublishDir
        if (-not [System.IO.Path]::IsPathRooted($resolved) -and -not [string]::IsNullOrWhiteSpace($ScriptDir)) {
            $resolved = [System.IO.Path]::GetFullPath((Join-Path $ScriptDir $PublishDir))
        }

        if (-not (Test-Path -LiteralPath $resolved -PathType Container)) {
            throw "Desktop publish directory not found: $resolved"
        }

        return $resolved
    }

    $outputs = @(Get-EngineFact -Context $Context -Namespace 'dotnet' -Name 'publishOutputs' -Default @())
    if ($outputs.Count -gt 0) {
        $exact = @(
            $outputs |
                Where-Object { [string]$_.runtimeIdentifier -eq $RuntimeIdentifier }
        )
        if ($exact.Count -gt 0) {
            return [string]$exact[0].directory
        }

        $family = $RuntimeIdentifier.Split('-')[0]
        if (-not [string]::IsNullOrWhiteSpace($family)) {
            $matchedFamily = @(
                $outputs |
                    Where-Object { ([string]$_.runtimeIdentifier).StartsWith("$family-", [System.StringComparison]::OrdinalIgnoreCase) }
            )
            if ($matchedFamily.Count -gt 0) {
                return [string]$matchedFamily[0].directory
            }
        }
    }

    $archiveInputs = @(Get-EngineFact -Context $Context -Namespace 'release' -Name 'archiveInputs' -Default @() -LegacyProperty @('releaseArchiveInputs'))
    $dirs = @(
        $archiveInputs |
            Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) -and (Test-Path -LiteralPath ([string]$_) -PathType Container) }
    )
    if ($dirs.Count -eq 1) {
        return [string]$dirs[0]
    }

    throw "Could not resolve a '$RuntimeIdentifier' publish directory. Run DotNetPublish with runtimeIdentifiers (or set publishDir)."
}

function Merge-DesktopPublishDirectories {
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$Context,

        [Parameter(Mandatory = $true)]
        [string]$RuntimeIdentifier,

        [Parameter(Mandatory = $true)]
        [string]$Destination,

        [Parameter(Mandatory = $false)]
        [string[]]$ProjectNames = @()
    )

    $outputs = @(Get-EngineFact -Context $Context -Namespace 'dotnet' -Name 'publishOutputs' -Default @())
    if ($outputs.Count -eq 0) {
        throw "Merge-DesktopPublishDirectories requires DotNetPublish publishOutputs."
    }

    $wanted = @(
        $ProjectNames |
            ForEach-Object { [string]$_ } |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    )

    $selected = @(
        $outputs |
            Where-Object {
                $rid = [string]$_.runtimeIdentifier
                if ($rid -ne $RuntimeIdentifier) {
                    return $false
                }

                if ($wanted.Count -eq 0) {
                    return $true
                }

                $name = [string]$_.projectName
                return $wanted -contains $name
            }
    )

    if ($selected.Count -eq 0) {
        $hint = if ($wanted.Count -gt 0) { " projects [$($wanted -join ', ')]" } else { '' }
        throw "No publishOutputs matched runtime '$RuntimeIdentifier'$hint."
    }

    if (Test-Path -LiteralPath $Destination) {
        Remove-Item -LiteralPath $Destination -Recurse -Force
    }

    New-Item -ItemType Directory -Path $Destination | Out-Null

    foreach ($output in $selected) {
        $source = [string]$output.directory
        if (-not (Test-Path -LiteralPath $source -PathType Container)) {
            throw "Publish directory missing for $($output.projectName): $source"
        }

        Copy-Item -Path (Join-Path $source '*') -Destination $Destination -Recurse -Force
    }

    return $Destination
}

function Resolve-DesktopExecutablePath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$PublishDirectory,

        [Parameter(Mandatory = $false)]
        [string]$ExecutableName,

        [Parameter(Mandatory = $false)]
        [switch]$Windows
    )

    if (-not [string]::IsNullOrWhiteSpace($ExecutableName)) {
        $direct = Join-Path $PublishDirectory $ExecutableName
        if (Test-Path -LiteralPath $direct -PathType Leaf) {
            return $direct
        }

        $withExe = Join-Path $PublishDirectory ($ExecutableName + '.exe')
        if ($Windows -and (Test-Path -LiteralPath $withExe -PathType Leaf)) {
            return $withExe
        }

        throw "Executable '$ExecutableName' was not found in: $PublishDirectory"
    }

    $candidates = @()
    if ($Windows) {
        $candidates = @(Get-ChildItem -LiteralPath $PublishDirectory -File -Filter '*.exe' | Where-Object { $_.Name -notin @('createdump.exe') })
    }
    else {
        $candidates = @(
            Get-ChildItem -LiteralPath $PublishDirectory -File |
                Where-Object { [string]::IsNullOrWhiteSpace($_.Extension) }
        )
    }

    if ($candidates.Count -eq 1) {
        return $candidates[0].FullName
    }

    if ($candidates.Count -gt 1) {
        throw "Multiple executables found in '$PublishDirectory'. Set executableName."
    }

    throw "No executable found in '$PublishDirectory'. Set executableName."
}

function New-WixPackageXml {
    param(
        [Parameter(Mandatory = $true)]
        [string]$AppName,

        [Parameter(Mandatory = $true)]
        [string]$Manufacturer,

        [Parameter(Mandatory = $true)]
        [string]$ProductVersion,

        [Parameter(Mandatory = $true)]
        [guid]$UpgradeCode,

        [Parameter(Mandatory = $true)]
        [string]$PublishDirectory,

        [Parameter(Mandatory = $true)]
        [string]$ExecutablePath,

        [Parameter(Mandatory = $false)]
        [string]$InstallScope = 'perMachine',

        [Parameter(Mandatory = $false)]
        [string]$InstallFolderName,

        [Parameter(Mandatory = $false)]
        [string]$Architecture = 'x64',

        [Parameter(Mandatory = $false)]
        [string]$IconPath,

        [Parameter(Mandatory = $false)]
        [bool]$CreateShortcuts = $true,

        [Parameter(Mandatory = $false)]
        [string]$ShortcutExecutableName = $null,

        [Parameter(Mandatory = $false)]
        [string]$StartMenuShortcutName = $null,

        [Parameter(Mandatory = $false)]
        [bool]$RegisterLogonStartup = $false,

        [Parameter(Mandatory = $false)]
        $WindowsService = $null,

        [Parameter(Mandatory = $false)]
        [string]$ConfigureInstallArguments = $null,

        [Parameter(Mandatory = $false)]
        $BundleVariables = @()
    )

    $ns = 'http://wixtoolset.org/schemas/v4/wxs'
    $utilNs = 'http://wixtoolset.org/schemas/v4/wxs/util'
    $xml = New-Object System.Xml.XmlDocument
    $null = $xml.AppendChild($xml.CreateXmlDeclaration('1.0', 'utf-8', $null))
    $wix = $xml.CreateElement('Wix', $ns)
    $utilXmlns = $xml.CreateAttribute('xmlns', 'util', 'http://www.w3.org/2000/xmlns/')
    $utilXmlns.Value = $utilNs
    $null = $wix.Attributes.Append($utilXmlns)
    $null = $xml.AppendChild($wix)

    $serviceName = $null
    $serviceDisplayName = $null
    $serviceDescription = $null
    $serviceStart = 'auto'
    if ($null -ne $WindowsService) {
        $serviceName = [string]$WindowsService.name
        if ([string]::IsNullOrWhiteSpace($serviceName)) {
            $serviceName = [string]$WindowsService.Name
        }

        if ([string]::IsNullOrWhiteSpace($serviceName)) {
            throw "WindowsInstaller windowsService.name is required when windowsService is set."
        }

        $serviceDisplayName = [string]$WindowsService.displayName
        if ([string]::IsNullOrWhiteSpace($serviceDisplayName)) {
            $serviceDisplayName = [string]$WindowsService.DisplayName
        }

        if ([string]::IsNullOrWhiteSpace($serviceDisplayName)) {
            $serviceDisplayName = $AppName
        }

        $serviceDescription = [string]$WindowsService.description
        if ([string]::IsNullOrWhiteSpace($serviceDescription)) {
            $serviceDescription = [string]$WindowsService.Description
        }

        $startRaw = [string]$WindowsService.start
        if ([string]::IsNullOrWhiteSpace($startRaw)) {
            $startRaw = [string]$WindowsService.Start
        }

        if (-not [string]::IsNullOrWhiteSpace($startRaw)) {
            $serviceStart = $startRaw.Trim().ToLowerInvariant()
        }
    }

    $scope = if ($InstallScope -eq 'perMachine') { 'perMachine' } else { 'perUser' }
    $package = $xml.CreateElement('Package', $ns)
    $null = $package.SetAttribute('Name', $AppName)
    $null = $package.SetAttribute('Manufacturer', $Manufacturer)
    $null = $package.SetAttribute('Version', $ProductVersion)
    $null = $package.SetAttribute('UpgradeCode', $UpgradeCode.ToString('D'))
    $null = $package.SetAttribute('Scope', $scope)
    $null = $wix.AppendChild($package)

    # Install the new payload first, then remove the previous product. Early
    # RemoveExistingProducts can leave a half-empty folder when a Burn/MSI run
    # aborts after uninstalling the old product (sibling DLLs appear "missing").
    $major = $xml.CreateElement('MajorUpgrade', $ns)
    $null = $major.SetAttribute('DowngradeErrorMessage', 'A newer version is already installed.')
    $null = $major.SetAttribute('Schedule', 'afterInstallExecute')
    $null = $major.SetAttribute('AllowSameVersionUpgrades', 'yes')
    $null = $package.AppendChild($major)

    # ServiceControl alone does not stop the tray companion; leftover processes
    # lock Program Files binaries and fail MajorUpgrade with 0x80070643 (~30s).
    $closeTargets = [System.Collections.Generic.List[string]]::new()
    $mainExeName = [System.IO.Path]::GetFileName($ExecutablePath)
    if (-not [string]::IsNullOrWhiteSpace($mainExeName)) {
        $closeTargets.Add($mainExeName)
    }

    if (-not [string]::IsNullOrWhiteSpace($ShortcutExecutableName)) {
        $shortcutExeName = [System.IO.Path]::GetFileName($ShortcutExecutableName.Trim())
        if (-not [string]::IsNullOrWhiteSpace($shortcutExeName) -and
            -not [string]::Equals($shortcutExeName, $mainExeName, [System.StringComparison]::OrdinalIgnoreCase)) {
            $closeTargets.Add($shortcutExeName)
        }
    }

    $closeIndex = 0
    foreach ($target in $closeTargets) {
        $closeIndex++
        $close = $xml.CreateElement('util', 'CloseApplication', $utilNs)
        $null = $close.SetAttribute('Id', "CloseApp$closeIndex")
        $null = $close.SetAttribute('Target', $target)
        $null = $close.SetAttribute('CloseMessage', 'yes')
        $null = $close.SetAttribute('ElevatedCloseMessage', 'yes')
        $null = $close.SetAttribute('RebootPrompt', 'no')
        $null = $close.SetAttribute('Timeout', '5')
        $null = $close.SetAttribute('TerminateProcess', '2000')
        $null = $package.AppendChild($close)
    }

    $media = $xml.CreateElement('MediaTemplate', $ns)
    $null = $media.SetAttribute('EmbedCab', 'yes')
    $null = $package.AppendChild($media)

    if (-not [string]::IsNullOrWhiteSpace($IconPath) -and (Test-Path -LiteralPath $IconPath -PathType Leaf)) {
        $icon = $xml.CreateElement('Icon', $ns)
        $null = $icon.SetAttribute('Id', 'AppIcon')
        $null = $icon.SetAttribute('SourceFile', $IconPath)
        $null = $package.AppendChild($icon)
        $prop = $xml.CreateElement('Property', $ns)
        $null = $prop.SetAttribute('Id', 'ARPPRODUCTICON')
        $null = $prop.SetAttribute('Value', 'AppIcon')
        $null = $package.AppendChild($prop)
    }

    foreach ($item in @($BundleVariables)) {
        if ($null -eq $item) {
            continue
        }

        $varName = [string]$item.name
        if ([string]::IsNullOrWhiteSpace($varName)) {
            $varName = [string]$item.Name
        }

        $msiProp = [string]$item.msiProperty
        if ([string]::IsNullOrWhiteSpace($msiProp)) {
            $msiProp = [string]$item.MsiProperty
        }

        if ([string]::IsNullOrWhiteSpace($msiProp)) {
            $msiProp = $varName.ToUpperInvariant()
        }

        if ([string]::IsNullOrWhiteSpace($msiProp)) {
            continue
        }

        $varValue = [string]$item.value
        if ($null -eq $item.value -and $null -ne $item.Value) {
            $varValue = [string]$item.Value
        }

        $prop = $xml.CreateElement('Property', $ns)
        $null = $prop.SetAttribute('Id', $msiProp)
        $null = $prop.SetAttribute('Value', $varValue)
        $null = $prop.SetAttribute('Secure', 'yes')
        $null = $package.AppendChild($prop)
    }

    if ($CreateShortcuts) {
        $desktopProp = $xml.CreateElement('Property', $ns)
        $null = $desktopProp.SetAttribute('Id', 'INSTALLDESKTOPSHORTCUT')
        $null = $desktopProp.SetAttribute('Value', '0')
        $null = $desktopProp.SetAttribute('Secure', 'yes')
        $null = $package.AppendChild($desktopProp)

        # Present when a previous install wrote the desktop shortcut marker.
        # Burn also searches HKCU as the user and passes DESKTOPSHORTCUTFOUND,
        # because a per-machine execute sequence runs as SYSTEM.
        $foundProp = $xml.CreateElement('Property', $ns)
        $null = $foundProp.SetAttribute('Id', 'DESKTOPSHORTCUTFOUND')
        $null = $foundProp.SetAttribute('Secure', 'yes')
        $foundSearch = $xml.CreateElement('RegistrySearch', $ns)
        $null = $foundSearch.SetAttribute('Id', 'DesktopShortcutFoundSearch')
        $null = $foundSearch.SetAttribute('Root', 'HKCU')
        $null = $foundSearch.SetAttribute('Key', "Software\$Manufacturer\$AppName")
        $null = $foundSearch.SetAttribute('Name', 'desktop')
        $null = $foundSearch.SetAttribute('Type', 'raw')
        $null = $foundProp.AppendChild($foundSearch)
        $null = $package.AppendChild($foundProp)

        # Checkbox off on reinstall must not drop an icon that is already there.
        # Major upgrade removes the previous shortcut; this installs that one again.
        $keepShortcut = $xml.CreateElement('SetProperty', $ns)
        $null = $keepShortcut.SetAttribute('Id', 'INSTALLDESKTOPSHORTCUT')
        $null = $keepShortcut.SetAttribute('Value', '1')
        $null = $keepShortcut.SetAttribute('Before', 'CostFinalize')
        $null = $keepShortcut.SetAttribute('Condition', 'DESKTOPSHORTCUTFOUND = "1"')
        $null = $package.AppendChild($keepShortcut)
    }

    $productFolder = Get-DesktopInstallFolderName `
        -AppName $AppName `
        -Manufacturer $Manufacturer `
        -InstallFolderName $InstallFolderName

    $stdLocal = $xml.CreateElement('StandardDirectory', $ns)
    $rootFolderId = if ($scope -eq 'perMachine') {
        Get-WixPerMachineProgramFilesFolderId -Architecture $Architecture
    }
    else {
        'LocalAppDataFolder'
    }
    $null = $stdLocal.SetAttribute('Id', $rootFolderId)
    $null = $package.AppendChild($stdLocal)

    $installParent = $stdLocal
    if (-not [string]::IsNullOrWhiteSpace($Manufacturer)) {
        $mfrDir = $xml.CreateElement('Directory', $ns)
        $null = $mfrDir.SetAttribute('Id', 'ManufacturerFolder')
        $null = $mfrDir.SetAttribute('Name', $Manufacturer)
        $null = $stdLocal.AppendChild($mfrDir)
        $installParent = $mfrDir
    }

    $installFolder = $xml.CreateElement('Directory', $ns)
    $null = $installFolder.SetAttribute('Id', 'INSTALLFOLDER')
    $null = $installFolder.SetAttribute('Name', $productFolder)
    $null = $installParent.AppendChild($installFolder)

    if ($CreateShortcuts) {
        $stdMenu = $xml.CreateElement('StandardDirectory', $ns)
        $null = $stdMenu.SetAttribute('Id', 'ProgramMenuFolder')
        $null = $package.AppendChild($stdMenu)
        $menuDir = $xml.CreateElement('Directory', $ns)
        $null = $menuDir.SetAttribute('Id', 'AppShortcutFolder')
        $menuName = if ([string]::IsNullOrWhiteSpace($Manufacturer)) { $productFolder } else { $Manufacturer }
        $null = $menuDir.SetAttribute('Name', $menuName)
        $null = $stdMenu.AppendChild($menuDir)

        $stdDesktop = $xml.CreateElement('StandardDirectory', $ns)
        $null = $stdDesktop.SetAttribute('Id', 'DesktopFolder')
        $null = $package.AppendChild($stdDesktop)
    }

    $dirNodes = @{
        '' = $installFolder
    }
    $componentIds = [System.Collections.Generic.List[string]]::new()
    $exeFileId = $null

    $publishRoot = [System.IO.Path]::GetFullPath($PublishDirectory)
    $exeFullPath = [System.IO.Path]::GetFullPath($ExecutablePath)
    $files = @(Get-ChildItem -LiteralPath $publishRoot -Recurse -File)
    if ($files.Count -eq 0) {
        throw "WindowsInstaller found no files to harvest in: $publishRoot"
    }

    foreach ($file in $files) {
        $relative = $file.FullName.Substring($publishRoot.Length).TrimStart('\', '/')
        $relativeDir = [System.IO.Path]::GetDirectoryName($relative)
        if ($null -eq $relativeDir) {
            $relativeDir = ''
        }

        $parent = $installFolder
        if (-not [string]::IsNullOrWhiteSpace($relativeDir)) {
            $parts = $relativeDir.Split([char[]]@('\', '/'), [System.StringSplitOptions]::RemoveEmptyEntries)
            $walk = ''
            foreach ($part in $parts) {
                $walk = if ($walk) { Join-Path $walk $part } else { $part }
                if (-not $dirNodes.ContainsKey($walk)) {
                    $child = $xml.CreateElement('Directory', $ns)
                    $null = $child.SetAttribute('Id', (ConvertTo-WixIdentifier -Value $walk -Prefix 'd'))
                    $null = $child.SetAttribute('Name', $part)
                    $null = $parent.AppendChild($child)
                    $dirNodes[$walk] = $child
                }

                $parent = $dirNodes[$walk]
            }
        }

        $component = $xml.CreateElement('Component', $ns)
        $componentId = ConvertTo-WixIdentifier -Value $relative -Prefix 'c'
        $null = $component.SetAttribute('Id', $componentId)
        # Stable GUIDs across builds so upgrades/repairs replace the same
        # logical file instead of orphaning Guid='*' components.
        $null = $component.SetAttribute(
            'Guid',
            (Get-WixFileComponentGuid -UpgradeCode $UpgradeCode -RelativePath $relative).ToString('D'))
        $componentIds.Add($componentId)
        $fileId = ConvertTo-WixIdentifier -Value $relative -Prefix 'f'
        $fileNode = $xml.CreateElement('File', $ns)
        $null = $fileNode.SetAttribute('Id', $fileId)
        $null = $fileNode.SetAttribute('Source', $file.FullName)
        $null = $fileNode.SetAttribute('Name', $file.Name)
        $null = $fileNode.SetAttribute('KeyPath', 'yes')
        $null = $component.AppendChild($fileNode)

        if ([string]::Equals($file.FullName, $exeFullPath, [System.StringComparison]::OrdinalIgnoreCase)) {
            $exeFileId = $fileId
            if (-not [string]::IsNullOrWhiteSpace($serviceName)) {
                $serviceInstall = $xml.CreateElement('ServiceInstall', $ns)
                $null = $serviceInstall.SetAttribute('Id', 'WindowsServiceInstall')
                $null = $serviceInstall.SetAttribute('Name', $serviceName)
                $null = $serviceInstall.SetAttribute('DisplayName', $serviceDisplayName)
                if (-not [string]::IsNullOrWhiteSpace($serviceDescription)) {
                    $null = $serviceInstall.SetAttribute('Description', $serviceDescription)
                }

                $null = $serviceInstall.SetAttribute('Type', 'ownProcess')
                $null = $serviceInstall.SetAttribute('Start', $serviceStart)
                $null = $serviceInstall.SetAttribute('ErrorControl', 'normal')
                $null = $serviceInstall.SetAttribute('Vital', 'yes')
                $null = $component.AppendChild($serviceInstall)

                $serviceControl = $xml.CreateElement('ServiceControl', $ns)
                $null = $serviceControl.SetAttribute('Id', 'WindowsServiceControl')
                $null = $serviceControl.SetAttribute('Name', $serviceName)
                $null = $serviceControl.SetAttribute('Start', 'install')
                $null = $serviceControl.SetAttribute('Stop', 'both')
                $null = $serviceControl.SetAttribute('Remove', 'uninstall')
                $null = $serviceControl.SetAttribute('Wait', 'yes')
                $null = $component.AppendChild($serviceControl)
            }
        }

        $null = $parent.AppendChild($component)
    }

    if (-not [string]::IsNullOrWhiteSpace($ConfigureInstallArguments)) {
        if ([string]::IsNullOrWhiteSpace($exeFileId)) {
            throw "WindowsInstaller configureInstallArguments requires the main executable in the publish directory."
        }

        $setData = $xml.CreateElement('CustomAction', $ns)
        $null = $setData.SetAttribute('Id', 'SetConfigureInstallData')
        $null = $setData.SetAttribute('Property', 'ConfigureInstall')
        $null = $setData.SetAttribute('Value', $ConfigureInstallArguments)
        $null = $package.AppendChild($setData)

        $configure = $xml.CreateElement('CustomAction', $ns)
        $null = $configure.SetAttribute('Id', 'ConfigureInstall')
        $null = $configure.SetAttribute('FileRef', $exeFileId)
        $null = $configure.SetAttribute('ExeCommand', '[ConfigureInstall]')
        $null = $configure.SetAttribute('Execute', 'deferred')
        $null = $configure.SetAttribute('Impersonate', 'no')
        $null = $configure.SetAttribute('Return', 'check')
        $null = $package.AppendChild($configure)

        $seq = $xml.CreateElement('InstallExecuteSequence', $ns)
        $setCustom = $xml.CreateElement('Custom', $ns)
        $null = $setCustom.SetAttribute('Action', 'SetConfigureInstallData')
        $null = $setCustom.SetAttribute('After', 'InstallFiles')
        $null = $setCustom.SetAttribute('Condition', 'NOT REMOVE')
        $null = $seq.AppendChild($setCustom)

        $runCustom = $xml.CreateElement('Custom', $ns)
        $null = $runCustom.SetAttribute('Action', 'ConfigureInstall')
        if (-not [string]::IsNullOrWhiteSpace($serviceName)) {
            # Write ProgramData overlay before the service starts.
            $null = $runCustom.SetAttribute('Before', 'StartServices')
        }
        else {
            $null = $runCustom.SetAttribute('After', 'SetConfigureInstallData')
        }

        $null = $runCustom.SetAttribute('Condition', 'NOT REMOVE')
        $null = $seq.AppendChild($runCustom)
        $null = $package.AppendChild($seq)
    }

    $exeName = [System.IO.Path]::GetFileName($ExecutablePath)
    $shortcutTargetName = if (-not [string]::IsNullOrWhiteSpace($ShortcutExecutableName)) {
        [System.IO.Path]::GetFileName($ShortcutExecutableName.Trim())
    }
    else {
        $exeName
    }

    $shortcutDisplayName = if (-not [string]::IsNullOrWhiteSpace($StartMenuShortcutName)) {
        $StartMenuShortcutName.Trim()
    }
    else {
        $productFolder
    }

    $shortcutTargetPath = Join-Path $PublishDirectory $shortcutTargetName
    if (($CreateShortcuts -or $RegisterLogonStartup) -and -not (Test-Path -LiteralPath $shortcutTargetPath -PathType Leaf)) {
        throw "WindowsInstaller shortcut/startup target not found in publish directory: $shortcutTargetName"
    }

    if (-not $CreateShortcuts) {
        $feature = $xml.CreateElement('Feature', $ns)
        $null = $feature.SetAttribute('Id', 'Main')
        $null = $feature.SetAttribute('Title', $AppName)
        $null = $feature.SetAttribute('Level', '1')
        foreach ($id in $componentIds) {
            $cref = $xml.CreateElement('ComponentRef', $ns)
            $null = $cref.SetAttribute('Id', $id)
            $null = $feature.AppendChild($cref)
        }

        if ($RegisterLogonStartup) {
            $startup = $xml.CreateElement('Component', $ns)
            $null = $startup.SetAttribute('Id', 'LogonStartup')
            $null = $startup.SetAttribute('Directory', 'INSTALLFOLDER')
            $null = $startup.SetAttribute('Guid', '*')
            $run = $xml.CreateElement('RegistryValue', $ns)
            $null = $run.SetAttribute('Root', 'HKCU')
            $null = $run.SetAttribute('Key', 'Software\Microsoft\Windows\CurrentVersion\Run')
            $null = $run.SetAttribute('Name', $shortcutDisplayName)
            $null = $run.SetAttribute('Type', 'string')
            $null = $run.SetAttribute('Value', "`"[INSTALLFOLDER]$shortcutTargetName`"")
            $null = $run.SetAttribute('KeyPath', 'yes')
            $null = $startup.AppendChild($run)
            $null = $package.AppendChild($startup)
            $refStartup = $xml.CreateElement('ComponentRef', $ns)
            $null = $refStartup.SetAttribute('Id', 'LogonStartup')
            $null = $feature.AppendChild($refStartup)
        }

        $null = $package.AppendChild($feature)
        return $xml
    }

    $shortcut = $xml.CreateElement('Component', $ns)
    $null = $shortcut.SetAttribute('Id', 'StartMenuShortcut')
    $null = $shortcut.SetAttribute('Directory', 'AppShortcutFolder')
    $null = $shortcut.SetAttribute('Guid', '*')
    $shortcutNode = $xml.CreateElement('Shortcut', $ns)
    $null = $shortcutNode.SetAttribute('Id', 'AppStartMenuShortcut')
    $null = $shortcutNode.SetAttribute('Name', $shortcutDisplayName)
    $null = $shortcutNode.SetAttribute('Target', "[INSTALLFOLDER]$shortcutTargetName")
    $null = $shortcutNode.SetAttribute('WorkingDirectory', 'INSTALLFOLDER')
    if (-not [string]::IsNullOrWhiteSpace($IconPath) -and (Test-Path -LiteralPath $IconPath -PathType Leaf)) {
        $null = $shortcutNode.SetAttribute('Icon', 'AppIcon')
    }

    $null = $shortcut.AppendChild($shortcutNode)
    $remove = $xml.CreateElement('RemoveFolder', $ns)
    $null = $remove.SetAttribute('Id', 'AppShortcutFolder')
    $null = $remove.SetAttribute('On', 'uninstall')
    $null = $shortcut.AppendChild($remove)
    $reg = $xml.CreateElement('RegistryValue', $ns)
    $null = $reg.SetAttribute('Root', 'HKCU')
    $null = $reg.SetAttribute('Key', "Software\$Manufacturer\$AppName")
    $null = $reg.SetAttribute('Name', 'installed')
    $null = $reg.SetAttribute('Type', 'integer')
    $null = $reg.SetAttribute('Value', '1')
    $null = $reg.SetAttribute('KeyPath', 'yes')
    $null = $shortcut.AppendChild($reg)
    if ($RegisterLogonStartup) {
        $run = $xml.CreateElement('RegistryValue', $ns)
        $null = $run.SetAttribute('Root', 'HKCU')
        $null = $run.SetAttribute('Key', 'Software\Microsoft\Windows\CurrentVersion\Run')
        $null = $run.SetAttribute('Name', $shortcutDisplayName)
        $null = $run.SetAttribute('Type', 'string')
        $null = $run.SetAttribute('Value', "`"[INSTALLFOLDER]$shortcutTargetName`"")
        $null = $shortcut.AppendChild($run)
    }

    $null = $package.AppendChild($shortcut)

    $desktop = $xml.CreateElement('Component', $ns)
    $null = $desktop.SetAttribute('Id', 'DesktopShortcut')
    $null = $desktop.SetAttribute('Directory', 'DesktopFolder')
    $shortcutGuid = Get-DesktopShortcutComponentGuid -Manufacturer $Manufacturer -AppName $AppName
    $null = $desktop.SetAttribute('Guid', $shortcutGuid.ToString('D'))
    $null = $desktop.SetAttribute('Condition', 'INSTALLDESKTOPSHORTCUT = 1')
    $desktopShortcut = $xml.CreateElement('Shortcut', $ns)
    $null = $desktopShortcut.SetAttribute('Id', 'AppDesktopShortcut')
    $null = $desktopShortcut.SetAttribute('Name', $shortcutDisplayName)
    $null = $desktopShortcut.SetAttribute('Target', "[INSTALLFOLDER]$shortcutTargetName")
    $null = $desktopShortcut.SetAttribute('WorkingDirectory', 'INSTALLFOLDER')
    if (-not [string]::IsNullOrWhiteSpace($IconPath) -and (Test-Path -LiteralPath $IconPath -PathType Leaf)) {
        $null = $desktopShortcut.SetAttribute('Icon', 'AppIcon')
    }

    $null = $desktop.AppendChild($desktopShortcut)
    # Same file name is replaced. A second ".lnk" (and the "(2)" copy) is removed
    # before CreateShortcuts so a checked box does not leave two desktop icons.
    $cleanupNames = [System.Collections.Generic.List[string]]::new()
    $cleanupNames.Add($shortcutDisplayName)
    if (-not $cleanupNames.Contains($productFolder)) {
        $cleanupNames.Add($productFolder)
    }

    if (-not $cleanupNames.Contains($AppName)) {
        $cleanupNames.Add($AppName)
    }

    $cleanupIndex = 0
    foreach ($shortcutName in $cleanupNames) {
        foreach ($suffix in @('', ' (2)')) {
            $cleanupIndex++
            $removeLnk = $xml.CreateElement('RemoveFile', $ns)
            $null = $removeLnk.SetAttribute('Id', "DesktopShortcutCleanup$cleanupIndex")
            $null = $removeLnk.SetAttribute('Name', "$shortcutName$suffix.lnk")
            $null = $removeLnk.SetAttribute('On', 'install')
            $null = $desktop.AppendChild($removeLnk)
        }
    }

    $desktopReg = $xml.CreateElement('RegistryValue', $ns)
    $null = $desktopReg.SetAttribute('Root', 'HKCU')
    $null = $desktopReg.SetAttribute('Key', "Software\$Manufacturer\$AppName")
    $null = $desktopReg.SetAttribute('Name', 'desktop')
    $null = $desktopReg.SetAttribute('Type', 'integer')
    $null = $desktopReg.SetAttribute('Value', '1')
    $null = $desktopReg.SetAttribute('KeyPath', 'yes')
    $null = $desktop.AppendChild($desktopReg)
    $null = $package.AppendChild($desktop)

    $feature = $xml.CreateElement('Feature', $ns)
    $null = $feature.SetAttribute('Id', 'Main')
    $null = $feature.SetAttribute('Title', $AppName)
    $null = $feature.SetAttribute('Level', '1')
    $refShortcut = $xml.CreateElement('ComponentRef', $ns)
    $null = $refShortcut.SetAttribute('Id', 'StartMenuShortcut')
    $null = $feature.AppendChild($refShortcut)
    $refDesktop = $xml.CreateElement('ComponentRef', $ns)
    $null = $refDesktop.SetAttribute('Id', 'DesktopShortcut')
    $null = $feature.AppendChild($refDesktop)
    foreach ($id in $componentIds) {
        $cref = $xml.CreateElement('ComponentRef', $ns)
        $null = $cref.SetAttribute('Id', $id)
        $null = $feature.AppendChild($cref)
    }

    $null = $package.AppendChild($feature)

    return $xml
}

function Get-DefaultFlatpakFinishArgs {
    return @(
        '--share=ipc',
        '--share=network',
        '--socket=x11',
        '--socket=wayland',
        '--device=dri',
        '--socket=pulseaudio',
        '--filesystem=home'
    )
}

function New-FlatpakDesktopEntry {
    param(
        [Parameter(Mandatory = $true)]
        [string]$AppId,

        [Parameter(Mandatory = $true)]
        [string]$AppName,

        [Parameter(Mandatory = $true)]
        [string]$Command,

        [Parameter(Mandatory = $false)]
        [string]$Categories = 'Utility;'
    )

    $lines = @(
        '[Desktop Entry]',
        'Type=Application',
        "Name=$AppName",
        "Exec=$Command",
        "Icon=$AppId",
        "StartupWMClass=$AppId",
        'StartupNotify=true',
        'Terminal=false',
        "Categories=$Categories"
    )
    return (($lines -join "`n") + "`n")
}

function Copy-FlatpakHicolorIcons {
    param(
        [Parameter(Mandatory = $true)]
        [string]$AppId,

        [Parameter(Mandatory = $true)]
        [string]$HicolorRoot,

        [Parameter(Mandatory = $false)]
        [string]$IconPath,

        [Parameter(Mandatory = $false)]
        [string]$SvgIconPath
    )

    $pngSource = $null
    $svgSource = $null

    if (-not [string]::IsNullOrWhiteSpace($IconPath) -and (Test-Path -LiteralPath $IconPath -PathType Leaf)) {
        $ext = [System.IO.Path]::GetExtension($IconPath)
        if ($ext -ieq '.png') {
            $pngSource = $IconPath
        }
        elseif ($ext -ieq '.svg') {
            $svgSource = $IconPath
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($SvgIconPath) -and (Test-Path -LiteralPath $SvgIconPath -PathType Leaf)) {
        $svgSource = $SvgIconPath
    }

    if ([string]::IsNullOrWhiteSpace($svgSource) -and -not [string]::IsNullOrWhiteSpace($pngSource)) {
        $siblingSvg = [System.IO.Path]::ChangeExtension($pngSource, '.svg')
        if (Test-Path -LiteralPath $siblingSvg -PathType Leaf) {
            $svgSource = $siblingSvg
        }
    }

    if ([string]::IsNullOrWhiteSpace($pngSource) -and -not [string]::IsNullOrWhiteSpace($svgSource)) {
        $siblingPng = [System.IO.Path]::ChangeExtension($svgSource, '.png')
        if (Test-Path -LiteralPath $siblingPng -PathType Leaf) {
            $pngSource = $siblingPng
        }
    }

    $installed = $false

    if (-not [string]::IsNullOrWhiteSpace($pngSource)) {
        foreach ($size in @('48x48', '64x64', '128x128', '256x256')) {
            $pngDir = Join-Path $HicolorRoot "$size\apps"
            New-Item -ItemType Directory -Path $pngDir -Force | Out-Null
            Copy-Item -LiteralPath $pngSource -Destination (Join-Path $pngDir "$AppId.png") -Force
        }

        $installed = $true
    }

    if (-not [string]::IsNullOrWhiteSpace($svgSource)) {
        $svgDir = Join-Path $HicolorRoot 'scalable\apps'
        New-Item -ItemType Directory -Path $svgDir -Force | Out-Null
        Copy-Item -LiteralPath $svgSource -Destination (Join-Path $svgDir "$AppId.svg") -Force
        $installed = $true
    }

    return $installed
}

function ConvertTo-FlatpakMetainfoDescriptionXml {
    param(
        [Parameter(Mandatory = $true)]
        [string]$AppName,

        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Summary,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$Description
    )

    $text = $Description
    if ([string]::IsNullOrWhiteSpace($text)) {
        $text = "$AppName is a desktop application. $Summary".Trim()
    }

    $paragraphs = [System.Collections.Generic.List[string]]::new()
    foreach ($chunk in @($text -split '(\r?\n){2,}')) {
        $trimmed = $chunk.Trim()
        if ([string]::IsNullOrWhiteSpace($trimmed)) {
            continue
        }

        $paragraphs.Add('    <p>' + [System.Security.SecurityElement]::Escape($trimmed) + '</p>')
    }

    if ($paragraphs.Count -eq 0) {
        $paragraphs.Add('    <p>' + [System.Security.SecurityElement]::Escape("$AppName is a desktop application.") + '</p>')
    }

    return ($paragraphs -join "`n")
}

function New-FlatpakMetainfoXml {
    param(
        [Parameter(Mandatory = $true)]
        [string]$AppId,

        [Parameter(Mandatory = $true)]
        [string]$AppName,

        [Parameter(Mandatory = $true)]
        [string]$Summary,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$Description = '',

        [Parameter(Mandatory = $false)]
        [string]$ProjectLicense = 'MIT',

        [Parameter(Mandatory = $false)]
        [string]$MetadataLicense = 'CC0-1.0',

        [Parameter(Mandatory = $false)]
        [string]$Version = ''
    )

    $escapedName = [System.Security.SecurityElement]::Escape($AppName)
    $escapedSummary = [System.Security.SecurityElement]::Escape($Summary)
    $descriptionXml = ConvertTo-FlatpakMetainfoDescriptionXml -AppName $AppName -Summary $Summary -Description $Description
    $xml = @"
<?xml version="1.0" encoding="UTF-8"?>
<component type="desktop-application">
  <id>$AppId</id>
  <name>$escapedName</name>
  <summary>$escapedSummary</summary>
  <description>
$descriptionXml
  </description>
  <launchable type="desktop-id">$AppId.desktop</launchable>
  <metadata_license>$MetadataLicense</metadata_license>
  <project_license>$ProjectLicense</project_license>
</component>
"@
    if ([string]::IsNullOrWhiteSpace($Version)) {
        return $xml
    }

    return Set-FlatpakMetainfoRelease -XmlText $xml -Version $Version
}

function Set-FlatpakMetainfoRelease {
    param(
        [Parameter(Mandatory = $true)]
        [string]$XmlText,

        [Parameter(Mandatory = $true)]
        [string]$Version,

        [Parameter(Mandatory = $false)]
        [string]$Date = ''
    )

    if ([string]::IsNullOrWhiteSpace($Version)) {
        throw "Set-FlatpakMetainfoRelease requires Version."
    }

    if ([string]::IsNullOrWhiteSpace($Date)) {
        $Date = [datetime]::UtcNow.ToString('yyyy-MM-dd')
    }

    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $false
    $doc.LoadXml($XmlText)
    $component = $doc.SelectSingleNode('/component')
    if ($null -eq $component) {
        throw "Flatpak metainfo has no <component> root."
    }

    $releases = $component.SelectSingleNode('releases')
    if ($null -eq $releases) {
        $releases = $doc.CreateElement('releases')
        $null = $component.AppendChild($releases)
    }

    $match = $null
    foreach ($node in @($releases.SelectNodes('release'))) {
        if ([string]$node.GetAttribute('version') -eq $Version) {
            $match = $node
            break
        }
    }

    $first = $releases.SelectSingleNode('release')
    if ($null -ne $match) {
        $match.SetAttribute('date', $Date)
        if (-not [object]::ReferenceEquals($match, $first)) {
            $null = $releases.InsertBefore($match, $first)
        }
    }
    else {
        $release = $doc.CreateElement('release')
        $release.SetAttribute('version', $Version)
        $release.SetAttribute('date', $Date)
        if ($null -eq $first) {
            $null = $releases.AppendChild($release)
        }
        else {
            $null = $releases.InsertBefore($release, $first)
        }
    }

    $settings = New-Object System.Xml.XmlWriterSettings
    $settings.Indent = $true
    $settings.OmitXmlDeclaration = $false
    $settings.Encoding = [System.Text.UTF8Encoding]::new($false)
    $stream = New-Object System.IO.MemoryStream
    try {
        $writer = [System.Xml.XmlWriter]::Create($stream, $settings)
        try {
            $doc.Save($writer)
        }
        finally {
            $writer.Dispose()
        }

        return [System.Text.Encoding]::UTF8.GetString($stream.ToArray())
    }
    finally {
        $stream.Dispose()
    }
}

function New-FlatpakManifestObject {
    param(
        [Parameter(Mandatory = $true)]
        [string]$AppId,

        [Parameter(Mandatory = $true)]
        [string]$Command,

        [Parameter(Mandatory = $true)]
        [string]$ModuleName,

        [Parameter(Mandatory = $false)]
        [string]$Runtime = 'org.freedesktop.Platform',

        [Parameter(Mandatory = $false)]
        [string]$RuntimeVersion = '24.08',

        [Parameter(Mandatory = $false)]
        [string]$Sdk = 'org.freedesktop.Sdk',

        [Parameter(Mandatory = $false)]
        [string[]]$FinishArgs,

        [Parameter(Mandatory = $false)]
        [string[]]$BuildCommands
    )

    if ($null -eq $FinishArgs -or $FinishArgs.Count -eq 0) {
        $FinishArgs = @(Get-DefaultFlatpakFinishArgs)
    }

    if ($null -eq $BuildCommands -or $BuildCommands.Count -eq 0) {
        $BuildCommands = @(
            'mkdir -p /app/lib /app/share',
            'cp -a lib/. /app/lib/',
            'cp -a share/. /app/share/',
            "install -Dm755 bin/$Command /app/bin/$Command",
            "chmod +x /app/lib/$ModuleName/$Command"
        )
    }

    return [ordered]@{
        'app-id'          = $AppId
        runtime           = $Runtime
        'runtime-version' = $RuntimeVersion
        sdk               = $Sdk
        command           = $Command
        'finish-args'     = @($FinishArgs)
        modules           = @(
            [ordered]@{
                name            = $ModuleName
                buildsystem     = 'simple'
                'build-commands' = @($BuildCommands)
                sources         = @(
                    [ordered]@{
                        type = 'dir'
                        path = 'files'
                    }
                )
            }
        )
    }
}

function New-FlatpakLaunchScript {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ModuleName,

        [Parameter(Mandatory = $true)]
        [string]$ExecutableFileName
    )

    $lib = "/app/lib/$ModuleName"
    return @"
#!/bin/sh
LIB='$lib'
if [ -f "`$LIB/flatpak-native.env" ]; then
  . "`$LIB/flatpak-native.env"
fi
exec `$LIB/$ExecutableFileName "`$`@"
"@
}

function Assert-FlatpakAppId {
    param(
        [Parameter(Mandatory = $true)]
        [string]$AppId
    )

    $hint = "Domain hyphens become underscores (maks-it.com → com.maks_it.App). Only the last segment may contain '-'."
    $segments = @($AppId.Split('.'))
    if ($segments.Count -lt 3) {
        throw "Flatpak appId '$AppId' is invalid: need at least three reverse-DNS segments (e.g. com.maks_it.Wvc210). $hint"
    }

    for ($i = 0; $i -lt $segments.Count; $i++) {
        $segment = $segments[$i]
        $isLast = ($i -eq ($segments.Count - 1))
        $pattern = if ($isLast) { '^[A-Za-z_][A-Za-z0-9_-]*$' } else { '^[A-Za-z_][A-Za-z0-9_]*$' }
        if ($segment -notmatch $pattern) {
            throw "Flatpak appId '$AppId' is invalid: Only last name segment can contain '-'. $hint"
        }
    }
}

function Get-DesktopShortcutComponentGuid {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Manufacturer,

        [Parameter(Mandatory = $true)]
        [string]$AppName
    )

    $identity = "maksit-desktop-shortcut|$Manufacturer|$AppName"
    $md5 = [System.Security.Cryptography.MD5]::Create()
    try {
        $hash = $md5.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($identity))
    }
    finally {
        $md5.Dispose()
    }

    return [guid]::new($hash)
}

function Get-WixFileComponentGuid {
    param(
        [Parameter(Mandatory = $true)]
        [guid]$UpgradeCode,

        [Parameter(Mandatory = $true)]
        [string]$RelativePath
    )

    $normalized = ($RelativePath -replace '\\', '/').Trim().ToLowerInvariant()
    $identity = "maksit-wix-file|$($UpgradeCode.ToString('D'))|$normalized"
    $md5 = [System.Security.Cryptography.MD5]::Create()
    try {
        $hash = $md5.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($identity))
    }
    finally {
        $md5.Dispose()
    }

    return [guid]::new($hash)
}

function Assert-DesktopPublishFiles {
    param(
        [Parameter(Mandatory = $true)]
        [string]$PublishDirectory,

        [Parameter(Mandatory = $false)]
        [string[]]$RequiredFileNames = @()
    )

    if (-not (Test-Path -LiteralPath $PublishDirectory -PathType Container)) {
        throw "Desktop publish directory not found: $PublishDirectory"
    }

    $names = @(
        $RequiredFileNames |
            Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } |
            ForEach-Object { [string]$_.Trim() } |
            Select-Object -Unique
    )
    if ($names.Count -eq 0) {
        return
    }

    $missing = [System.Collections.Generic.List[string]]::new()
    foreach ($name in $names) {
        $direct = Join-Path $PublishDirectory $name
        if (Test-Path -LiteralPath $direct -PathType Leaf) {
            continue
        }

        $found = @(
            Get-ChildItem -LiteralPath $PublishDirectory -Recurse -File -Filter $name -ErrorAction SilentlyContinue
        )
        if ($found.Count -eq 0) {
            $missing.Add($name)
        }
    }

    if ($missing.Count -gt 0) {
        throw "Desktop publish folder is missing required file(s) for packaging: $($missing -join ', '). Publish directory: $PublishDirectory"
    }
}

function Get-DerivedBundleUpgradeCode {
    param(
        [Parameter(Mandatory = $true)]
        [guid]$UpgradeCode
    )

    $bytes = $UpgradeCode.ToByteArray()
    $bytes[0] = $bytes[0] -bxor 0x5A
    return [guid]::new($bytes)
}

function ConvertTo-ShSingleQuoted {
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Value
    )

    return "'" + ($Value -replace "'", "'\''") + "'"
}

function ConvertTo-UnixLineEndings {
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Value
    )

    return (($Value -replace "`r`n", "`n") -replace "`r", "`n")
}

function ConvertTo-WslMountPath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$WindowsPath
    )

    $full = [System.IO.Path]::GetFullPath($WindowsPath)
    if ($full.StartsWith('\\')) {
        throw "UNC paths cannot be mapped to /mnt for WSL Flatpak builds: $WindowsPath"
    }

    $root = [System.IO.Path]::GetPathRoot($full)
    $drive = $root.Substring(0, 1).ToLowerInvariant()
    $rest = $full.Substring($root.Length).Replace('\', '/')
    return "/mnt/$drive/$rest"
}

function ConvertFrom-WslMountPath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$UnixPath
    )

    if ($UnixPath -notmatch '^/mnt/([A-Za-z])/(.*)$') {
        return $null
    }

    $drive = $Matches[1].ToUpperInvariant()
    $rest = $Matches[2].Replace('/', '\')
    return "${drive}:\$rest"
}

function ConvertFrom-WslText {
    param($InputObject)

    $parts = foreach ($item in @($InputObject)) {
        if ($null -eq $item) {
            continue
        }

        [string]$item
    }

    $text = ($parts -join "`n").Replace("`0", '')
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($line in ($text -split "`r?`n")) {
        $trimmed = $line.Trim()
        if ([string]::IsNullOrWhiteSpace($trimmed)) {
            continue
        }

        $utf16Spaced = $trimmed.Length -ge 3 -and ($trimmed.Length % 2) -eq 1
        if ($utf16Spaced) {
            for ($i = 1; $i -lt $trimmed.Length; $i += 2) {
                if ($trimmed[$i] -ne [char]' ') {
                    $utf16Spaced = $false
                    break
                }
            }
        }

        if ($utf16Spaced) {
            $chars = for ($i = 0; $i -lt $trimmed.Length; $i += 2) { $trimmed[$i] }
            $trimmed = (-join $chars).Trim()
        }

        if (-not [string]::IsNullOrWhiteSpace($trimmed)) {
            $lines.Add($trimmed)
        }
    }

    return @($lines)
}

function ConvertFrom-WslListOutput {
    param($InputObject)

    return @(
        ConvertFrom-WslText -InputObject $InputObject |
            Where-Object { $_ -notmatch '(?i)^(Windows Subsystem|Distributions:|NAME\s+STATE|The operation completed)' } |
            ForEach-Object { ($_ -replace '\s+\(.*Default.*\)$', '').Trim() } |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    )
}

function Test-WslDistroBlockedForFlatpak {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Distro
    )

    $blocked = @('docker-desktop', 'docker-desktop-data')
    return $blocked -contains $Distro.Trim().ToLowerInvariant()
}

function Assert-WslDistroAllowedForFlatpak {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Distro
    )

    if ([string]::IsNullOrWhiteSpace($Distro)) {
        throw "FlatpakPack wslDistro is required on Windows (pin Debian; do not use the default WSL distro)."
    }

    if (Test-WslDistroBlockedForFlatpak -Distro $Distro) {
        throw "FlatpakPack wslDistro cannot be '$Distro' (Docker Desktop). Install Debian and set wslDistro to Debian."
    }
}

function Test-WslDistroInstalled {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Distro,

        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [string[]]$InstalledNames
    )

    foreach ($name in @($InstalledNames)) {
        if ([string]::Equals($name, $Distro, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }

    return $false
}

function Get-FlatpakBuilderShellLines {
    param(
        [Parameter(Mandatory = $false)]
        [string]$Repo = 'repo',

        [Parameter(Mandatory = $false)]
        [string]$BuildDir = 'build-dir',

        [Parameter(Mandatory = $false)]
        [string]$Manifest = 'manifest.json'
    )

    # org.flatpak.Builder's sandbox cwd is $HOME, so relative manifest.json
    # resolves to /home/<user>/manifest.json. Always pass absolute paths.
    # --disable-rofiles-fuse: WSL/bwrap has no working rofiles FUSE overlay.
    $runLine = '  flatpak run --filesystem=host --filesystem="$ROOT" --share=network --cwd="$ROOT" org.flatpak.Builder --disable-rofiles-fuse --repo="$ROOT/{0}" --force-clean "$ROOT/{1}" "$ROOT/{2}"' -f $Repo, $BuildDir, $Manifest
    $cliLine = '  flatpak-builder --disable-rofiles-fuse --repo="$ROOT/{0}" --force-clean "$ROOT/{1}" "$ROOT/{2}"' -f $Repo, $BuildDir, $Manifest

    return @(
        'ROOT=$(pwd)',
        'if flatpak info org.flatpak.Builder >/dev/null 2>&1; then',
        $runLine,
        'elif command -v flatpak-builder >/dev/null 2>&1; then',
        $cliLine,
        'else',
        '  echo "flatpak builder missing; install Flathub org.flatpak.Builder" >&2',
        '  exit 127',
        'fi'
    )
}

function New-WslFlatpakBuildScript {
    param(
        [Parameter(Mandatory = $true)]
        [string]$WindowsStageRoot,

        [Parameter(Mandatory = $true)]
        [string]$WindowsBundlePath,

        [Parameter(Mandatory = $true)]
        [string]$AppId
    )

    $stageQuoted = ConvertTo-ShSingleQuoted -Value $WindowsStageRoot
    $bundleQuoted = ConvertTo-ShSingleQuoted -Value $WindowsBundlePath
    $appQuoted = ConvertTo-ShSingleQuoted -Value $AppId
    $lines = @(
        'set -euo pipefail',
        "STAGE_WIN=$stageQuoted",
        "BUNDLE_WIN=$bundleQuoted",
        "APP_ID=$appQuoted",
        'STAGE=$(wslpath -a "$STAGE_WIN")',
        'BUNDLE=$(wslpath -a "$BUNDLE_WIN")',
        'mkdir -p "$(dirname "$BUNDLE")"',
        'CACHE="${XDG_CACHE_HOME:-$HOME/.cache}"',
        'mkdir -p "$CACHE"',
        'WORK=$(mktemp -d "$CACHE/maksit-flatpak.XXXXXX")',
        'cleanup() { rm -rf "$WORK"; }',
        'trap cleanup EXIT',
        'cp -a "$STAGE"/. "$WORK"/',
        'cd "$WORK"',
        'if [ -d files/bin ]; then',
        '  find files/bin -type f -print0 | xargs -0 -r sed -i "s/\r$//"',
        '  chmod +x files/bin/* || true',
        'fi'
    )
    $lines += @(Get-FlatpakBuilderShellLines)
    $lines += @(
        'flatpak build-bundle "$ROOT/repo" "$BUNDLE" "$APP_ID"',
        'test -f "$BUNDLE"'
    )

    return (($lines -join "`n") + "`n")
}

function New-WixBundleXml {
    param(
        [Parameter(Mandatory = $true)]
        [string]$AppName,

        [Parameter(Mandatory = $true)]
        [string]$Manufacturer,

        [Parameter(Mandatory = $true)]
        [string]$ProductVersion,

        [Parameter(Mandatory = $true)]
        [guid]$UpgradeCode,

        [Parameter(Mandatory = $true)]
        [string]$MsiPath,

        [Parameter(Mandatory = $false)]
        [string]$IconPath,

        [Parameter(Mandatory = $false)]
        [string]$LogoPath,

        [Parameter(Mandatory = $false)]
        [string]$LogoSidePath,

        [Parameter(Mandatory = $false)]
        [string]$ThemePath,

        [Parameter(Mandatory = $false)]
        [string]$InstallScope = 'perMachine',

        [Parameter(Mandatory = $false)]
        [string]$InstallFolderName,

        [Parameter(Mandatory = $false)]
        [string]$Architecture = 'x64',

        [Parameter(Mandatory = $false)]
        [bool]$CreateShortcuts = $true,

        [Parameter(Mandatory = $false)]
        $BundleVariables = @()
    )

    $escapedName = [System.Security.SecurityElement]::Escape($AppName)
    $escapedMfr = [System.Security.SecurityElement]::Escape($Manufacturer)
    $escapedMsi = [System.Security.SecurityElement]::Escape($MsiPath)
    $bundleUpgrade = Get-DerivedBundleUpgradeCode -UpgradeCode $UpgradeCode
    $productFolder = Get-DesktopInstallFolderName `
        -AppName $AppName `
        -Manufacturer $Manufacturer `
        -InstallFolderName $InstallFolderName
    $iconAttr = ''
    if (-not [string]::IsNullOrWhiteSpace($IconPath)) {
        $iconAttr = " IconSourceFile=`"$([System.Security.SecurityElement]::Escape($IconPath))`""
    }

    $theme = 'hyperlinkLicense'
    $logoAttrs = ''
    if (-not [string]::IsNullOrWhiteSpace($LogoPath)) {
        $logoAttrs += " LogoFile=`"$([System.Security.SecurityElement]::Escape($LogoPath))`""
    }

    if (-not [string]::IsNullOrWhiteSpace($LogoSidePath)) {
        $theme = 'hyperlinkSidebarLicense'
        $logoAttrs += " LogoSideFile=`"$([System.Security.SecurityElement]::Escape($LogoSidePath))`""
    }

    if (-not [string]::IsNullOrWhiteSpace($ThemePath)) {
        $theme = 'hyperlinkSidebarLicense'
        $logoAttrs += " ThemeFile=`"$([System.Security.SecurityElement]::Escape($ThemePath))`""
    }

    # Type=formatted so WixStdBA expands well-known folders in the InstallFolder edit box.
    # Type=string shows the raw token, e.g. [ProgramFiles64Folder]MaksIT\Cluster Console.
    # Burn CSIDL folders already end with a backslash, so do not insert another one.
    # Layout is {ProgramFiles|LocalAppData}\{Manufacturer}\{product} — product folder is the
    # internal name (appName with manufacturer prefix stripped, or installFolderName).
    $folderRoot = if ($InstallScope -eq 'perUser') {
        '[LocalAppDataFolder]'
    }
    else {
        '[' + (Get-WixPerMachineProgramFilesFolderId -Architecture $Architecture) + ']'
    }

    $folderPath = if ([string]::IsNullOrWhiteSpace($Manufacturer)) {
        $folderRoot + $productFolder
    }
    else {
        $folderRoot + $Manufacturer + '\' + $productFolder
    }
    $escapedFolder = [System.Security.SecurityElement]::Escape($folderPath)
    $escapedShortcutKey = [System.Security.SecurityElement]::Escape("Software\$Manufacturer\$AppName")

    $variableLines = [System.Collections.Generic.List[string]]::new()
    $variableLines.Add("    <Variable Name=`"InstallFolder`" Type=`"formatted`" Value=`"$escapedFolder`" bal:Overridable=`"yes`" />")
    $msiPropertyLines = [System.Collections.Generic.List[string]]::new()
    $msiPropertyLines.Add('        <MsiProperty Name="INSTALLFOLDER" Value="[InstallFolder]" />')

    if ($CreateShortcuts) {
        $variableLines.Add('    <Variable Name="InstallDesktopShortcut" Type="numeric" Value="0" bal:Overridable="yes" />')
        $variableLines.Add('    <Variable Name="DesktopShortcutFound" Type="string" Value="" bal:Overridable="yes" />')
        $variableLines.Add("    <util:RegistrySearch Id=`"DesktopShortcutFoundSearch`" Variable=`"DesktopShortcutFound`" Root=`"HKCU`" Key=`"$escapedShortcutKey`" Value=`"desktop`" Result=`"exists`" />")
        $msiPropertyLines.Add('        <MsiProperty Name="INSTALLDESKTOPSHORTCUT" Value="[InstallDesktopShortcut]" />')
        $msiPropertyLines.Add('        <MsiProperty Name="DESKTOPSHORTCUTFOUND" Value="[DesktopShortcutFound]" />')
    }

    foreach ($item in @($BundleVariables)) {
        if ($null -eq $item) {
            continue
        }

        $varName = [string]$item.name
        if ([string]::IsNullOrWhiteSpace($varName)) {
            $varName = [string]$item.Name
        }

        if ([string]::IsNullOrWhiteSpace($varName)) {
            throw "WindowsInstaller bundleVariables entries require name."
        }

        $varType = [string]$item.type
        if ([string]::IsNullOrWhiteSpace($varType)) {
            $varType = [string]$item.Type
        }

        if ([string]::IsNullOrWhiteSpace($varType)) {
            $varType = 'string'
        }

        $varValue = [string]$item.value
        if ($null -eq $item.value -and $null -ne $item.Value) {
            $varValue = [string]$item.Value
        }

        $msiProp = [string]$item.msiProperty
        if ([string]::IsNullOrWhiteSpace($msiProp)) {
            $msiProp = [string]$item.MsiProperty
        }

        if ([string]::IsNullOrWhiteSpace($msiProp)) {
            $msiProp = $varName.ToUpperInvariant()
        }

        $escapedVarName = [System.Security.SecurityElement]::Escape($varName)
        $escapedVarType = [System.Security.SecurityElement]::Escape($varType)
        $escapedVarValue = [System.Security.SecurityElement]::Escape($varValue)
        $escapedMsiProp = [System.Security.SecurityElement]::Escape($msiProp)
        $variableLines.Add("    <Variable Name=`"$escapedVarName`" Type=`"$escapedVarType`" Value=`"$escapedVarValue`" bal:Overridable=`"yes`" />")
        $msiPropertyLines.Add("        <MsiProperty Name=`"$escapedMsiProp`" Value=`"[$escapedVarName]`" />")
    }

    $variablesXml = ($variableLines -join "`r`n")
    $msiPropertiesXml = ($msiPropertyLines -join "`r`n")

    # WiX v7 Bundle has no Scope attribute (WIX0004). MSI Package/@Scope plus
    # InstallFolder tokens decide per-machine vs per-user; Burn infers bundle scope.
    return @"
<?xml version="1.0" encoding="utf-8"?>
<Wix xmlns="http://wixtoolset.org/schemas/v4/wxs" xmlns:bal="http://wixtoolset.org/schemas/v4/wxs/bal" xmlns:util="http://wixtoolset.org/schemas/v4/wxs/util">
  <Bundle Name="$escapedName" Manufacturer="$escapedMfr" Version="$ProductVersion" UpgradeCode="$($bundleUpgrade.ToString('D'))"$iconAttr>
$variablesXml
    <BootstrapperApplication>
      <bal:WixStandardBootstrapperApplication Theme="$theme" LicenseUrl=""$logoAttrs />
    </BootstrapperApplication>
    <Chain>
      <MsiPackage SourceFile="$escapedMsi" Compressed="yes" Vital="yes">
$msiPropertiesXml
      </MsiPackage>
    </Chain>
  </Bundle>
</Wix>
"@
}

function ConvertTo-MsixPackageVersion {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Version
    )

    $trimmed = $Version.Trim()
    if ($trimmed -match '-') {
        throw "MsixPack version '$Version' cannot include a prerelease label. MSIX Identity Version is four numbers (X.Y.Z.0)."
    }

    $parts = @($trimmed.Split('.', [System.StringSplitOptions]::RemoveEmptyEntries))
    if ($parts.Count -lt 1 -or $parts.Count -gt 4) {
        throw "MsixPack version '$Version' must be one to four numeric fields."
    }

    $numbers = [System.Collections.Generic.List[int]]::new()
    foreach ($part in $parts) {
        $number = 0
        if (-not [int]::TryParse($part, [ref]$number) -or $number -lt 0 -or $number -gt 65535) {
            throw "MsixPack version '$Version' has a field outside 0..65535."
        }

        $numbers.Add($number)
    }

    while ($numbers.Count -lt 4) {
        $numbers.Add(0)
    }

    return ($numbers -join '.')
}

function Assert-MsixPackageName {
    param(
        [Parameter(Mandatory = $true)]
        [string]$PackageName
    )

    if ($PackageName.Length -lt 3 -or $PackageName.Length -gt 50) {
        throw "MsixPack packageName must be 3 to 50 characters: $PackageName"
    }

    if ($PackageName -notmatch '^[A-Za-z0-9][A-Za-z0-9\.\-]*[A-Za-z0-9]$' -or $PackageName.Contains('..')) {
        throw "MsixPack packageName must be letters, digits, hyphens, and single dots: $PackageName"
    }
}

function New-MsixManifestXml {
    param(
        [Parameter(Mandatory = $true)]
        [string]$PackageName,

        [Parameter(Mandatory = $true)]
        [string]$Publisher,

        [Parameter(Mandatory = $true)]
        [string]$PackageVersion,

        [Parameter(Mandatory = $true)]
        [string]$ProcessorArchitecture,

        [Parameter(Mandatory = $true)]
        [string]$DisplayName,

        [Parameter(Mandatory = $true)]
        [string]$PublisherDisplayName,

        [Parameter(Mandatory = $true)]
        [string]$ExecutableName,

        [Parameter(Mandatory = $false)]
        [string]$Description,

        [Parameter(Mandatory = $false)]
        [string]$Language = 'en-us'
    )

    $escape = {
        param([string]$Value)
        return [System.Security.SecurityElement]::Escape($Value)
    }

    $safeDescription = if ([string]::IsNullOrWhiteSpace($Description)) { $DisplayName } else { $Description }
    $exe = [System.IO.Path]::GetFileName($ExecutableName)

    return @"
<?xml version="1.0" encoding="utf-8"?>
<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10" xmlns:uap="http://schemas.microsoft.com/appx/manifest/uap/windows10" xmlns:rescap="http://schemas.microsoft.com/appx/manifest/foundation/windows10/restrictedcapabilities" IgnorableNamespaces="uap rescap">
  <Identity Name="$(& $escape $PackageName)" Publisher="$(& $escape $Publisher)" Version="$(& $escape $PackageVersion)" ProcessorArchitecture="$(& $escape $ProcessorArchitecture)" />
  <Properties>
    <DisplayName>$(& $escape $DisplayName)</DisplayName>
    <PublisherDisplayName>$(& $escape $PublisherDisplayName)</PublisherDisplayName>
    <Logo>Assets\StoreLogo.png</Logo>
  </Properties>
  <Dependencies>
    <TargetDeviceFamily Name="Windows.Desktop" MinVersion="10.0.17763.0" MaxVersionTested="10.0.26100.0" />
  </Dependencies>
  <Resources>
    <Resource Language="$(& $escape $Language)" />
  </Resources>
  <Applications>
    <Application Id="App" Executable="$(& $escape $exe)" EntryPoint="Windows.FullTrustApplication">
      <uap:VisualElements DisplayName="$(& $escape $DisplayName)" Description="$(& $escape $safeDescription)" BackgroundColor="transparent" Square150x150Logo="Assets\Square150x150Logo.png" Square44x44Logo="Assets\Square44x44Logo.png" />
    </Application>
  </Applications>
  <Capabilities>
    <rescap:Capability Name="runFullTrust" />
  </Capabilities>
</Package>
"@
}

function Copy-MsixPackageLogos {
    param(
        [Parameter(Mandatory = $true)]
        [string]$IconPath,

        [Parameter(Mandatory = $true)]
        [string]$AssetsDirectory
    )

    if (-not (Test-Path -LiteralPath $IconPath -PathType Leaf)) {
        throw "MsixPack iconPath not found: $IconPath"
    }

    New-Item -ItemType Directory -Path $AssetsDirectory -Force | Out-Null
    $sizes = [ordered]@{
        'Square44x44Logo.png'   = 44
        'StoreLogo.png'         = 50
        'Square150x150Logo.png' = 150
    }

    $drew = $false
    try {
        Add-Type -AssemblyName System.Drawing -ErrorAction Stop
        $image = [System.Drawing.Image]::FromFile((Resolve-Path -LiteralPath $IconPath).Path)
        try {
            foreach ($name in @($sizes.Keys)) {
                $size = [int]$sizes[$name]
                $bitmap = New-Object System.Drawing.Bitmap $size, $size
                try {
                    $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
                    try {
                        $graphics.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
                        $graphics.Clear([System.Drawing.Color]::Transparent)
                        $graphics.DrawImage($image, 0, 0, $size, $size)
                    }
                    finally {
                        $graphics.Dispose()
                    }

                    $bitmap.Save((Join-Path $AssetsDirectory $name), [System.Drawing.Imaging.ImageFormat]::Png)
                }
                finally {
                    $bitmap.Dispose()
                }
            }

            $drew = $true
        }
        finally {
            $image.Dispose()
        }
    }
    catch {
        $drew = $false
    }

    if ($drew) {
        return
    }

    foreach ($name in @($sizes.Keys)) {
        Copy-Item -LiteralPath $IconPath -Destination (Join-Path $AssetsDirectory $name) -Force
    }
}

Export-ModuleMember -Function `
    ConvertTo-WixIdentifier, `
    Get-MsiProductVersion, `
    Get-DesktopInstallFolderName, `
    Get-WixArchitectureFromRuntimeIdentifier, `
    Get-WixPerMachineProgramFilesFolderId, `
    Get-PluginPropertyValue, `
    Resolve-DesktopPublishDirectory, `
    Merge-DesktopPublishDirectories, `
    Resolve-DesktopExecutablePath, `
    Get-WixFileComponentGuid, `
    Assert-DesktopPublishFiles, `
    New-WixPackageXml, `
    ConvertTo-MsixPackageVersion, `
    Assert-MsixPackageName, `
    New-MsixManifestXml, `
    Copy-MsixPackageLogos, `
    Get-DerivedBundleUpgradeCode, `
    New-WixBundleXml, `
    Get-DefaultFlatpakFinishArgs, `
    New-FlatpakDesktopEntry, `
    Copy-FlatpakHicolorIcons, `
    New-FlatpakMetainfoXml, `
    Set-FlatpakMetainfoRelease, `
    New-FlatpakManifestObject, `
    New-FlatpakLaunchScript, `
    Assert-FlatpakAppId, `
    ConvertTo-ShSingleQuoted, `
    ConvertTo-UnixLineEndings, `
    ConvertTo-WslMountPath, `
    ConvertFrom-WslMountPath, `
    ConvertFrom-WslText, `
    ConvertFrom-WslListOutput, `
    Test-WslDistroBlockedForFlatpak, `
    Assert-WslDistroAllowedForFlatpak, `
    Test-WslDistroInstalled, `
    Get-FlatpakBuilderShellLines, `
    New-WslFlatpakBuildScript
