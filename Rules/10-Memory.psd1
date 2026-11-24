@{
    Rules = @(
        @{
            Name    = 'Max server memory not default'
            Source  = 'Configuration'
            Setting = 'max server memory (MB)'
            Rule    = 'NotEquals'
            Value   = 2147483647
            Note    = 'Unlimited lets SQL Server starve the OS.'
        }
        @{
            Name    = 'Max server memory 70-90% of RAM'
            Source  = 'Configuration'
            Setting = 'max server memory (MB)'
            Rule    = 'Between'
            Min     = '$Facts.PhysicalMemoryMB * 0.70'
            Max     = '$Facts.PhysicalMemoryMB * 0.90'
            When    = '$Facts.PhysicalMemoryMB -ge 16384'
            Note    = 'Leave headroom for the OS and other processes.'
        }
        @{
            Name    = 'Min server memory below max'
            Source  = 'Query'
            Rule    = 'Equals'
            Value   = 1
            Query   = @'
SELECT CASE WHEN mn.value_in_use < mx.value_in_use THEN 1 ELSE 0 END
FROM sys.configurations mn
JOIN sys.configurations mx ON mx.name = 'max server memory (MB)'
WHERE mn.name = 'min server memory (MB)';
'@
            Note    = 'Min server memory equal to max prevents SQL from releasing memory under pressure.'
        }
    )
}
