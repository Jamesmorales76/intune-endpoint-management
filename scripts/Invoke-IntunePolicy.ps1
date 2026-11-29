<#
.SYNOPSIS
    Export, apply, or drift-check Intune Settings Catalog policies as JSON using Microsoft Graph.

.DESCRIPTION
    Keeps Intune configuration policies in version control.
      Export : saves a tenant policy to a scrubbed JSON file (IDs and timestamps removed).
      Apply  : creates the policy from a JSON file, or updates it if a policy with the same name exists.
      Diff   : compares a JSON file with the live tenant policy and exits 1 if they differ (drift check).

    Works on Settings Catalog policies (deviceManagement/configurationPolicies).

.PARAMETER Action
    Export, Apply, or Diff.

.PARAMETER Name
    Export: display name of the tenant policy to export.

.PARAMETER Path
    Export: output .json file. Apply/Diff: input .json file (or a folder of .json files).

.PARAMETER GroupId
    Apply (optional): Entra group object ID to assign the policy to. Without it, the policy is created unassigned.

.EXAMPLE
    ./Invoke-IntunePolicy.ps1 -Action Export -Name "Windows - Baseline - LAPS" -Path ./policies/windows-laps.json

.EXAMPLE
    ./Invoke-IntunePolicy.ps1 -Action Apply -Path ./policies/windows-laps.json -WhatIf

.EXAMPLE
    ./Invoke-IntunePolicy.ps1 -Action Diff -Path ./policies
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory)][ValidateSet('Export', 'Apply', 'Diff')][string]$Action,
    [string]$Name,
    [Parameter(Mandatory)][string]$Path,
    [string]$GroupId
)

$ErrorActionPreference = 'Stop'
$base = 'https://graph.microsoft.com/beta/deviceManagement/configurationPolicies'

# Fields Graph returns that must not be committed or sent back on create.
$readOnly = @('id', 'createdDateTime', 'lastModifiedDateTime', 'settingCount', 'isAssigned',
              'creationSource', 'priorityMetaData', '@odata.context', 'settings@odata.context', 'settings@odata.count')

function Connect-Graph {
    if (-not (Get-Module -ListAvailable -Name Microsoft.Graph.Authentication)) {
        throw 'Install the module first: Install-Module Microsoft.Graph.Authentication -Scope CurrentUser'
    }
    $scope = if ($Action -eq 'Apply') { 'DeviceManagementConfiguration.ReadWrite.All' } else { 'DeviceManagementConfiguration.Read.All' }
    $ctx = Get-MgContext
    if (-not $ctx -or ($ctx.Scopes -notcontains $scope -and $ctx.Scopes -notcontains 'DeviceManagementConfiguration.ReadWrite.All')) {
        Connect-MgGraph -Scopes $scope -NoWelcome
    }
}

function Get-GraphPaged([string]$Uri) {
    $items = @()
    while ($Uri) {
        $page = Invoke-MgGraphRequest -Method GET -Uri $Uri
        $items += $page.value
        $Uri = $page.'@odata.nextLink'
    }
    $items
}

function Find-Policy([string]$PolicyName) {
    $safe = $PolicyName.Replace("'", "''")
    $uri = "$base`?`$filter=name eq '$([uri]::EscapeDataString($safe))'&`$select=id,name"
    @(Get-GraphPaged $uri)
}

function Get-CleanPolicy([string]$Id) {
    $policy = Invoke-MgGraphRequest -Method GET -Uri "$base/$Id"
    $settings = Get-GraphPaged "$base/$Id/settings"
    $clean = [ordered]@{}
    foreach ($key in ($policy.Keys | Sort-Object)) {
        if ($readOnly -notcontains $key) { $clean[$key] = $policy[$key] }
    }
    # Settings come back with a per-setting id; only the settingInstance is needed to recreate them.
    $clean['settings'] = @($settings | ForEach-Object { [ordered]@{ settingInstance = $_.settingInstance } })
    $clean
}

