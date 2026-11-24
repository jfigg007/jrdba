<#
.SYNOPSIS
    JrDba - a nightly "junior DBA" for AlwaysOn AG fleets.

.DESCRIPTION
    Runs four hygiene checks and produces a report of what it found and
    what it actually changed:

      1. Login sync        - logins missing / SID mismatch / password mismatch
                             between AG primary and secondaries.
                             FIX: creates missing logins (Copy-DbaLogin keeps SID + hash).
                             REVIEW: SID or password mismatches (fix = drop/recreate).
      2. Config rules      - modular rules in .\Rules\*.psd1 (sp_configure values,
                             any T-SQL query, or server facts like cores/RAM),
                             plus primary-vs-secondary parity. REPORT ONLY.
      3. Orphaned users    - database users whose SID has no matching login.
                             FIX (opt-in): remap SQL users to a same-named SQL login.
      4. Missing Agent jobs - jobs on the primary that don't exist on a secondary.
                             FIX: copies the job DISABLED so you can review it.

    Default mode is Report (read-only). Fix mode only applies fixes that are
    enabled under AutoFix in the config file.

.PARAMETER ConfigPath
    Path to JrDba.config.psd1. Defaults to the script folder.

.PARAMETER Mode
    Report or Fix. Overrides the Mode value in the config file.

.PARAMETER NoEmail
    Skip sending the email even if SMTP is configured.

.EXAMPLE
    .\Invoke-JrDba.ps1                      # read-only dry run
    .\Invoke-JrDba.ps1 -Mode Fix            # apply enabled safe fixes

.NOTES
    Requires dbatools. Run under an account with sysadmin (or CONTROL SERVER)
    on the target instances - ideally a gMSA via Task Scheduler or SQL Agent.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'JrDba.config.psd1'),
    [ValidateSet('Report', 'Fix')]
    [string]$Mode,
    [switch]$NoEmail
)

$ErrorActionPreference = 'Stop'

#region ---------- Setup ----------------------------------------------------

$config = Import-PowerShellDataFile -Path $ConfigPath
if (-not $Mode) { $Mode = $config.Mode }
if (-not $Mode) { $Mode = 'Report' }

$runStamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$outDir   = Join-Path $config.OutputPath $runStamp
New-Item -ItemType Directory -Path $outDir -Force | Out-Null
Start-Transcript -Path (Join-Path $outDir 'transcript.log') | Out-Null

Import-Module dbatools
if ($config.TrustServerCertificate) {
    Set-DbatoolsConfig -FullName sql.connection.trustcert -Value $true | Out-Null
}

Write-Host "JrDba starting - Mode: $Mode - Output: $outDir"

$script:Findings = New-Object System.Collections.Generic.List[object]
$script:Conn     = @{}

function Add-Finding {
    param(
        [string]$Check,
        [string]$AG = '',
        [string]$Instance,
        [string]$Object = '',
        [ValidateSet('Changed', 'WouldChange', 'Review', 'Info', 'Error')]
        [string]$Status,
        [string]$Detail
    )
    $script:Findings.Add([pscustomobject]@{
        Time     = (Get-Date).ToString('s')
        Check    = $Check
        AG       = $AG
        Instance = $Instance
        Object   = $Object
        Status   = $Status
        Detail   = $Detail
    })
}

function Test-Excluded {
    param([string]$Name, [string[]]$Patterns)
    foreach ($p in $Patterns) { if ($Name -like $p) { return $true } }
    return $false
}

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
        SqlInstance     = (Get-Conn $Instance)
        Database        = $Database
        Query           = $Query
        As              = 'PSObject'
        EnableException = $true
    }
    if ($Params) { $splat.SqlParameter = $Params }
    Invoke-DbaQuery @splat
}

$canFix = ($Mode -eq 'Fix')

#endregion

#region ---------- Discovery ------------------------------------------------

# AGs keyed by name + primary (AG names can repeat across clusters)
$ags        = @{}
$standalone = New-Object System.Collections.Generic.List[string]

