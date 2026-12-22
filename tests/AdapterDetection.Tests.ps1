#requires -Version 5.1
# Offline regression checks: load function definitions only, never Start-Beskar.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$tokens = $null
$errors = $null
$source = Join-Path (Split-Path $PSScriptRoot -Parent) 'NetworkManager.ps1'
$ast = [System.Management.Automation.Language.Parser]::ParseFile($source, [ref]$tokens, [ref]$errors)
if (@($errors).Count) { throw ($errors | Out-String) }
foreach ($statement in $ast.EndBlock.Statements) {
    if ($statement -is [System.Management.Automation.Language.FunctionDefinitionAst]) {
        . ([scriptblock]::Create($statement.Extent.Text))
    }
}

$script:Properties = @()
$script:ReadFailure = $false
$script:Writes = 0
$script:Saved = $null
$script:AdapterName = 'Test Ethernet'
$script:AdapterGuid = 'original-guid'
$script:AdapterIndex = 7
$script:Restarts = 0
$script:AdapterCapability = $null
$script:VlanProperty = $null
$script:Adapters = @([pscustomobject]@{ Name = $script:AdapterName; InterfaceGuid = $script:AdapterGuid; ifIndex = 7 })

# Every external dependency used below is replaced, including disk writes.
function Get-NetAdapterAdvancedProperty {
    param($Name, $RegistryKeyword, [switch]$AllProperties, $ErrorAction)
    if ($script:ReadFailure) { throw 'Simulated driver read failure' }
    if ($RegistryKeyword) {
        return @($script:Properties | Where-Object { $_.RegistryKeyword -eq $RegistryKeyword })
    }
    return $script:Properties
}
function Get-NetAdapter {
    param($Name, [switch]$Physical, $ErrorAction)
    if ($Name) { return @($script:Adapters | Where-Object { $_.Name -eq $Name }) }
    return $script:Adapters
}
function Get-AdapterDriverMetadata {
    param($Name)
    return [pscustomobject]@{
        Name = $script:AdapterName; InterfaceGuid = $script:AdapterGuid
        MatchingDeviceId = 'test-device'; DriverVersion = 'test-version'
        ProviderName = 'test-provider'; InterfaceDescription = 'test-description'
    }
}
function Save-DetectedAdapterCapability { param($Capability) $script:Saved = $Capability }
function Find-SavedAdapterCapability { throw 'Detection must not trust cached capabilities' }
function Set-NetAdapterAdvancedProperty {
    param($Name, $RegistryKeyword, $RegistryValue, [switch]$NoRestart, $ErrorAction)
    $property = @($script:Properties | Where-Object { $_.RegistryKeyword -eq $RegistryKeyword }) | Select-Object -First 1
    if ($null -eq $property) { throw "Mock VLAN property '$RegistryKeyword' not found" }
    $script:Writes++
    $property.RegistryValue = @($RegistryValue)
}
function Remove-NetAdapterAdvancedProperty {
    param($Name, $RegistryKeyword, [switch]$NoRestart, $Confirm, $ErrorAction)
    $property = @($script:Properties | Where-Object { $_.RegistryKeyword -eq $RegistryKeyword }) | Select-Object -First 1
    if ($null -eq $property) { throw "Mock VLAN property '$RegistryKeyword' not found" }
    $script:Writes++
    $property.RegistryValue = $null
}
function Restart-NetAdapter { param($InputObject, $Confirm, $ErrorAction) $script:Restarts++ }
function Start-Sleep { param($Milliseconds, $Seconds) }
function Write-OperationLog { param($Action, $Result, $Details) }
function Assert-True { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }
function Assert-Throws {
    param([scriptblock]$Action, [string]$Pattern)
    $caught = $false
    try { & $Action } catch {
        $caught = $true
        if ($_.Exception.Message -notmatch $Pattern) { throw }
    }
    Assert-True $caught 'Expected operation to fail'
}
function New-DriverProperty {
    param($Keyword, $DisplayName, $Value, [bool]$Optional = $false, $Default = $null)
    return [pscustomobject]@{
        RegistryKeyword = $Keyword; DisplayName = $DisplayName; RegistryValue = $Value
        Optional = $Optional; DefaultRegistryValue = $Default
    }
}

