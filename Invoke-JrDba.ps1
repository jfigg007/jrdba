<#
.SYNOPSIS
    JrDba - a "junior DBA" for SQL Server AlwaysOn fleets.

.DESCRIPTION
    Pulls its server list from your Central Management Server (and/or a static
    list), runs hygiene checks, and emails a report through Database Mail.

    Checks:
      Logins         Login drift between AG primary and secondaries.
                     Fixable: creates missing logins (same SID + password hash).
                     Flagged: SID mismatches, password differences.
      AgentJobs      Agent jobs on the primary that are missing on secondaries.
                     Fixable: copies them to the secondary DISABLED for review.
      OrphanedUsers  Database users whose SID has no matching login.
                     Fixable: remaps SQL users to a same-named SQL login.
      ConfigRules    Portable rule files (sp_configure, any T-SQL, server facts)
                     plus primary-vs-secondary parity. Report only.

    Nothing is changed unless you ask for it with -Fix, or list the check under
    AutoFix in the config for scheduled runs. -WhatIf previews fixes; -Confirm
    asks before each one.

.EXAMPLE
    .\Invoke-JrDba.ps1
    Nightly run: all checks, read-only, report by Database Mail.

.EXAMPLE
    .\Invoke-JrDba.ps1 -Fix Logins -AvailabilityGroup AG1 -WhatIf
    Preview the login fixes for AG1 only.

.EXAMPLE
    .\Invoke-JrDba.ps1 -Fix Logins, OrphanedUsers, AgentJobs -CmsGroup 'Prod*' -Confirm
    Fix all three on the Prod CMS groups, asking before each change.

.EXAMPLE
    .\Invoke-JrDba.ps1 -ValidateRules
    Check every rule file for mistakes without touching any server.

.NOTES
    Requires dbatools. Run under an account with sysadmin on the targets
    (a gMSA via SQL Agent or Task Scheduler for scheduled runs).
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'JrDba.config.psd1'),

    # Which checks to run. Default: all (or just the -Fix checks when -Fix is used).
    [ValidateSet('Logins', 'AgentJobs', 'OrphanedUsers', 'ConfigRules')]
    [string[]]$Checks,

    # Apply fixes for these checks on this run.
    [ValidateSet('Logins', 'AgentJobs', 'OrphanedUsers')]
    [string[]]$Fix,

    # Target filters (override the config/CMS list for this run). Wildcards OK.
    [string[]]$SqlInstance,
    [string[]]$AvailabilityGroup,
    [string[]]$CmsGroup,

    [switch]$ValidateRules,
    [switch]$NoEmail
)

$ErrorActionPreference = 'Stop'
$script:Findings = New-Object System.Collections.Generic.List[object]

#region ---------- Helpers ---------------------------------------------------

function Add-Finding {
    param(
        [string]$Check, [string]$AG = '', [string]$Instance = '', [string]$Object = '',
        [ValidateSet('Changed', 'WouldChange', 'Review', 'Info', 'Error')]
        [string]$Status,
        [string]$Detail
    )
    $script:Findings.Add([pscustomobject]@{
        Time = (Get-Date).ToString('s'); Check = $Check; AG = $AG; Instance = $Instance
        Object = $Object; Status = $Status; Detail = $Detail
    })
}

function Test-Like {
    param([string]$Name, [object[]]$Patterns)
    foreach ($p in $Patterns) { if ($p -and $Name -like $p) { return $true } }
    return $false
}

function Resolve-PathFromScript {
    param([string]$Path)
    if ([System.IO.Path]::IsPathRooted($Path)) { $Path } else { Join-Path $PSScriptRoot $Path }
}

#endregion

#region ---------- Config ----------------------------------------------------

$config = Import-PowerShellDataFile -Path $ConfigPath
if (-not $config.Exclude) { $config.Exclude = @{} }
if (-not $config.Mail)    { $config.Mail = @{ Method = 'None' } }
if (-not $config.Cms)     { $config.Cms = @{} }

# What gets fixed: -Fix on the command line plus AutoFix from the config
$fixSet = @()
foreach ($f in @($Fix) + @($config.AutoFix)) { if ($f -and $fixSet -notcontains $f) { $fixSet += $f } }

# What runs: -Checks, or the -Fix checks, or everything
if (-not $Checks) {
    $Checks = if ($Fix) { @($Fix) } else { @('Logins', 'AgentJobs', 'OrphanedUsers', 'ConfigRules') }
}
foreach ($f in $fixSet) { if ($Checks -notcontains $f) { $Checks += $f } }

function Test-Fix { param([string]$Check) $fixSet -contains $Check }

#endregion

#region ---------- Rules: load, layer, validate ----------------------------
#
# RulesPath can list several folders or files. They load in order, and a rule
# with the same Name in a later location overrides the earlier one. An
# override only needs the keys it changes, e.g.:
#     @{ Name = 'Cost threshold for parallelism'; Min = 40 }
#     @{ Name = 'Remote DAC enabled'; Enabled = $false }

