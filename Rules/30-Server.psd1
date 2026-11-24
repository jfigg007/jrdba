@{
    Rules = @(
        @{
            Name    = 'Optimize for ad hoc workloads'
            Source  = 'Configuration'
            Setting = 'optimize for ad hoc workloads'
            Rule    = 'Equals'
            Value   = 1
        }
        @{
            Name    = 'Backup compression default'
            Source  = 'Configuration'
            Setting = 'backup compression default'
            Rule    = 'Equals'
            Value   = 1
        }
        @{
            Name    = 'Backup checksum default'
            Source  = 'Configuration'
            Setting = 'backup checksum default'
            Rule    = 'Equals'
            Value   = 1
        }
        @{
            Name    = 'Remote DAC enabled'
            Source  = 'Configuration'
            Setting = 'remote admin connections'
            Rule    = 'Equals'
            Value   = 1
            Note    = 'Lets you connect remotely with the DAC when the server is unresponsive.'
        }
    )
}
