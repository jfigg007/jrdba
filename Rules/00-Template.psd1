# =====================================================================
#  JrDba rule template - copy a block into any Rules\*.psd1 file.
#  Each file = one category (file name shows in the report, e.g.
#  "Config:Memory"). A leading number like "10-" is only for sort order.
# =====================================================================
#
#  REQUIRED
#    Name      Short unique name shown in the report.
#    Source    Where the value comes from:
#                'Configuration'  sys.configurations value_in_use  (needs Setting)
#                'Query'          any T-SQL; first column of first row (needs Query)
#                'Fact'           a server fact below               (needs Setting)
#    Rule      How to judge it:
#                'Equals'     Value = x
#                'NotEquals'  Value = x
#                'Min'        Min   = x        (actual >= x)
#                'Max'        Max   = x        (actual <= x)
#                'Between'    Min   = x; Max = y
#                'In'         Values = @(a, b, c)
#                'Expression' Expression = '<PowerShell that returns $true when OK>'
#
#  OPTIONAL
#    Setting          sp_configure name, or fact name for Source 'Fact'.
#    Query            T-SQL for Source 'Query'.
#    Database         Database for the Query (default master).
#    Note             Extra text added to the finding (why it matters / how to fix).
#    Severity         'Review' (default) or 'Info'.
#    When             Only run if this is true, e.g. '$Facts.MajorVersion -ge 16'.
#    Instances        Wildcards the rule applies to (default '*').
#    ExcludeInstances Wildcards to skip.
#    Groups           CMS group wildcards the rule applies to, e.g. 'Prod*'.
#    ExcludeGroups    CMS group wildcards to skip.
#    Category         Report grouping (default: the file name).
#    Expected         Friendly text for the report on Expression rules.
#    Enabled          $false to turn a rule off without deleting it.
#
#  DYNAMIC VALUES
#    Any Value/Min/Max string containing '$' is evaluated as PowerShell,
#    so targets can depend on the server. Available variables:
#      $Value                    the actual value found
#      $Facts.CpuCount           logical CPUs
#      $Facts.NumaNodes          online NUMA nodes
#      $Facts.CpuPerNuma         logical CPUs per NUMA node
#      $Facts.PhysicalMemoryMB   server RAM in MB
#      $Facts.MajorVersion       13=2016 14=2017 15=2019 16=2022 17=2025
#      $Facts.Edition            e.g. 'Enterprise Edition: Core-based Licensing'
#      $Facts.IsHadrEnabled      $true if AlwaysOn is enabled
#      $Facts.AgRole             'Primary', 'Secondary', 'Mixed' or '' (not in an AG)
#      $Facts.Instance           instance name
#      $Facts.CmsGroup           CMS group path, e.g. 'Prod\AG'
#
#  OVERRIDES
#    A rule with the same Name in a later RulesPath location only needs the
#    keys it changes:
#      @{ Name = 'Cost threshold for parallelism'; Min = 40 }
#      @{ Name = 'Remote DAC enabled'; Enabled = $false }
#      @{ Name = 'xp_cmdshell disabled'; ExcludeGroups = @('Legacy*') }
#
#  CHECK YOUR WORK
#    .\Invoke-JrDba.ps1 -ValidateRules   (no server connections)
#
#  EXAMPLES
#    @{ Name = 'xp_cmdshell off'; Source = 'Configuration'; Setting = 'xp_cmdshell'
#       Rule = 'Equals'; Value = 0 }
#
#    @{ Name = 'Max memory 70-90% of RAM'; Source = 'Configuration'
#       Setting = 'max server memory (MB)'; Rule = 'Between'
#       Min = '$Facts.PhysicalMemoryMB * 0.70'; Max = '$Facts.PhysicalMemoryMB * 0.90' }
#
#    @{ Name = 'Database owner is sa'; Source = 'Query'; Rule = 'Equals'; Value = 0
#       Query = "SELECT COUNT(*) FROM sys.databases WHERE owner_sid <> 0x01 AND database_id > 4" }
#
#    @{ Name = 'Enterprise on AG replicas'; Source = 'Fact'; Setting = 'Edition'
#       Rule = 'Expression'; Expression = '$Value -like "Enterprise*"'
#       When = '$Facts.AgRole -ne ""'; Expected = 'Enterprise edition' }
# =====================================================================
@{
    Rules = @()
}