$validSources   = @('Configuration', 'Query', 'Fact')
$validRuleTypes = @('Equals', 'NotEquals', 'Min', 'Max', 'Between', 'In', 'Expression')

function Test-RuleDefinition {
    param([hashtable]$Rule)
    if (-not $Rule.Name) { return 'Missing Name.' }
    if ($validSources -notcontains $Rule.Source) { return "Source must be one of: $($validSources -join ', ')." }
    if ($validRuleTypes -notcontains $Rule.Rule) { return "Rule must be one of: $($validRuleTypes -join ', ')." }
    if (($Rule.Source -eq 'Configuration' -or $Rule.Source -eq 'Fact') -and -not $Rule.Setting) { return "Source $($Rule.Source) needs Setting." }
    if ($Rule.Source -eq 'Query' -and -not $Rule.Query) { return 'Source Query needs Query.' }
    $needs = @{
        Equals = @('Value'); NotEquals = @('Value'); Min = @('Min'); Max = @('Max')
        Between = @('Min', 'Max'); In = @('Values'); Expression = @('Expression')
    }
    foreach ($k in $needs[$Rule.Rule]) { if (-not $Rule.ContainsKey($k)) { return "Rule type $($Rule.Rule) needs $k." } }
    foreach ($k in @('When', 'Expression', 'Value', 'Min', 'Max')) {
        $v = $Rule[$k]
        if ($v -is [string] -and ($k -eq 'When' -or $k -eq 'Expression' -or $v.Contains('$'))) {
            $tokens = $null; $errs = $null
            [System.Management.Automation.Language.Parser]::ParseInput($v, [ref]$tokens, [ref]$errs) | Out-Null
            if ($errs -and $errs.Count) { return "$k is not valid PowerShell: $($errs[0].Message)" }
        }
    }
    return $null
}

$ruleLocations = @($config.RulesPath) | Where-Object { $_ }
if (-not $ruleLocations) { $ruleLocations = @('Rules') }

$ruleIndex = New-Object System.Collections.Specialized.OrderedDictionary ([StringComparer]::OrdinalIgnoreCase)

foreach ($loc in $ruleLocations) {
    $path = Resolve-PathFromScript $loc
    if (-not (Test-Path $path)) {
        Add-Finding -Check 'RuleFile' -Instance $path -Status Error -Detail 'Rules location not found.'
        continue
    }
    $files = if ((Get-Item $path).PSIsContainer) { Get-ChildItem -Path $path -Filter '*.psd1' | Sort-Object Name } else { Get-Item $path }

    foreach ($file in $files) {
        try { $data = Import-PowerShellDataFile -Path $file.FullName }
        catch {
            Add-Finding -Check 'RuleFile' -Instance $file.FullName -Status Error -Detail "Could not load: $($_.Exception.Message)"
            continue
        }
        $category = $file.BaseName -replace '^\d+[-_]', ''
        foreach ($r in @($data.Rules)) {
            if ($null -eq $r) { continue }
            if (-not $r.Name) {
                Add-Finding -Check 'RuleFile' -Instance $file.FullName -Status Error -Detail 'A rule is missing Name.'
                continue
            }
            if ($ruleIndex.Contains($r.Name)) {
                $merged = $ruleIndex[$r.Name].Clone()
                foreach ($k in $r.Keys) { $merged[$k] = $r[$k] }
                $merged.From = "$($merged.From) > $($file.Name)"
                $ruleIndex[$r.Name] = $merged
            }
            else {
                $copy = $r.Clone()
                if (-not $copy.Category) { $copy.Category = $category }
                $copy.From = $file.Name
                $ruleIndex[$r.Name] = $copy
            }
        }
    }
}

$rules = New-Object System.Collections.Generic.List[object]
foreach ($r in $ruleIndex.Values) {
    if ($r.ContainsKey('Enabled') -and -not $r.Enabled) { continue }
    $problem = Test-RuleDefinition $r
    if ($problem) {
        Add-Finding -Check 'RuleFile' -Instance $r.From -Object $r.Name -Status Error -Detail $problem
        continue
    }
    $rules.Add($r)
}

if ($ValidateRules) {
    $rules | ForEach-Object {
        [pscustomobject]@{ Name = $_.Name; Category = $_.Category; Source = $_.Source; Rule = $_.Rule; From = $_.From }
    } | Format-Table -AutoSize | Out-Host
    $bad = @($script:Findings | Where-Object Status -eq 'Error')
    if ($bad.Count) {
        Write-Host "$($bad.Count) rule problem(s):" -ForegroundColor Red
        $bad | Format-Table Instance, Object, Detail -AutoSize -Wrap | Out-Host
        exit 1
    }
    Write-Host "$($rules.Count) rule(s) valid." -ForegroundColor Green
    exit 0
}

#endregion

#region ---------- Run setup -------------------------------------------------

$runStamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$outDir   = Join-Path (Resolve-PathFromScript $config.OutputPath) $runStamp
New-Item -ItemType Directory -Path $outDir -Force -WhatIf:$false | Out-Null
Start-Transcript -Path (Join-Path $outDir 'transcript.log') -WhatIf:$false | Out-Null

