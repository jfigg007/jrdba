Local overrides for this install. Add this folder after the shared rules in
RulesPath (JrDba.config.psd1), then drop .psd1 files here, for example:

@{
    Rules = @(
        @{ Name = 'Cost threshold for parallelism'; Min = 40 }
        @{ Name = 'Remote DAC enabled'; Enabled = $false }
        @{ Name = 'MAXDOP per Microsoft guidance'; ExcludeGroups = @('Vendor*') }
    )
}
