@{
    Rules = @(
        @{
            Name    = 'TempDB data file count'
            Source  = 'Query'
            Rule    = 'Min'
            Min     = '[math]::Min(8, $Facts.CpuCount)'
            Query   = 'SELECT COUNT(*) FROM tempdb.sys.database_files WHERE type = 0;'
            Note    = 'One data file per core up to 8; add in fours only if contention persists.'
        }
        @{
            Name    = 'TempDB data files equally sized'
            Source  = 'Query'
            Rule    = 'Equals'
            Value   = 1
            Query   = 'SELECT COUNT(DISTINCT size) FROM tempdb.sys.database_files WHERE type = 0;'
            Note    = 'Unequal sizes break proportional fill and concentrate allocation contention.'
        }
    )
}