Import-Module dbatools
if ($config.TrustServerCertificate) {
    Set-DbatoolsConfig -FullName sql.connection.trustcert -Value $true | Out-Null
}

$runMode = if ($WhatIfPreference) { 'Preview' } elseif ($fixSet) { 'Fix' } else { 'Report' }
$fixText = if ($fixSet) { $fixSet -join ', ' } else { 'none' }
Write-Host "JrDba - Checks: $($Checks -join ', ') - Fixes: $fixText - Mode: $runMode"

$script:Conn = @{}
function Get-Conn {
    param([string]$Instance)
    if (-not $script:Conn.ContainsKey($Instance)) {
        $script:Conn[$Instance] = Connect-DbaInstance -SqlInstance $Instance -EnableException
    }
    $script:Conn[$Instance]
}

function Invoke-Sql {
    param([string]$Instance, [string]$Query, [string]$Database = 'master', [hashtable]$Params)
    $splat = @{
        SqlInstance = (Get-Conn $Instance); Database = $Database; Query = $Query
        As = 'PSObject'; EnableException = $true
    }
    if ($Params) { $splat.SqlParameter = $Params }
    Invoke-DbaQuery @splat
}

function Get-StatusFromCopy {
    param($Status)
    switch ($Status) { 'Successful' { 'Changed' } 'Failed' { 'Error' } default { 'Info' } }
}

#endregion

#region ---------- Discovery (CMS + static list) ----------------------------

$targets    = New-Object System.Collections.Generic.List[string]
$cmsGroupOf = @{}

function Add-Target {
    param([string]$Name, [string]$Group = '')
    if (-not $Name) { return }
    if (-not $targets.Contains($Name)) { $targets.Add($Name) }
    if ($Group -and -not $cmsGroupOf.ContainsKey($Name)) { $cmsGroupOf[$Name] = $Group }
}

if ($config.Cms.Server) {
    $groups = if ($CmsGroup) { $CmsGroup } else { $config.Cms.Groups }
    try {
        $regs = @(Get-DbaRegServer -SqlInstance $config.Cms.Server -EnableException)
        foreach ($rs in $regs) {
            $grp = [string]$rs.Group
            if ($groups -and -not (Test-Like $grp $groups)) { continue }
            if ($config.Cms.ExcludeGroups -and (Test-Like $grp $config.Cms.ExcludeGroups)) { continue }
            if ($config.Cms.ExcludeServers -and (Test-Like $rs.ServerName $config.Cms.ExcludeServers)) { continue }
            if ($SqlInstance -and -not (Test-Like $rs.ServerName $SqlInstance)) { continue }
            Add-Target $rs.ServerName $grp
        }
        Write-Host "CMS $($config.Cms.Server): $($targets.Count) server(s) selected"
    }
    catch {
        Add-Finding -Check 'Discovery' -Instance $config.Cms.Server -Status Error -Detail "CMS read failed: $($_.Exception.Message)"
    }
}
foreach ($i in @($config.Instances)) {
    if ($i -and (-not $SqlInstance -or (Test-Like $i $SqlInstance))) { Add-Target $i }
}
# -SqlInstance names that aren't in CMS or the config are still allowed
foreach ($i in @($SqlInstance)) { if ($i -and -not $i.Contains('*')) { Add-Target $i } }

$ags        = @{}
$standalone = New-Object System.Collections.Generic.List[string]

foreach ($inst in $targets) {
    try { $found = @(Get-DbaAvailabilityGroup -SqlInstance (Get-Conn $inst) -EnableException) }
    catch {
        Add-Finding -Check 'Discovery' -Instance $inst -Status Error -Detail $_.Exception.Message
        continue
    }
    $grp = if ($cmsGroupOf.ContainsKey($inst)) { $cmsGroupOf[$inst] } else { '' }

    if ($found.Count -eq 0) {
        if (-not $standalone.Contains($inst)) { $standalone.Add($inst) }
        continue
    }
    foreach ($ag in $found) {
        if ($AvailabilityGroup -and -not (Test-Like $ag.AvailabilityGroup $AvailabilityGroup)) { continue }
        if (-not $ag.PrimaryReplica) {
            Add-Finding -Check 'Discovery' -AG $ag.AvailabilityGroup -Instance $inst -Status Error -Detail 'AG has no primary replica right now (resolving/offline) - skipped.'
            continue
        }
        $key = "$($ag.AvailabilityGroup)|$($ag.PrimaryReplica)"
        if ($ags.ContainsKey($key)) { continue }
        # Seen from a secondary, SQL Server only knows the local replica's role;
        # the others show as Unknown. Every replica that isn't the primary is a
        # secondary, whichever instance the AG was discovered from.
        $secondaries = @($ag.AvailabilityReplicas | ForEach-Object { [string]$_.Name } | Where-Object { $_ -and $_ -ne $ag.PrimaryReplica })
        $ags[$key] = [pscustomobject]@{ Name = $ag.AvailabilityGroup; Primary = $ag.PrimaryReplica; Secondaries = $secondaries }
        foreach ($r in @($ag.PrimaryReplica) + $secondaries) {
            if ($grp -and -not $cmsGroupOf.ContainsKey($r)) { $cmsGroupOf[$r] = $grp }
        }
    }
}

