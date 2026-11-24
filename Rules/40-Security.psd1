@{
    Rules = @(
        @{
            Name    = 'xp_cmdshell disabled'
            Source  = 'Configuration'
            Setting = 'xp_cmdshell'
            Rule    = 'Equals'
            Value   = 0
        }
        @{
            Name    = 'Ole Automation disabled'
            Source  = 'Configuration'
            Setting = 'Ole Automation Procedures'
            Rule    = 'Equals'
            Value   = 0
        }
        @{
            Name    = 'sa login disabled'
            Source  = 'Query'
            Rule    = 'Equals'
            Value   = 1
            Query   = 'SELECT CAST(is_disabled AS int) FROM sys.server_principals WHERE sid = 0x01;'
        }
    )
}
