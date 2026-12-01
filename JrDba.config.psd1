@{
    # ---------------------------------------------------------------
    # JrDba configuration
    # ---------------------------------------------------------------

    # Central Management Server. Every server registered in the selected
    # groups is checked; AGs and replicas are discovered automatically.
    Cms = @{
        Server         = 'CMSSERVER01'      # your CMS instance
        Groups         = @()                # wildcards on the CMS group path, e.g. 'Prod*', 'Prod\AG*'. Empty = all.
        ExcludeGroups  = @()                # e.g. 'Decom*', 'Vendor*'
        ExcludeServers = @()                # e.g. 'OLDSQL*'
    }

    # Extra instances not registered in CMS (optional).
    Instances = @()

    # Checks to fix automatically on EVERY run (e.g. the nightly job).
    # Leave empty for report-only nights and use -Fix when you want fixes.
    # Options: 'Logins', 'AgentJobs', 'OrphanedUsers'
    AutoFix = @()

    # dbatools 2.x encrypts connections by default. Set $true if your
    # instances use self-signed / untrusted certificates.
    TrustServerCertificate = $true

    # Wildcard patterns (-like) to skip.
    Exclude = @{
        Logins    = @('sa', '##*', 'NT SERVICE\*', 'NT AUTHORITY\*', 'BUILTIN\*')
        Jobs      = @('syspolicy_purge_history', 'DBA - Local Only*')
        Databases = @()
    }

    # Rule locations, loaded in order. A rule with the same Name in a later
    # location overrides the earlier one (only the keys you list change).
    # Typical setup: team baseline on a share, then this server's tweaks.
    RulesPath = @(
        'Rules'                              # relative to the script folder
        # '\\fileshare\DBA\JrDba\Rules'       # shared team baseline
        # 'Rules.Local'                       # local overrides
    )

    # Settings ignored when comparing AG replicas to their primary.
    ConfigParityIgnore = @(
        'show advanced options'
        'user connections'
    )

    # Each run writes report.html, findings.csv, findings.json and a
    # transcript to a timestamped folder here.
    OutputPath = 'D:\DBA\JrDba\Runs'

    Mail = @{
        Method        = 'DbMail'            # DbMail | Smtp | None
        DbMailServer  = ''                  # instance that sends it; empty = the CMS server
        DbMailProfile = ''                  # empty = that instance's default public profile
        To            = @('you@yourdomain.com')
        SubjectTag    = 'PROD'
        SendWhen      = 'Always'            # Always | Findings (skip the email on a clean run)
        AttachCsv     = $false              # $true needs OutputPath readable by the mail server's SQL service

        # Only used when Method = 'Smtp'
        SmtpServer    = ''
        From          = 'jrdba@yourdomain.com'
    }
}