# Real instances to check (replica names, not listeners)
$allInstances = New-Object System.Collections.Generic.List[string]
foreach ($a in $ags.Values) {
    foreach ($i in @($a.Primary) + $a.Secondaries) { if (-not $allInstances.Contains($i)) { $allInstances.Add($i) } }
}
if (-not $AvailabilityGroup) {
    foreach ($i in $standalone) { if (-not $allInstances.Contains($i)) { $allInstances.Add($i) } }
}

Write-Host ("Discovered {0} AG(s), {1} instance(s)" -f $ags.Count, $allInstances.Count)

#endregion

#region ---------- Check: Logins --------------------------------------------

if ($Checks -contains 'Logins') {
    $check = 'Logins'
    $doFix = Test-Fix 'Logins'
    $loginQuery = @"
SELECT  sp.name, sp.type_desc, sp.is_disabled,
        CONVERT(varchar(200), sp.sid, 1) AS sid_hex,
        CONVERT(varchar(600), CAST(LOGINPROPERTY(sp.name, 'PasswordHash') AS varbinary(256)), 1) AS pwd_hash
FROM    sys.server_principals AS sp
WHERE   sp.type IN ('S', 'U', 'G');
"@
    function Get-LoginMap {
        param([string]$Instance)
        $map = @{}
        foreach ($r in (Invoke-Sql -Instance $Instance -Query $loginQuery)) {
            if (-not (Test-Like $r.name $config.Exclude.Logins)) { $map[$r.name] = $r }
        }
        $map
    }

    foreach ($ag in $ags.Values) {
        try { $src = Get-LoginMap $ag.Primary }
        catch { Add-Finding -Check $check -AG $ag.Name -Instance $ag.Primary -Status Error -Detail $_.Exception.Message; continue }

        foreach ($sec in $ag.Secondaries) {
            try { $dst = Get-LoginMap $sec }
            catch { Add-Finding -Check $check -AG $ag.Name -Instance $sec -Status Error -Detail $_.Exception.Message; continue }

            $missing = New-Object System.Collections.Generic.List[string]
            foreach ($name in $src.Keys) {
                $s = $src[$name]
                if (-not $dst.ContainsKey($name)) { $missing.Add($name); continue }
                $d = $dst[$name]
                if ($s.sid_hex -ne $d.sid_hex) {
                    Add-Finding -Check $check -AG $ag.Name -Instance $sec -Object $name -Status Review `
                        -Detail "SID mismatch (primary $($s.sid_hex) vs $($d.sid_hex)). Users orphan after failover. Fix = drop/recreate (Copy-DbaLogin -Force) - check owned objects and sessions first."
                }
                elseif ($s.type_desc -eq 'SQL_LOGIN' -and $s.pwd_hash -and $d.pwd_hash -and $s.pwd_hash -ne $d.pwd_hash) {
                    Add-Finding -Check $check -AG $ag.Name -Instance $sec -Object $name -Status Review `
                        -Detail 'Password differs from primary. Apps using this login fail after failover.'
                }
                if ($s.is_disabled -ne $d.is_disabled) {
                    Add-Finding -Check $check -AG $ag.Name -Instance $sec -Object $name -Status Info `
                        -Detail "Disabled state differs (primary=$($s.is_disabled), secondary=$($d.is_disabled))."
                }
            }
            foreach ($name in $dst.Keys) {
                if (-not $src.ContainsKey($name)) {
                    Add-Finding -Check $check -AG $ag.Name -Instance $sec -Object $name -Status Info -Detail 'Exists on secondary but not on primary.'
                }
            }

            if ($missing.Count -eq 0) { continue }
            $list = $missing.ToArray()

            if ($doFix -and $PSCmdlet.ShouldProcess($sec, "Create $($list.Count) login(s) from $($ag.Primary): $($list -join ', ')")) {
                try {
                    $results = Copy-DbaLogin -Source (Get-Conn $ag.Primary) -Destination (Get-Conn $sec) -Login $list -Confirm:$false
                    foreach ($r in $results) {
                        Add-Finding -Check $check -AG $ag.Name -Instance $sec -Object $r.Name -Status (Get-StatusFromCopy $r.Status) `
                            -Detail ("Copy-DbaLogin [$($r.Type)]: $($r.Status) $($r.Notes)".Trim())
                    }
                }
                catch { Add-Finding -Check $check -AG $ag.Name -Instance $sec -Status Error -Detail $_.Exception.Message }
            }
            else {
                foreach ($name in $list) {
                    Add-Finding -Check $check -AG $ag.Name -Instance $sec -Object $name -Status WouldChange `
                        -Detail "Missing on secondary. Fix creates it from $($ag.Primary) with the same SID and password hash."
                }
            }
        }
    }
}

#endregion

#region ---------- Check: AgentJobs -----------------------------------------

if ($Checks -contains 'AgentJobs') {
    $check = 'AgentJobs'
    $doFix = Test-Fix 'AgentJobs'

    foreach ($ag in $ags.Values) {
        try {
            $pNames = @(Get-DbaAgentJob -SqlInstance (Get-Conn $ag.Primary) -EnableException |
                Where-Object { -not (Test-Like $_.Name $config.Exclude.Jobs) } | ForEach-Object { $_.Name })
        }
        catch { Add-Finding -Check $check -AG $ag.Name -Instance $ag.Primary -Status Error -Detail $_.Exception.Message; continue }

        foreach ($sec in $ag.Secondaries) {
            try {
                $sNames = @(Get-DbaAgentJob -SqlInstance (Get-Conn $sec) -EnableException |
                    Where-Object { -not (Test-Like $_.Name $config.Exclude.Jobs) } | ForEach-Object { $_.Name })
            }
            catch { Add-Finding -Check $check -AG $ag.Name -Instance $sec -Status Error -Detail $_.Exception.Message; continue }

            foreach ($n in ($sNames | Where-Object { $pNames -notcontains $_ })) {
                Add-Finding -Check $check -AG $ag.Name -Instance $sec -Object $n -Status Info -Detail 'Job exists on secondary but not on primary.'
            }
            $missing = @($pNames | Where-Object { $sNames -notcontains $_ })
            if ($missing.Count -eq 0) { continue }

            if ($doFix -and $PSCmdlet.ShouldProcess($sec, "Copy $($missing.Count) job(s) from $($ag.Primary) as DISABLED: $($missing -join ', ')")) {
                try {
                    $results = Copy-DbaAgentJob -Source (Get-Conn $ag.Primary) -Destination (Get-Conn $sec) -Job $missing -DisableOnDestination -Confirm:$false
                    foreach ($r in $results) {
                        $st = Get-StatusFromCopy $r.Status
                        $note = if ($st -eq 'Changed') { 'Created DISABLED - confirm it checks sys.fn_hadr_is_primary_replica, then enable.' } else { $r.Notes }
                        Add-Finding -Check $check -AG $ag.Name -Instance $sec -Object $r.Name -Status $st -Detail "Copy-DbaAgentJob: $($r.Status). $note"
                    }
                }
                catch { Add-Finding -Check $check -AG $ag.Name -Instance $sec -Status Error -Detail $_.Exception.Message }
            }
            else {
                foreach ($n in $missing) {
                    Add-Finding -Check $check -AG $ag.Name -Instance $sec -Object $n -Status WouldChange `
                        -Detail "Missing on secondary. Fix copies it from $($ag.Primary) as DISABLED."
                }
            }
        }
    }
}

