# JrDba

A nightly "junior DBA" for SQL Server AlwaysOn fleets. It runs on a schedule, handles the safe hygiene work, and sends a report listing what it changed and what needs your review.

## Checks

| Check | Fixes automatically (Fix mode) | Flags for review |
|---|---|---|
| Login sync | Creates logins missing on AG secondaries (same SID + password hash) | SID mismatches, password differences |
| Agent jobs | Copies jobs missing on secondaries, **created disabled** | Jobs only on a secondary |
| Orphaned users | Remaps SQL users to a same-named SQL login (opt-in) | Users with no matching login |
| Config rules | Nothing - report only | Anything that breaks a rule in `Rules\*.psd1`, plus primary/secondary parity |

## Usage

```powershell
.\Invoke-JrDba.ps1              # Report mode - read-only
.\Invoke-JrDba.ps1 -Mode Fix    # apply the fixes enabled under AutoFix
```

Requires [dbatools](https://dbatools.io). Run nightly via Task Scheduler or SQL Agent under a gMSA with sysadmin on the targets.

Each run writes `report.html`, `findings.csv`, `findings.json` and a transcript to a timestamped folder, and can email the report.

## Adding config checks

Drop a rule into any file in `Rules\`. No script changes. See `Rules\00-Template.psd1` for the full schema.

```powershell
@{
    Name    = 'MAXDOP per Microsoft guidance'
    Source  = 'Configuration'          # Configuration | Query | Fact
    Setting = 'max degree of parallelism'
    Rule    = 'Between'                # Equals | NotEquals | Min | Max | Between | In | Expression
    Min     = 1
    Max     = '[math]::Min(8, $Facts.CpuPerNuma)'
}
```

Values containing `$` are evaluated per server, using facts like `$Facts.PhysicalMemoryMB`, `$Facts.CpuPerNuma` and `$Facts.MajorVersion`.

> Rule files can contain PowerShell and T-SQL. Restrict write access to the `Rules` folder.