foreach ($inst in $config.Instances) {
    try {
        $found = @(Get-DbaAvailabilityGroup -SqlInstance (Get-Conn $inst) -EnableException)
    }
    catch {
        Add-Finding -Check 'Discovery' -Instance $inst -Status Error -Detail $_.Exception.Message
        continue
    }

    if ($found.Count -eq 0) {
        if (-not $standalone.Contains($inst)) { $standalone.Add($inst) }
        continue
    }

    foreach ($ag in $found) {
        $key = "$($ag.AvailabilityGroup)|$($ag.PrimaryReplica)"
        if ($ags.ContainsKey($key)) { continue }

        $secondaries = @($ag.AvailabilityReplicas |
            Where-Object { $_.Role -eq 'Secondary' } |
            ForEach-Object { $_.Name })

        $ags[$key] = [pscustomobject]@{
            Name        = $ag.AvailabilityGroup
            Primary     = $ag.PrimaryReplica
            Secondaries = $secondaries
        }
    }
}

# Every real instance we will touch (replica names, not listeners)
$allInstances = New-Object System.Collections.Generic.List[string]
foreach ($a in $ags.Values) {
    foreach ($i in @($a.Primary) + $a.Secondaries) {
        if (-not $allInstances.Contains($i)) { $allInstances.Add($i) }
    }
}
foreach ($i in $standalone) { if (-not $allInstances.Contains($i)) { $allInstances.Add($i) } }

Write-Host ("Discovered {0} AG(s), {1} instance(s)" -f $ags.Count, $allInstances.Count)

#endregion

#region ---------- Check 1: Login sync -------------------------------------

$loginQuery = @"
SELECT  sp.name,
        sp.type_desc,
        sp.is_disabled,
        CONVERT(varchar(200), sp.sid, 1) AS sid_hex,
        CONVERT(varchar(600), CAST(LOGINPROPERTY(sp.name, 'PasswordHash') AS varbinary(256)), 1) AS pwd_hash
FROM    sys.server_principals AS sp
WHERE   sp.type IN ('S', 'U', 'G');
"@

function Get-LoginMap {
    param([string]$Instance)
    $map = @{}
    foreach ($r in (Invoke-Sql -Instance $Instance -Query $loginQuery)) {
        if (-not (Test-Excluded $r.name $config.Exclude.Logins)) { $map[$r.name] = $r }
    }
    $map
}

