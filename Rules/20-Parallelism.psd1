@{
    Rules = @(
        @{
            Name    = 'MAXDOP per Microsoft guidance'
            Source  = 'Configuration'
            Setting = 'max degree of parallelism'
            Rule    = 'Between'
            Min     = 1
            Max     = '[math]::Min(8, $Facts.CpuPerNuma)'
            Note    = '0 = unlimited. Guidance: no more than 8 and no more than cores per NUMA node.'
        }
        @{
            Name    = 'Cost threshold for parallelism'
            Source  = 'Configuration'
            Setting = 'cost threshold for parallelism'
            Rule    = 'Min'
            Min     = 50
            Note    = 'Default of 5 makes trivial queries go parallel.'
        }
    )
}