# Intel: a tagging switch is never a VLAN ID; a hidden name is unconfirmed.
$priority = New-DriverProperty '*PriorityVLANTag' 'Packet Priority & VLAN' @('3')
$intel = New-DriverProperty 'IntelANSVlanID' '' $null
$script:Properties = @($priority, $intel)
Update-SelectedAdapterCapability
Assert-True (-not $script:AdapterCapability.SupportsVlan) 'Hidden Intel property accepted as supported'
Assert-True ($script:AdapterCapability.VlanKeyword -eq 'IntelANSVlanID') 'Diagnostic candidate missing'
Assert-True (@(Get-VlanCandidateProperties -Name $script:AdapterName).Count -eq 1) 'Priority switch became a candidate'
Assert-Throws { Set-RequestedVlan -Value 123 } 'VLAN ID'
Set-RequestedVlan -Value $null
Assert-True ($script:Writes -eq 0) 'Empty hidden property or priority switch was modified'

# An unknown nonempty value must not be silently ignored or reset to zero.
$intel.RegistryValue = @('123')
Assert-Throws { Set-RequestedVlan -Value $null } 'IntelANSVlanID'
Assert-True ($script:Writes -eq 0) 'Unknown nonempty VLAN was changed'

# Verified ASIX/Realtek-style VLAN properties are removed to clear VLAN.
$script:Properties = @(New-DriverProperty 'VLAN_ID' 'VLAN ID' @('1217') $true)
Update-SelectedAdapterCapability
Assert-True ($script:AdapterCapability.DisableMethod -eq 'RemoveProperty') 'Optional VLAN property was not configured for removal'
Set-RequestedVlan -Value $null
Assert-True (Test-VlanIsDisabled) 'Optional VLAN property was not removed'

# The same property can be configured again after removal.
$script:Properties = @(New-DriverProperty 'VLAN_ID' 'VLAN ID' @('1217') $true @('0'))
Update-SelectedAdapterCapability
Assert-True $script:AdapterCapability.SupportsVlan 'ASIX not detected'
Assert-True ($script:AdapterCapability.DisableMethod -eq 'RemoveProperty') 'ASIX removal contract lost'
Set-RequestedVlan -Value $null
Assert-True (Test-VlanIsDisabled) 'ASIX VLAN not disabled'
Set-RequestedVlan -Value 1212
Assert-True ((Get-CurrentVlanRawValue) -eq '1212') 'ASIX VLAN not set'

# A driver-declared default is reevaluated; no saved Unknown can override it.
$script:Properties = @(New-DriverProperty 'RegVlanID' 'VLAN ID' @('200') $false @('0'))
Update-SelectedAdapterCapability
Assert-True ($script:AdapterCapability.DisableMethod -eq 'SetValue') 'Fresh default ignored'
Set-RequestedVlan -Value $null
Assert-True ((Get-CurrentVlanRawValue) -eq '0') 'Declared disabled value not applied'

# A previously supported keyword disappearing must invalidate old capability.
$script:Properties = @($priority)
Update-SelectedAdapterCapability
Assert-True (-not $script:AdapterCapability.SupportsVlan) 'Stale capability survived rescan'
Assert-True ($null -eq $script:AdapterCapability.VlanKeyword) 'Stale keyword survived rescan'
Set-RequestedVlan -Value $null

# Read errors cannot be interpreted as absence of VLAN or use stale state.
$script:ReadFailure = $true
Assert-Throws { Update-SelectedAdapterCapability } 'Simulated driver read failure'
Assert-True ($null -eq $script:AdapterCapability) 'Stale state survived failed scan'
Assert-Throws { Test-VlanIsDisabled } 'Simulated driver read failure'
$script:ReadFailure = $false

# Disappearance and replacement under the same alias require re-selection.
$script:Adapters = @()
Assert-Throws { Update-SelectedAdapterCapability } 'adapter'
$script:Adapters = @([pscustomobject]@{ Name = $script:AdapterName; InterfaceGuid = 'replacement-guid'; ifIndex = 7 })
Assert-Throws { Update-SelectedAdapterCapability } 'adapter'

