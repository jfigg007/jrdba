@{
    # ---------------------------------------------------------------
    # JrDba configuration
    # ---------------------------------------------------------------

    # Instances to scan. AG listeners or any replica work - AGs and their
    # replicas are discovered automatically. Non-AG instances get the
    # config-drift and orphaned-user checks only.
    Instances = @(
        'SQLDEV01'   # replace with your instances
        # 'AG1-LISTENER'
        # 'SQLSTANDALONE01'
    )

    # Report = read-only, lists what it WOULD change.
    # Fix    = applies the safe fixes enabled under AutoFix below.
    # (Can be overridden with -Mode on the command line.)
    Mode = 'Report'

    # Per-check auto-fix switches (only used in Fix mode).
    AutoFix = @{
        LoginSync     = $true    # create logins missing on secondaries (Copy-DbaLogin keeps SID + password hash)
        AgentJobs     = $true    # copy jobs missing on secondaries, created DISABLED for review
        OrphanedUsers = $false   # remap SQL users to a same-named SQL login (ALTER USER ... WITH LOGIN)
        # Config rules are always report-only by design.
    }

    # dbatools 2.x encrypts connections by default. Set $true if your
    # instances use self-signed / untrusted certificates.
    TrustServerCertificate = $true

    # Wildcard patterns (-like) to skip.
    Exclude = @{
        Logins    = @('sa', '##*', 'NT SERVICE\*', 'NT AUTHORITY\*', 'BUILTIN\*')
        Jobs      = @('syspolicy_purge_history', 'DBA - Local Only*')
        Databases = @()
    }

    # Folder of config rule files (*.psd1). Empty = .\Rules next to the script.
    # Add checks there - see Rules\00-Template.psd1. No script changes needed.
    RulesPath = ''

    # Settings ignored when comparing AG replicas to their primary.
    # Add anything you intentionally run differently per replica.
    ConfigParityIgnore = @(
        'show advanced options'
        'user connections'
    )

    # Output folder - each run gets a timestamped subfolder with
    # findings.csv, findings.json, report.html and a transcript.
    OutputPath = 'D:\DBA\JrDba\Runs'

    # Email (leave SmtpServer empty to skip).
    Mail = @{
        SmtpServer = ''          # e.g. 'smtp.yourdomain.local'
        From       = 'jrdba@yourdomain.com'
        To         = @('you@yourdomain.com')
        SubjectTag = 'PROD'
    }
}
