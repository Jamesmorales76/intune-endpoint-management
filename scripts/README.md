# Intune policy as code (Microsoft Graph)

`Invoke-IntunePolicy.ps1` keeps Intune Settings Catalog policies in version control. It uses the Microsoft Graph API to export a policy to JSON, apply that JSON to a tenant, and check a tenant for drift from what is in the repo.

| Action | What it does |
|---|---|
| `Export` | Saves a tenant policy to a JSON file, with IDs and timestamps removed so diffs stay clean |
| `Apply` | Creates the policy from JSON, or updates it in place if a policy with the same name exists. Supports `-WhatIf`. Optionally assigns it to a group |
| `Diff` | Compares JSON files with the live policies. Prints `OK`, `DRIFT` or `MISSING` and exits `1` if anything differs, so it can run in CI |

## Requirements

- PowerShell 7 or later
- `Install-Module Microsoft.Graph.Authentication -Scope CurrentUser`
- An account that can read or write Intune configuration. The script requests `DeviceManagementConfiguration.Read.All` for Export and Diff, and `DeviceManagementConfiguration.ReadWrite.All` for Apply

## Usage

```powershell
# 1. Export an existing policy
./Invoke-IntunePolicy.ps1 -Action Export -Name "Windows - Baseline - LAPS" -Path ./policies/windows-laps.json

# 2. Review the JSON, remove anything tenant-specific, commit it

# 3. Preview, then apply to a test tenant or test policy
./Invoke-IntunePolicy.ps1 -Action Apply -Path ./policies/windows-laps.json -WhatIf
./Invoke-IntunePolicy.ps1 -Action Apply -Path ./policies/windows-laps.json -GroupId <test-group-object-id>

# 4. Check for configuration drift (all files in a folder)
./Invoke-IntunePolicy.ps1 -Action Diff -Path ./policies
```

## Notes

- Targets Settings Catalog policies (`deviceManagement/configurationPolicies`) on the Graph `beta` endpoint, which Intune's newer policy types use. Older template-based profiles and compliance policies use different endpoints.
- Policies are matched by display name. Names must be unique, and the script stops if it finds more than one match.
- Apply never assigns a policy unless you pass `-GroupId`, so a new policy is created unassigned.
- Exports can contain tenant-specific values such as group IDs, URLs and scope tags. Review every file before committing, and never commit tokens or secrets.

## Next step

Run `Diff` on a schedule from GitHub Actions using workload identity federation (OIDC) with a read-only app registration, so drift fails a pipeline instead of waiting for someone to notice.