# Recursively sort hashtable keys so two objects with the same content always serialize identically.
function ConvertTo-Sorted($Value) {
    if ($Value -is [System.Collections.IDictionary]) {
        $sorted = [ordered]@{}
        foreach ($key in ($Value.Keys | Sort-Object)) { $sorted[$key] = ConvertTo-Sorted $Value[$key] }
        return $sorted
    }
    if ($Value -is [System.Collections.IEnumerable] -and $Value -isnot [string]) {
        return @($Value | ForEach-Object { ConvertTo-Sorted $_ })
    }
    return $Value
}

function ConvertTo-StableJson($Object) { ConvertTo-Sorted $Object | ConvertTo-Json -Depth 50 }

function Get-InputFiles([string]$Target) {
    if (Test-Path $Target -PathType Container) { Get-ChildItem $Target -Filter *.json -File }
    else { Get-Item $Target }
}

Connect-Graph

switch ($Action) {

    'Export' {
        if (-not $Name) { throw '-Name is required for Export.' }
        $found = Find-Policy $Name
        if ($found.Count -ne 1) { throw "Expected exactly 1 policy named '$Name', found $($found.Count)." }
        $json = ConvertTo-StableJson (Get-CleanPolicy $found[0].id)
        $dir = Split-Path -Parent $Path
        if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
        Set-Content -Path $Path -Value $json -Encoding utf8
        Write-Host "Exported '$Name' to $Path. Review it for tenant-specific values (group IDs, URLs, scope tags) before committing."
    }

    'Apply' {
        foreach ($file in Get-InputFiles $Path) {
            $desired = Get-Content $file.FullName -Raw | ConvertFrom-Json -AsHashtable
            $policyName = $desired['name']
            $existing = Find-Policy $policyName
            if ($existing.Count -gt 1) { throw "More than one policy named '$policyName'; resolve manually." }

            $body = $desired | ConvertTo-Json -Depth 50
            if ($existing.Count -eq 0) {
                if ($PSCmdlet.ShouldProcess($policyName, 'Create policy')) {
                    $new = Invoke-MgGraphRequest -Method POST -Uri $base -Body $body -ContentType 'application/json'
                    Write-Host "Created '$policyName' ($($new.id))."
                    $targetId = $new.id
                }
            }
            else {
                if ($PSCmdlet.ShouldProcess($policyName, 'Update policy')) {
                    Invoke-MgGraphRequest -Method PUT -Uri "$base/$($existing[0].id)" -Body $body -ContentType 'application/json'
                    Write-Host "Updated '$policyName' ($($existing[0].id))."
                    $targetId = $existing[0].id
                }
            }

            if ($GroupId -and $targetId -and $PSCmdlet.ShouldProcess($policyName, "Assign to group $GroupId")) {
                $assign = @{ assignments = @(@{ target = @{ '@odata.type' = '#microsoft.graph.groupAssignmentTarget'; groupId = $GroupId } }) } | ConvertTo-Json -Depth 10
                Invoke-MgGraphRequest -Method POST -Uri "$base/$targetId/assign" -Body $assign -ContentType 'application/json'
                Write-Host "Assigned '$policyName' to group $GroupId."
            }
            Remove-Variable targetId -ErrorAction SilentlyContinue
        }
    }

    'Diff' {
        $drift = $false
        foreach ($file in Get-InputFiles $Path) {
            $desired = Get-Content $file.FullName -Raw | ConvertFrom-Json -AsHashtable
            $policyName = $desired['name']
            $existing = Find-Policy $policyName
            if ($existing.Count -ne 1) {
                Write-Host "MISSING  $policyName (found $($existing.Count) in tenant)"; $drift = $true; continue
            }
            $live = ConvertTo-StableJson (Get-CleanPolicy $existing[0].id)
            $want = ConvertTo-StableJson $desired
            if ($live -ne $want) { Write-Host "DRIFT    $policyName"; $drift = $true }
            else { Write-Host "OK       $policyName" }
        }
        if ($drift) { exit 1 }
    }
}