#endregion

#region ---------- Check: OrphanedUsers -------------------------------------

if ($Checks -contains 'OrphanedUsers') {
    $check = 'OrphanedUsers'
    $doFix = Test-Fix 'OrphanedUsers'

    $dbListQuery = @"
SELECT name FROM sys.databases
WHERE database_id > 4 AND state = 0 AND DATABASEPROPERTYEX(name, 'Updateability') = 'READ_WRITE';
"@
    $orphanQuery = @"
SELECT  dp.name AS user_name, dp.type_desc AS user_type,
        ln.name AS same_name_login, ln.type_desc AS same_name_login_type
FROM    sys.database_principals AS dp
LEFT JOIN sys.server_principals AS sp ON sp.sid = dp.sid
LEFT JOIN sys.server_principals AS ln ON ln.name COLLATE DATABASE_DEFAULT = dp.name COLLATE DATABASE_DEFAULT
WHERE   dp.type IN ('S', 'U', 'G')
  AND   dp.authentication_type_desc = 'INSTANCE'
  AND   dp.principal_id > 4
  AND   dp.sid IS NOT NULL
  AND   sp.sid IS NULL;
"@
    $remapSql = "DECLARE @s nvarchar(max) = N'ALTER USER ' + QUOTENAME(@u) + N' WITH LOGIN = ' + QUOTENAME(@u) + N';'; EXEC sys.sp_executesql @s;"

    foreach ($inst in $allInstances) {
        try { $dbs = @(Invoke-Sql -Instance $inst -Query $dbListQuery | ForEach-Object { $_.name }) }
        catch { Add-Finding -Check $check -Instance $inst -Status Error -Detail $_.Exception.Message; continue }

        foreach ($db in $dbs) {
            if (Test-Like $db $config.Exclude.Databases) { continue }
            try { $orphans = @(Invoke-Sql -Instance $inst -Database $db -Query $orphanQuery) }
            catch { Add-Finding -Check $check -Instance $inst -Object $db -Status Error -Detail $_.Exception.Message; continue }

            foreach ($o in $orphans) {
                $obj = "$db.$($o.user_name)"
                $fixable = ($o.user_type -eq 'SQL_USER' -and $o.same_name_login_type -eq 'SQL_LOGIN')
                if (-not $fixable) {
                    $why = if ($o.same_name_login) { "Login '$($o.same_name_login)' exists but is $($o.same_name_login_type)." } else { 'No login with the same name.' }
                    Add-Finding -Check $check -Instance $inst -Object $obj -Status Review -Detail "Orphaned $($o.user_type). $why Drop the user or create/map a login."
                    continue
                }
                if ($doFix -and $PSCmdlet.ShouldProcess("$inst / $db", "Remap user [$($o.user_name)] to login [$($o.same_name_login)]")) {
                    try {
                        Invoke-Sql -Instance $inst -Database $db -Query $remapSql -Params @{ u = $o.user_name } | Out-Null
                        Add-Finding -Check $check -Instance $inst -Object $obj -Status Changed -Detail "Remapped to SQL login '$($o.same_name_login)'."
                    }
                    catch { Add-Finding -Check $check -Instance $inst -Object $obj -Status Error -Detail $_.Exception.Message }
                }
                else {
                    Add-Finding -Check $check -Instance $inst -Object $obj -Status WouldChange `
                        -Detail "Orphaned SQL user. Fix remaps it to same-named SQL login '$($o.same_name_login)'."
                }
            }
        }
    }
}

#endregion

#region ---------- Check: ConfigRules (report only) -------------------------

if ($Checks -contains 'ConfigRules') {
    $script:ExprCache = @{}

    # Strings containing '$' are PowerShell expressions with $Value and $Facts available.
    function Invoke-RuleExpression {
        param([string]$Expression, $Value, $Facts)
        if (-not $script:ExprCache.ContainsKey($Expression)) {
            $script:ExprCache[$Expression] = [scriptblock]::Create("param(`$Value, `$Facts) $Expression")
        }
        $out = @(& $script:ExprCache[$Expression] $Value $Facts)
        if ($out.Count -gt 0) { $out[0] } else { $null }
    }
    function Resolve-RuleValue {
        param($Spec, $Value, $Facts)
        if ($Spec -is [string] -and $Spec.Contains('$')) { Invoke-RuleExpression $Spec $Value $Facts } else { $Spec }
    }
    function Format-Value {
        param($v)
        if ($null -eq $v) { 'NULL' }
        elseif ($v -is [double] -or $v -is [decimal] -or $v -is [single]) { [string][math]::Round($v) }
        else { [string]$v }
    }
    function Test-RuleScope {
        param([hashtable]$Rule, $Facts)
        $inc = if ($Rule.Instances) { @($Rule.Instances) } else { @('*') }
        if (-not (Test-Like $Facts.Instance $inc)) { return $false }
        if ($Rule.ExcludeInstances -and (Test-Like $Facts.Instance $Rule.ExcludeInstances)) { return $false }
        if ($Rule.Groups -and -not (Test-Like $Facts.CmsGroup $Rule.Groups)) { return $false }
        if ($Rule.ExcludeGroups -and (Test-Like $Facts.CmsGroup $Rule.ExcludeGroups)) { return $false }
        return $true
    }
    function Test-Rule {
        param([hashtable]$Rule, $Actual, $Facts)
        $has = ($null -ne $Actual)
        switch ($Rule.Rule) {
            'Equals' {
                $e = Resolve-RuleValue $Rule.Value $Actual $Facts
                return [pscustomobject]@{ Pass = ($Actual -eq $e); Expected = (Format-Value $e) }
            }
            'NotEquals' {
                $e = Resolve-RuleValue $Rule.Value $Actual $Facts
                return [pscustomobject]@{ Pass = ($Actual -ne $e); Expected = "anything but $(Format-Value $e)" }
            }
            'Min' {
                $e = Resolve-RuleValue $Rule.Min $Actual $Facts
                return [pscustomobject]@{ Pass = ($has -and $Actual -ge $e); Expected = ">= $(Format-Value $e)" }
            }
            'Max' {
                $e = Resolve-RuleValue $Rule.Max $Actual $Facts
                return [pscustomobject]@{ Pass = ($has -and $Actual -le $e); Expected = "<= $(Format-Value $e)" }
            }
            'Between' {
                $lo = Resolve-RuleValue $Rule.Min $Actual $Facts
                $hi = Resolve-RuleValue $Rule.Max $Actual $Facts
                return [pscustomobject]@{ Pass = ($has -and $Actual -ge $lo -and $Actual -le $hi); Expected = "between $(Format-Value $lo) and $(Format-Value $hi)" }
            }
            'In' {
                $vals = @($Rule.Values)
                return [pscustomobject]@{ Pass = ($vals -contains $Actual); Expected = "one of: $($vals -join ', ')" }
            }
            default {
                $pass = [bool](Invoke-RuleExpression $Rule.Expression $Actual $Facts)
                $exp = if ($Rule.Expected) { $Rule.Expected } else { $Rule.Expression }
                return [pscustomobject]@{ Pass = $pass; Expected = $exp }
            }
        }
    }

    $factsQuery = @"
SELECT  si.cpu_count AS CpuCount,
        si.physical_memory_kb / 1024 AS PhysicalMemoryMB,
        (SELECT COUNT(*) FROM sys.dm_os_nodes WHERE node_state_desc = N'ONLINE') AS NumaNodes,
        CAST(PARSENAME(CONVERT(varchar(32), SERVERPROPERTY('ProductVersion')), 4) AS int) AS MajorVersion,
        CONVERT(nvarchar(128), SERVERPROPERTY('Edition')) AS Edition,
        CONVERT(int, SERVERPROPERTY('IsHadrEnabled')) AS IsHadrEnabled
FROM    sys.dm_os_sys_info AS si;
"@
    $configQuery = 'SELECT name, CAST(value AS bigint) AS value, CAST(value_in_use AS bigint) AS value_in_use FROM sys.configurations;'

    $agRole = @{}
    function Set-AgRole {
        param([string]$Instance, [string]$Role)
        if ($agRole.ContainsKey($Instance) -and $agRole[$Instance] -ne $Role) { $agRole[$Instance] = 'Mixed' }
        else { $agRole[$Instance] = $Role }
    }
    foreach ($a in $ags.Values) {
        Set-AgRole $a.Primary 'Primary'
        foreach ($sec in $a.Secondaries) { Set-AgRole $sec 'Secondary' }
    }

    $configMaps = @{}
    foreach ($inst in $allInstances) {
        try {
            $map = @{}
            foreach ($row in (Invoke-Sql -Instance $inst -Query $configQuery)) { $map[$row.name] = $row }
            $configMaps[$inst] = $map

            $f = @(Invoke-Sql -Instance $inst -Query $factsQuery)[0]
            $grp  = if ($cmsGroupOf.ContainsKey($inst)) { $cmsGroupOf[$inst] } else { '' }
            $role = if ($agRole.ContainsKey($inst)) { $agRole[$inst] } else { '' }
            $facts = [pscustomobject]@{
                Instance         = $inst
                CmsGroup         = $grp
                CpuCount         = [int]$f.CpuCount
                NumaNodes        = [int]$f.NumaNodes
                CpuPerNuma       = [int][math]::Floor([int]$f.CpuCount / [math]::Max(1, [int]$f.NumaNodes))
                PhysicalMemoryMB = [int64]$f.PhysicalMemoryMB
                MajorVersion     = [int]$f.MajorVersion
                Edition          = [string]$f.Edition
                IsHadrEnabled    = [bool]$f.IsHadrEnabled
                AgRole           = $role
            }
        }
        catch { Add-Finding -Check 'ConfigRules' -Instance $inst -Status Error -Detail $_.Exception.Message; continue }

        foreach ($row in $map.Values) {
            if ($row.value -ne $row.value_in_use) {
                Add-Finding -Check 'Config:Pending' -Instance $inst -Object $row.name -Status Info `
                    -Detail "Configured $($row.value) but running $($row.value_in_use) - pending RECONFIGURE or restart."
            }
        }

        foreach ($rule in $rules) {
            $check = "Config:$($rule.Category)"
            try {
                if (-not (Test-RuleScope $rule $facts)) { continue }
                if ($rule.When -and -not [bool](Invoke-RuleExpression $rule.When $null $facts)) { continue }

                if ($rule.Source -eq 'Configuration') {
                    if (-not $map.ContainsKey($rule.Setting)) {
                        Add-Finding -Check $check -Instance $inst -Object $rule.Name -Status Info -Detail "Setting '$($rule.Setting)' not present on this version - skipped."
                        continue
                    }
                    $actual = $map[$rule.Setting].value_in_use
                }
                elseif ($rule.Source -eq 'Fact') { $actual = $facts.($rule.Setting) }
                else {
                    $db  = if ($rule.Database) { $rule.Database } else { 'master' }
                    $row = @(Invoke-Sql -Instance $inst -Database $db -Query $rule.Query)[0]
                    $actual = if ($row) { @($row.PSObject.Properties)[0].Value } else { $null }
                }

                $result = Test-Rule -Rule $rule -Actual $actual -Facts $facts
                if (-not $result.Pass) {
                    $status = if ($rule.Severity -eq 'Info') { 'Info' } else { 'Review' }
                    $detail = "Running $(Format-Value $actual), expected $($result.Expected)."
                    if ($rule.Note) { $detail += " $($rule.Note)" }
                    Add-Finding -Check $check -Instance $inst -Object $rule.Name -Status $status -Detail $detail
                }
            }
            catch { Add-Finding -Check $check -Instance $inst -Object $rule.Name -Status Error -Detail "Rule failed: $($_.Exception.Message)" }
        }
    }

    # Parity: secondaries should match their primary on every sp_configure value
    foreach ($ag in $ags.Values) {
        if (-not $configMaps.ContainsKey($ag.Primary)) { continue }
        $p = $configMaps[$ag.Primary]
        foreach ($sec in $ag.Secondaries) {
            if (-not $configMaps.ContainsKey($sec)) { continue }
            $s = $configMaps[$sec]
            foreach ($name in $p.Keys) {
                if ((@($config.ConfigParityIgnore) -contains $name) -or -not $s.ContainsKey($name)) { continue }
                if ($p[$name].value_in_use -ne $s[$name].value_in_use) {
                    Add-Finding -Check 'Config:Parity' -AG $ag.Name -Instance $sec -Object $name -Status Review `
                        -Detail "Primary $($ag.Primary) = $($p[$name].value_in_use), this replica = $($s[$name].value_in_use). Behavior changes after failover."
                }
            }
        }
    }
}

#endregion

#region ---------- Report + Database Mail -----------------------------------

$findings = $script:Findings.ToArray()
$findings | Export-Csv -Path (Join-Path $outDir 'findings.csv') -NoTypeInformation -WhatIf:$false
$findings | ConvertTo-Json -Depth 3 | Set-Content -Path (Join-Path $outDir 'findings.json') -Encoding UTF8 -WhatIf:$false

$sections = [ordered]@{
    Changed     = 'Changed this run'
    Error       = 'Errors - a check could not run'
    Review      = 'Needs your review'
    WouldChange = 'Fixable - run with -Fix to apply'
    Info        = 'FYI'
}
$count = @{}
foreach ($k in $sections.Keys) { $count[$k] = @($findings | Where-Object Status -eq $k).Count }

$css = @'
<style>
body{font-family:Segoe UI,Arial,sans-serif;font-size:13px;color:#222}
h2{margin:18px 0 6px;font-size:15px}
table{border-collapse:collapse;width:100%;margin-bottom:8px}
th,td{border:1px solid #ddd;padding:4px 6px;text-align:left;vertical-align:top}
th{background:#f3f3f3}
.meta{color:#555}
</style>
'@
$html = New-Object System.Text.StringBuilder
[void]$html.Append("<html><head>$css</head><body>")
[void]$html.Append("<h2>JrDba - $runMode run $runStamp</h2>")
[void]$html.Append("<p class='meta'>Run by $env:USERDOMAIN\$env:USERNAME on $env:COMPUTERNAME &middot; Checks: $($Checks -join ', ') &middot; Fixes: $fixText &middot; $($ags.Count) AGs, $($allInstances.Count) instances, $($rules.Count) rules</p>")
[void]$html.Append('<table><tr>')
foreach ($k in $sections.Keys) { [void]$html.Append("<td><b>$($sections[$k])</b>: $($count[$k])</td>") }
[void]$html.Append('</tr></table>')
foreach ($k in $sections.Keys) {
    $rows = @($findings | Where-Object Status -eq $k)
    if ($rows.Count -eq 0) { continue }
    [void]$html.Append("<h2>$($sections[$k]) ($($rows.Count))</h2>")
    $frag = $rows | Sort-Object Check, AG, Instance, Object | Select-Object Check, AG, Instance, Object, Detail | ConvertTo-Html -Fragment
    [void]$html.Append(($frag -join "`n"))
}
[void]$html.Append('</body></html>')
$body = $html.ToString()
$body | Set-Content -Path (Join-Path $outDir 'report.html') -Encoding UTF8 -WhatIf:$false

$subject = "JrDba [$($config.Mail.SubjectTag)] $runMode - $($count.Changed) changed, $($count.Review) review, $($count.WouldChange) fixable, $($count.Error) errors"
Write-Host $subject

$hasNews = ($count.Changed + $count.Review + $count.WouldChange + $count.Error) -gt 0
$send = (-not $NoEmail) -and $config.Mail.Method -and ($config.Mail.Method -ne 'None') -and ($config.Mail.SendWhen -ne 'Findings' -or $hasNews)

if ($send) {
    try {
        if ($config.Mail.Method -eq 'DbMail') {
            $mailServer = if ($config.Mail.DbMailServer) { $config.Mail.DbMailServer } else { $config.Cms.Server }
            $params = @{ r = (@($config.Mail.To) -join ';'); s = $subject; b = $body }
            $sql = "EXEC msdb.dbo.sp_send_dbmail @recipients = @r, @subject = @s, @body = @b, @body_format = 'HTML'"
            if ($config.Mail.DbMailProfile) { $sql += ', @profile_name = @p'; $params.p = $config.Mail.DbMailProfile }
            if ($config.Mail.AttachCsv)     { $sql += ', @file_attachments = @f'; $params.f = (Join-Path $outDir 'findings.csv') }
            Invoke-Sql -Instance $mailServer -Database 'msdb' -Query "$sql;" -Params $params | Out-Null
            Write-Host "Report queued via Database Mail on $mailServer"
        }
        elseif ($config.Mail.Method -eq 'Smtp') {
            Send-MailMessage -SmtpServer $config.Mail.SmtpServer -From $config.Mail.From -To $config.Mail.To `
                -Subject $subject -Body $body -BodyAsHtml -WarningAction SilentlyContinue
        }
    }
    catch { Write-Warning "Email failed: $($_.Exception.Message)" }
}

Stop-Transcript | Out-Null
if ($count.Error -gt 0) { exit 1 } else { exit 0 }

#endregion
