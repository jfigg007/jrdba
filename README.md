# JrDba

A "junior DBA" for SQL Server AlwaysOn fleets. It reads its server list from your Central Management Server, checks the routine hygiene that gets overlooked, fixes the safe things when you tell it to, and emails the report through Database Mail.

## Checks

| Check | Fix with `-Fix` | Always flagged for review |
|---|---|---|
| `Logins` | Creates logins missing on AG secondaries (same SID + password hash) | SID mismatches, password differences |
| `AgentJobs` | Copies jobs missing on secondaries, **created disabled** | Jobs only on a secondary |
| `OrphanedUsers` | Remaps SQL users to a same-named SQL login | Users with no matching login |
| `ConfigRules` | Report only | Rule violations, primary/secondary parity, pending RECONFIGURE |

## Usage

```powershell
# Nightly: every CMS server, read-only, report by Database Mail
.\Invoke-JrDba.ps1

# Preview what a fix would do
.\Invoke-JrDba.ps1 -Fix Logins -AvailabilityGroup AG1 -WhatIf

# Fix it
.\Invoke-JrDba.ps1 -Fix Logins -AvailabilityGroup AG1

# Fix several, asking before each change, on part of the fleet
.\Invoke-JrDba.ps1 -Fix Logins, OrphanedUsers, AgentJobs -CmsGroup 'Prod*' -Confirm

# Run only some checks, or target specific servers
.\Invoke-JrDba.ps1 -Checks ConfigRules -SqlInstance 'SQLPROD0*'

# Check rule files without touching any server
.\Invoke-JrDba.ps1 -ValidateRules
```

Fixes only happen when you pass `-Fix`, or list the check under `AutoFix` in the config. Every report shows who ran it, from where, and what was fixed.

## Setup

1. Install [dbatools](https://dbatools.io) on the box that runs it.
2. Edit `JrDba.config.psd1`: CMS server and groups, mail recipients, output path.
3. Database Mail must be configured on the sending instance (the CMS by default).
4. Schedule it nightly (SQL Agent or Task Scheduler) under a gMSA with sysadmin on the targets.

## Rules

Config checks live in `.psd1` rule files. No script changes to add or change one. See `Rules\00-Template.psd1` for the full schema.

```powershell
@{
    Name    = 'MAXDOP per Microsoft guidance'
    Source  = 'Configuration'          # Configuration | Query | Fact
    Setting = 'max degree of parallelism'
    Rule    = 'Between'                # Equals | NotEquals | Min | Max | Between | In | Expression
    Min     = 1
    Max     = '[math]::Min(8, $Facts.CpuPerNuma)'
    Groups  = @('Prod*')               # optional: CMS groups it applies to
}
```

**Portable and layered.** `RulesPath` lists several locations, loaded in order. Keep the team baseline on a share or in this repo, and put per-environment tweaks in a later folder. A later rule with the same `Name` only needs the keys it changes:

```powershell
@{ Name = 'Cost threshold for parallelism'; Min = 40 }
@{ Name = 'Remote DAC enabled'; Enabled = $false }
```

> Rule files can contain PowerShell and T-SQL. Restrict write access to every rules location.