foreach ($ag in $ags.Values) {
    $check = 'LoginSync'
    try { $src = Get-LoginMap -Instance $ag.Primary }
    catch {
        Add-Finding -Check $check -AG $ag.Name -Instance $ag.Primary -Status Error -Detail $_.Exception.Message
        continue
    }

    foreach ($sec in $ag.Secondaries) {
        try { $dst = Get-LoginMap -Instance $sec }
        catch {
            Add-Finding -Check $check -AG $ag.Name -Instance $sec -Status Error -Detail $_.Exception.Message
            continue
        }

        $missing = New-Object System.Collections.Generic.List[string]

        foreach ($name in $src.Keys) {
            $s = $src[$name]
            if (-not $dst.ContainsKey($name)) { $missing.Add($name); continue }

            $d = $dst[$name]
            if ($s.sid_hex -ne $d.sid_hex) {
                Add-Finding -Check $check -AG $ag.Name -Instance $sec -Object $name -Status Review `
                    -Detail "SID mismatch (primary $($s.sid_hex) vs $($d.sid_hex)). Users will be orphaned after failover. Fix = drop/recreate (Copy-DbaLogin -Force) - check owned objects and sessions first."
            }
            elseif ($s.type_desc -eq 'SQL_LOGIN' -and $s.pwd_hash -and $d.pwd_hash -and $s.pwd_hash -ne $d.pwd_hash) {
                Add-Finding -Check $check -AG $ag.Name -Instance $sec -Object $name -Status Review `
                    -Detail 'Password differs from primary. Apps using this login will fail after failover.'
            }

            if ($s.is_disabled -ne $d.is_disabled) {
                Add-Finding -Check $check -AG $ag.Name -Instance $sec -Object $name -Status Info `
                    -Detail "Disabled state differs (primary disabled=$($s.is_disabled), secondary disabled=$($d.is_disabled))."
            }
        }

        foreach ($name in $dst.Keys) {
            if (-not $src.ContainsKey($name)) {
                Add-Finding -Check $check -AG $ag.Name -Instance $sec -Object $name -Status Info `
                    -Detail 'Exists on secondary but not on primary.'
            }
        }

        if ($missing.Count -eq 0) { continue }

        if ($canFix -and $config.AutoFix.LoginSync) {
            try {
                $results = Copy-DbaLogin -Source (Get-Conn $ag.Primary) -Destination (Get-Conn $sec) `
                    -Login $missing.ToArray()
                foreach ($r in $results) {
                    $st = switch ($r.Status) { 'Successful' { 'Changed' } 'Failed' { 'Error' } default { 'Info' } }
                    Add-Finding -Check $check -AG $ag.Name -Instance $sec -Object $r.Name -Status $st `
                        -Detail ("Copy-DbaLogin [$($r.Type)]: $($r.Status) $($r.Notes)".Trim())
                }
            }
            catch {
                Add-Finding -Check $check -AG $ag.Name -Instance $sec -Status Error -Detail $_.Exception.Message
            }
        }
        else {
            foreach ($name in $missing) {
                Add-Finding -Check $check -AG $ag.Name -Instance $sec -Object $name -Status WouldChange `
                    -Detail "Missing on secondary. Would create from $($ag.Primary) with same SID and password hash."
            }
        }
    }
}

#endregion

#region ---------- Check 2: Config rules (report only) ---------------------
#
# Rules live in .\Rules\*.psd1 (or RulesPath in the config). Each file is a
# category; each rule is one hashtable. See Rules\00-Template.psd1 for the
# full schema. Adding a check = adding a block to a rules file. No script edits.

$validSources   = @('Configuration', 'Query', 'Fact')
$validRuleTypes = @('Equals', 'NotEquals', 'Min', 'Max', 'Between', 'In', 'Expression')
$script:ExprCache = @{}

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
    return $null
}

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

function Test-InstanceInScope {
    param([string]$Instance, [hashtable]$Rule)
    $inc = if ($Rule.Instances) { @($Rule.Instances) } else { @('*') }
    $exc = if ($Rule.ExcludeInstances) { @($Rule.ExcludeInstances) } else { @() }
    (Test-Excluded $Instance $inc) -and -not (Test-Excluded $Instance $exc)
}

function Test-Rule {
    param([hashtable]$Rule, $Actual, $Facts)
    $hasValue = ($null -ne $Actual)
    if ($Rule.Rule -eq 'Equals') {
        $e = Resolve-RuleValue $Rule.Value $Actual $Facts
        return [pscustomobject]@{ Pass = ($Actual -eq $e); Expected = (Format-Value $e) }
    }
    if ($Rule.Rule -eq 'NotEquals') {
        $e = Resolve-RuleValue $Rule.Value $Actual $Facts
        return [pscustomobject]@{ Pass = ($Actual -ne $e); Expected = "anything but $(Format-Value $e)" }
    }
    if ($Rule.Rule -eq 'Min') {
        $e = Resolve-RuleValue $Rule.Min $Actual $Facts
        return [pscustomobject]@{ Pass = ($hasValue -and $Actual -ge $e); Expected = ">= $(Format-Value $e)" }
    }
    if ($Rule.Rule -eq 'Max') {
        $e = Resolve-RuleValue $Rule.Max $Actual $Facts
        return [pscustomobject]@{ Pass = ($hasValue -and $Actual -le $e); Expected = "<= $(Format-Value $e)" }
    }
    if ($Rule.Rule -eq 'Between') {
        $lo = Resolve-RuleValue $Rule.Min $Actual $Facts
        $hi = Resolve-RuleValue $Rule.Max $Actual $Facts
        return [pscustomobject]@{ Pass = ($hasValue -and $Actual -ge $lo -and $Actual -le $hi); Expected = "between $(Format-Value $lo) and $(Format-Value $hi)" }
    }
    if ($Rule.Rule -eq 'In') {
        $vals = @($Rule.Values)
        return [pscustomobject]@{ Pass = ($vals -contains $Actual); Expected = "one of: $($vals -join ', ')" }
    }
    # Expression
    $pass = [bool](Invoke-RuleExpression $Rule.Expression $Actual $Facts)
    $exp  = if ($Rule.Expected) { $Rule.Expected } else { $Rule.Expression }
    return [pscustomobject]@{ Pass = $pass; Expected = $exp }
}

# ---- Load rule files ----
$rulesPath = if ($config.RulesPath) { $config.RulesPath } else { Join-Path $PSScriptRoot 'Rules' }
$rules = New-Object System.Collections.Generic.List[object]

if (Test-Path $rulesPath) {
    foreach ($file in (Get-ChildItem -Path $rulesPath -Filter '*.psd1' | Sort-Object Name)) {
        try { $data = Import-PowerShellDataFile -Path $file.FullName }
        catch {
            Add-Finding -Check 'RuleFile' -Instance $file.Name -Status Error -Detail "Could not load: $($_.Exception.Message)"
            continue
        }
        $category = $file.BaseName -replace '^\d+[-_]', ''
        foreach ($r in @($data.Rules)) {
            if ($null -eq $r) { continue }
            if ($r.ContainsKey('Enabled') -and -not $r.Enabled) { continue }
            $problem = Test-RuleDefinition $r
            if ($problem) {
                Add-Finding -Check 'RuleFile' -Instance $file.Name -Object $r.Name -Status Error -Detail $problem
                continue
            }
            $r.Category = $category
            $rules.Add($r)
        }
    }
}
else {
    Add-Finding -Check 'RuleFile' -Instance $rulesPath -Status Error -Detail 'Rules folder not found.'
}
Write-Host "Loaded $($rules.Count) config rule(s) from $rulesPath"

# ---- Facts available to rules as $Facts ----
$factsQuery = @"
SELECT  si.cpu_count                                   AS CpuCount,
        si.physical_memory_kb / 1024                   AS PhysicalMemoryMB,
        (SELECT COUNT(*) FROM sys.dm_os_nodes
          WHERE node_state_desc = N'ONLINE')           AS NumaNodes,
        CAST(PARSENAME(CONVERT(varchar(32), SERVERPROPERTY('ProductVersion')), 4) AS int) AS MajorVersion,
        CONVERT(nvarchar(128), SERVERPROPERTY('Edition')) AS Edition,
        CONVERT(int, SERVERPROPERTY('IsHadrEnabled'))  AS IsHadrEnabled
FROM    sys.dm_os_sys_info AS si;
"@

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

$configQuery = 'SELECT name, CAST(value AS bigint) AS value, CAST(value_in_use AS bigint) AS value_in_use FROM sys.configurations;'
$configMaps  = @{}

foreach ($inst in $allInstances) {
    try {
        $map = @{}
        foreach ($row in (Invoke-Sql -Instance $inst -Query $configQuery)) { $map[$row.name] = $row }
        $configMaps[$inst] = $map

        $f = @(Invoke-Sql -Instance $inst -Query $factsQuery)[0]
        $role = if ($agRole.ContainsKey($inst)) { $agRole[$inst] } else { '' }
        $facts = [pscustomobject]@{
            Instance         = $inst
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
    catch {
        Add-Finding -Check 'ConfigRules' -Instance $inst -Status Error -Detail $_.Exception.Message
        continue
    }

    # Built-in: values configured but not yet running
    foreach ($row in $map.Values) {
        if ($row.value -ne $row.value_in_use) {
            Add-Finding -Check 'Config:Pending' -Instance $inst -Object $row.name -Status Info `
                -Detail "Configured $($row.value) but running $($row.value_in_use) - pending RECONFIGURE or restart."
        }
    }

    foreach ($rule in $rules) {
        $check = "Config:$($rule.Category)"
        try {
            if (-not (Test-InstanceInScope $inst $rule)) { continue }
            if ($rule.When -and -not [bool](Invoke-RuleExpression $rule.When $null $facts)) { continue }

            if ($rule.Source -eq 'Configuration') {
                if (-not $map.ContainsKey($rule.Setting)) {
                    Add-Finding -Check $check -Instance $inst -Object $rule.Name -Status Info `
                        -Detail "Setting '$($rule.Setting)' not present on this version - skipped."
                    continue
                }
                $actual = $map[$rule.Setting].value_in_use
            }
            elseif ($rule.Source -eq 'Fact') {
                $actual = $facts.($rule.Setting)
            }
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
        catch {
            Add-Finding -Check $check -Instance $inst -Object $rule.Name -Status Error -Detail "Rule failed: $($_.Exception.Message)"
        }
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
            if ($config.ConfigParityIgnore -contains $name) { continue }
            if (-not $s.ContainsKey($name)) { continue }
            if ($p[$name].value_in_use -ne $s[$name].value_in_use) {
                Add-Finding -Check 'Config:Parity' -AG $ag.Name -Instance $sec -Object $name -Status Review `
                    -Detail "Primary $($ag.Primary) = $($p[$name].value_in_use), this replica = $($s[$name].value_in_use). Behavior changes after failover."
            }
        }
    }
}

#endregion

#region ---------- Check 3: Orphaned users ---------------------------------

$dbListQuery = @"
SELECT name
FROM   sys.databases
WHERE  database_id > 4
  AND  state = 0
  AND  DATABASEPROPERTYEX(name, 'Updateability') = 'READ_WRITE';
"@

# Only users meant to map to a server login (excludes contained users and WITHOUT LOGIN users)
$orphanQuery = @"
SELECT  dp.name               AS user_name,
        dp.type_desc          AS user_type,
        ln.name               AS same_name_login,
        ln.type_desc          AS same_name_login_type
FROM    sys.database_principals AS dp
LEFT JOIN sys.server_principals AS sp
       ON sp.sid = dp.sid
LEFT JOIN sys.server_principals AS ln
       ON ln.name COLLATE DATABASE_DEFAULT = dp.name COLLATE DATABASE_DEFAULT
WHERE   dp.type IN ('S', 'U', 'G')
  AND   dp.authentication_type_desc = 'INSTANCE'
  AND   dp.principal_id > 4
  AND   dp.sid IS NOT NULL
  AND   sp.sid IS NULL;
"@

$remapSql = "DECLARE @s nvarchar(max) = N'ALTER USER ' + QUOTENAME(@u) + N' WITH LOGIN = ' + QUOTENAME(@u) + N';'; EXEC sys.sp_executesql @s;"

foreach ($inst in $allInstances) {
    $check = 'OrphanedUsers'
    try { $dbs = @(Invoke-Sql -Instance $inst -Query $dbListQuery | ForEach-Object { $_.name }) }
    catch {
        Add-Finding -Check $check -Instance $inst -Status Error -Detail $_.Exception.Message
        continue
    }

    foreach ($db in $dbs) {
        if (Test-Excluded $db $config.Exclude.Databases) { continue }

        try { $orphans = @(Invoke-Sql -Instance $inst -Database $db -Query $orphanQuery) }
        catch {
            Add-Finding -Check $check -Instance $inst -Object $db -Status Error -Detail $_.Exception.Message
            continue
        }

        foreach ($o in $orphans) {
            $obj = "$db.$($o.user_name)"
            $fixable = ($o.user_type -eq 'SQL_USER' -and $o.same_name_login_type -eq 'SQL_LOGIN')

            if (-not $fixable) {
                $why = if ($o.same_name_login) { "Login '$($o.same_name_login)' exists but is $($o.same_name_login_type)." } else { 'No login with the same name.' }
                Add-Finding -Check $check -Instance $inst -Object $obj -Status Review `
                    -Detail "Orphaned $($o.user_type). $why Drop the user or create/map a login."
                continue
            }

            if ($canFix -and $config.AutoFix.OrphanedUsers) {
                try {
                    Invoke-Sql -Instance $inst -Database $db -Query $remapSql -Params @{ u = $o.user_name } | Out-Null
                    Add-Finding -Check $check -Instance $inst -Object $obj -Status Changed `
                        -Detail "Remapped to SQL login '$($o.same_name_login)' (ALTER USER WITH LOGIN)."
                }
                catch {
                    Add-Finding -Check $check -Instance $inst -Object $obj -Status Error -Detail $_.Exception.Message
                }
            }
            else {
                Add-Finding -Check $check -Instance $inst -Object $obj -Status WouldChange `
                    -Detail "Orphaned SQL user. Would remap to same-named SQL login '$($o.same_name_login)'."
            }
        }
    }
}

#endregion

#region ---------- Check 4: Agent jobs missing on replicas -----------------

foreach ($ag in $ags.Values) {
    $check = 'AgentJobs'
    try {
        $pJobs = @(Get-DbaAgentJob -SqlInstance (Get-Conn $ag.Primary) -EnableException |
            Where-Object { -not (Test-Excluded $_.Name $config.Exclude.Jobs) })
    }
    catch {
        Add-Finding -Check $check -AG $ag.Name -Instance $ag.Primary -Status Error -Detail $_.Exception.Message
        continue
    }
    $pNames = @($pJobs | ForEach-Object { $_.Name })

    foreach ($sec in $ag.Secondaries) {
        try {
            $sNames = @(Get-DbaAgentJob -SqlInstance (Get-Conn $sec) -EnableException |
                Where-Object { -not (Test-Excluded $_.Name $config.Exclude.Jobs) } |
                ForEach-Object { $_.Name })
        }
        catch {
            Add-Finding -Check $check -AG $ag.Name -Instance $sec -Status Error -Detail $_.Exception.Message
            continue
        }

        $missing = @($pNames | Where-Object { $sNames -notcontains $_ })
        foreach ($n in ($sNames | Where-Object { $pNames -notcontains $_ })) {
            Add-Finding -Check $check -AG $ag.Name -Instance $sec -Object $n -Status Info `
                -Detail 'Job exists on secondary but not on primary.'
        }

        if ($missing.Count -eq 0) { continue }

        if ($canFix -and $config.AutoFix.AgentJobs) {
            try {
                $results = Copy-DbaAgentJob -Source (Get-Conn $ag.Primary) -Destination (Get-Conn $sec) `
                    -Job $missing -DisableOnDestination
                foreach ($r in $results) {
                    $st = switch ($r.Status) { 'Successful' { 'Changed' } 'Failed' { 'Error' } default { 'Info' } }
                    $note = if ($st -eq 'Changed') { 'Created DISABLED - confirm it checks sys.fn_hadr_is_primary_replica, then enable.' } else { $r.Notes }
                    Add-Finding -Check $check -AG $ag.Name -Instance $sec -Object $r.Name -Status $st `
                        -Detail "Copy-DbaAgentJob: $($r.Status). $note"
                }
            }
            catch {
                Add-Finding -Check $check -AG $ag.Name -Instance $sec -Status Error -Detail $_.Exception.Message
            }
        }
        else {
            foreach ($n in $missing) {
                Add-Finding -Check $check -AG $ag.Name -Instance $sec -Object $n -Status WouldChange `
                    -Detail "Missing on secondary. Would copy from $($ag.Primary) as DISABLED."
            }
        }
    }
}

#endregion

#region ---------- Report ---------------------------------------------------

$findings = $script:Findings.ToArray()
$findings | Export-Csv -Path (Join-Path $outDir 'findings.csv') -NoTypeInformation
$findings | ConvertTo-Json -Depth 3 | Set-Content -Path (Join-Path $outDir 'findings.json') -Encoding UTF8

$sections = [ordered]@{
    Changed     = 'Changed tonight'
    Error       = 'Errors - a check could not run'
    Review      = 'Needs your review'
    WouldChange = 'Would change (Report mode or auto-fix off)'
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
.sum td{font-weight:600}
</style>
'@

$html = New-Object System.Text.StringBuilder
[void]$html.Append("<html><head>$css</head><body>")
[void]$html.Append("<h2>JrDba run $runStamp - Mode: $Mode - $($ags.Count) AGs, $($allInstances.Count) instances</h2>")
[void]$html.Append('<table class="sum"><tr>')
foreach ($k in $sections.Keys) { [void]$html.Append("<td>$($sections[$k]): $($count[$k])</td>") }
[void]$html.Append('</tr></table>')

foreach ($k in $sections.Keys) {
    $rows = @($findings | Where-Object Status -eq $k)
    if ($rows.Count -eq 0) { continue }
    [void]$html.Append("<h2>$($sections[$k]) ($($rows.Count))</h2>")
    $frag = $rows | Sort-Object Check, AG, Instance, Object |
        Select-Object Check, AG, Instance, Object, Detail |
        ConvertTo-Html -Fragment
    [void]$html.Append(($frag -join "`n"))
}
[void]$html.Append('</body></html>')

$htmlPath = Join-Path $outDir 'report.html'
$html.ToString() | Set-Content -Path $htmlPath -Encoding UTF8

$subject = "JrDba [$($config.Mail.SubjectTag)] $Mode - $($count.Changed) changed, $($count.Review) review, $($count.Error) errors"
Write-Host $subject

if (-not $NoEmail -and $config.Mail.SmtpServer) {
    try {
        Send-MailMessage -SmtpServer $config.Mail.SmtpServer -From $config.Mail.From -To $config.Mail.To `
            -Subject $subject -Body $html.ToString() -BodyAsHtml `
            -Attachments (Join-Path $outDir 'findings.csv') -WarningAction SilentlyContinue
    }
    catch {
        Write-Warning "Email failed: $($_.Exception.Message)"
    }
}

Stop-Transcript | Out-Null

if ($count.Error -gt 0) { exit 1 } else { exit 0 }

#endregion