# Optional PingTarget omitted by the profile wizard is valid under StrictMode.
$EnablePing = $true
Test-ProfileConnection -Profile ([pscustomobject]@{ Name = 'local' })

# Exercise the public apply path, with IPv4 and console output intercepted.
$ThemeAccent = $ThemeMuted = $ThemeText = $ThemeSuccess = $ThemeError = $ThemeWarning = 'Gray'
$ShowDeviceInfo = $true
$script:IpWrites = 0
$script:ApplyResult = ''
$script:Operations = @()
$script:FailOnIpv4Write = 0
function Show-Header {}
function Write-Line {}
function Pause-Menu {}
function Write-Color { param($Text, $Color, [switch]$NoNewline) }
function Invoke-NetshAddress {
    param($IP, $Mask, $Gateway, $Operation, $Store)
    $script:IpWrites++
    $script:Operations += ('IPv4:{0}:{1}:{2}' -f $Operation, $IP, $Store)
    if ($script:FailOnIpv4Write -eq $script:IpWrites) {
        throw "Simulated IPv4 failure on write $script:IpWrites"
    }
}
function Add-ProfileRoute {
    param($Route, [bool]$Persistent = $false)
    $script:Operations += ('Route:{0}:{1}:{2}:Persistent={3}' -f `
        $Route.Destination, $Route.Mask, $Route.Gateway, $Persistent)
}
function Write-OperationLog {
    param($Action, $Result, $Details)
    if ($Action -eq 'ApplyProfile') { $script:ApplyResult = $Result }
}
$profile = [pscustomobject]@{
    Name = 'local'; Mode = 'Network'; VLAN = $null
    IP = '192.168.123.12'; Mask = '255.255.255.0'; Gateway = '192.168.123.1'
}
Apply-Profile -Profile $profile
Assert-True ($script:IpWrites -eq 0 -and $script:ApplyResult -eq 'Error') 'Replacement was not blocked before IPv4'
$script:Adapters = @([pscustomobject]@{ Name = $script:AdapterName; InterfaceGuid = $script:AdapterGuid; ifIndex = 7 })
$intel.RegistryValue = $null
$script:Properties = @($priority, $intel)
Apply-Profile -Profile $profile
Assert-True ($script:IpWrites -eq 1 -and $script:ApplyResult -eq 'Success') 'Untagged profile without PingTarget failed'
$profile.VLAN = 100
Apply-Profile -Profile $profile
Assert-True ($script:IpWrites -eq 1 -and $script:ApplyResult -eq 'Error') 'Unsupported tagged profile changed IPv4'

# Offline application paths: every network writer above is a mock.
$script:Operations = @()
$script:IpWrites = 0
$script:FailOnIpv4Write = 0
$multiAddressProfile = [pscustomobject]@{
    Name = 'multi-address'; Mode = 'MultiAddress'; VLAN = $null
    Addresses = @(
        [pscustomobject]@{ IP = '192.168.123.20'; Mask = '255.255.255.0' },
        [pscustomobject]@{ IP = '192.168.123.21'; Mask = '255.255.255.0' }
    )
}
Apply-Profile -Profile $multiAddressProfile
Assert-True ($script:ApplyResult -eq 'Success') 'MultiAddress profile failed offline'
Assert-True (($script:Operations -join ',') -eq 'IPv4:set:192.168.123.20:active,IPv4:add:192.168.123.21:active') 'MultiAddress command sequence is incorrect'

$script:Operations = @()
$routesProfile = [pscustomobject]@{
    Name = 'routes'; Mode = 'Routes'; Persistent = $true
    Routes = @(
        [pscustomobject]@{ Destination = '10.10.0.0'; Mask = '255.255.0.0'; Gateway = '192.168.123.1' },
        [pscustomobject]@{ Destination = '172.16.5.0'; Mask = '255.255.255.0'; Gateway = '192.168.123.1' }
    )
}
Apply-Profile -Profile $routesProfile
Assert-True ($script:ApplyResult -eq 'Success') 'Routes profile failed offline'
Assert-True (($script:Operations -join ',') -eq 'Route:10.10.0.0:255.255.0.0:192.168.123.1:Persistent=True,Route:172.16.5.0:255.255.255.0:192.168.123.1:Persistent=True') 'Routes command sequence is incorrect'

$script:Operations = @()
$mixedProfile = [pscustomobject]@{
    Name = 'mixed'; Mode = 'Mixed'; VLAN = $null; Persistent = $false
    Addresses = @(
        [pscustomobject]@{ IP = '192.168.123.30'; Mask = '255.255.255.0' },
        [pscustomobject]@{ IP = '192.168.123.31'; Mask = '255.255.255.0' }
    )
    Routes = @(
        [pscustomobject]@{ Destination = '10.20.0.0'; Mask = '255.255.0.0'; Gateway = '192.168.123.1' }
    )
}
Apply-Profile -Profile $mixedProfile
Assert-True ($script:ApplyResult -eq 'Success') 'Mixed profile failed offline'
Assert-True (($script:Operations -join ',') -eq 'IPv4:set:192.168.123.30:active,IPv4:add:192.168.123.31:active,Route:10.20.0.0:255.255.0.0:192.168.123.1:Persistent=False') 'Mixed must apply addresses before routes'

# A failing second address is reported; the first successful write remains and
# no route is attempted. This documents the deliberate no-rollback behaviour.
$script:Operations = @()
$script:IpWrites = 0
$script:FailOnIpv4Write = 2
Apply-Profile -Profile $mixedProfile
Assert-True ($script:ApplyResult -eq 'Error') 'IPv4 writer failure was not reported'
Assert-True (($script:Operations -join ',') -eq 'IPv4:set:192.168.123.30:active,IPv4:add:192.168.123.31:active') 'Mixed continued after an IPv4 failure'
$script:FailOnIpv4Write = 0
Assert-True (Test-SubnetMaskText -Value '255.255.255.0') 'Valid subnet mask rejected'
Assert-True (-not (Test-SubnetMaskText -Value '255.0.255.0')) 'Non-contiguous subnet mask accepted'
Assert-True ((Convert-PrefixToMask -PrefixLength 24) -eq '255.255.255.0') 'Prefix /24 conversion failed'
Assert-True (Test-PingTargetText -Value '192.168.1.10') 'Valid IPv4 target rejected'
Assert-True (Test-PingTargetText -Value 'plc-01') 'Valid short host name rejected'
Assert-True (Test-PingTargetText -Value 'plc-01.local') 'Valid DNS name rejected'
Assert-True (-not (Test-PingTargetText -Value 'adasdas123132c..123213')) 'Invalid DNS name accepted'
Assert-True (-not (Test-PingTargetText -Value 'plc 01')) 'Host name with spaces accepted'
$duplicateAddresses = [pscustomobject]@{
    Name = 'duplicate-addresses'; Mode = 'MultiAddress'; VLAN = $null
    Addresses = @(
        [pscustomobject]@{ IP = '192.168.123.12'; Mask = '255.255.255.0' },
        [pscustomobject]@{ IP = '192.168.123.12'; Mask = '255.255.255.0' }
    )
}
Assert-Throws { Test-ProfilePreflight -Profile $duplicateAddresses | Out-Null } 'Addresses\[2\]'
$duplicateRoutes = [pscustomobject]@{
    Name = 'duplicate-routes'; Mode = 'Routes'; Persistent = $false
    Routes = @(
        [pscustomobject]@{ Destination = '10.10.0.0'; Mask = '255.255.0.0'; Gateway = '192.168.123.1' },
        [pscustomobject]@{ Destination = '10.10.0.0'; Mask = '255.255.0.0'; Gateway = '192.168.123.1' }
    )
}
Assert-Throws { Test-ProfilePreflight -Profile $duplicateRoutes | Out-Null } 'Routes\[2\]'
Write-Output 'PASS: Intel, ASIX, adapter replacement, Network/MultiAddress/Routes/Mixed offline application, PingTarget, duplicate profiles, subnet masks and preflight.'
