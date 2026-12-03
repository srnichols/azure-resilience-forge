#Requires -Version 7.4

# ConvertTo-RecoveryDuration: the one parser of the targets of a manifest. It reads the ISO 8601 form PnDTnHnMnS and the short form
# (15m, 1h, 4h, 1d, 30s), matches with -cmatch, \A, \z and [0-9] before anything is converted, and refuses everything else with the typed InvalidTarget.

BeforeDiscovery {
    # Text and the seconds that it must give. The last rows sit on the limit of 366 days (31,622,400 seconds), one unit of each kind.
    $script:Accepted = @(
        @{ Text = '15m'; Seconds = 900 }
        @{ Text = 'PT15M'; Seconds = 900 }
        @{ Text = '1h'; Seconds = 3600 }
        @{ Text = 'PT1H'; Seconds = 3600 }
        @{ Text = '4h'; Seconds = 14400 }
        @{ Text = 'PT4H'; Seconds = 14400 }
        @{ Text = '1d'; Seconds = 86400 }
        @{ Text = 'P1D'; Seconds = 86400 }
        @{ Text = '30s'; Seconds = 30 }
        @{ Text = 'PT30S'; Seconds = 30 }
        @{ Text = '1s'; Seconds = 1 }
        @{ Text = 'PT1S'; Seconds = 1 }
        @{ Text = 'P1DT2H30M'; Seconds = 95400 }
        @{ Text = 'PT90M'; Seconds = 5400 }
        @{ Text = 'PT36H'; Seconds = 129600 }
        @{ Text = 'P1DT1S'; Seconds = 86401 }
        @{ Text = 'P2DT3H4M5S'; Seconds = 183845 }
        @{ Text = '10m'; Seconds = 600 }
        @{ Text = 'PT0H5M'; Seconds = 300 }
        @{ Text = 'P366D'; Seconds = 31622400 }
        @{ Text = '366d'; Seconds = 31622400 }
        @{ Text = '8784h'; Seconds = 31622400 }
        @{ Text = '527040m'; Seconds = 31622400 }
        @{ Text = '31622400s'; Seconds = 31622400 }
        @{ Text = 'PT8784H'; Seconds = 31622400 }
    )

    # Text that must be refused with InvalidTarget; the first fourteen are the ambiguous or invalid forms that the target rules name.
    $script:Refused = @(
        @{ Case = 'a month'; Text = 'P1M' }
        @{ Case = 'a year'; Text = 'P1Y' }
        @{ Case = 'a week'; Text = 'P1W' }
        @{ Case = 'zero minutes'; Text = '0m' }
        @{ Case = 'minus five minutes'; Text = '-5m' }
        @{ Case = 'words'; Text = 'five minutes' }
        @{ Case = 'an upper case unit'; Text = '1H' }
        @{ Case = 'a leading zero'; Text = '05m' }
        @{ Case = 'a T with nothing after it'; Text = 'PT' }
        @{ Case = 'a fraction of an hour'; Text = 'PT1.5H' }
        @{ Case = 'a negative ISO duration'; Text = '-PT5M' }
        @{ Case = 'zero seconds in the ISO form'; Text = 'PT0S' }
        @{ Case = 'zero days in the ISO form'; Text = 'P0D' }
        @{ Case = 'one day more than 366'; Text = 'P367D' }
        @{ Case = 'a short form that ends in a line feed'; Text = "15m`n" }
        @{ Case = 'an ISO form that ends in a line feed'; Text = "PT15M`n" }
        @{ Case = 'a short form that starts with a line feed'; Text = "`n15m" }
        @{ Case = 'an upper case minute'; Text = '15M' }
        @{ Case = 'an upper case second'; Text = '30S' }
        @{ Case = 'an upper case day'; Text = '1D' }
        @{ Case = 'a space before the unit'; Text = '15 m' }
        @{ Case = 'a space before the number'; Text = ' 15m' }
        @{ Case = 'a space after the unit'; Text = '15m ' }
        @{ Case = 'no unit'; Text = '15' }
        @{ Case = 'no number'; Text = 'm' }
        @{ Case = 'a fraction in the short form'; Text = '1.5h' }
        @{ Case = 'a plus sign'; Text = '+5m' }
        @{ Case = 'two units in the short form'; Text = '1d1h' }
        @{ Case = 'full width digits'; Text = ([string][char]0xFF11 + [string][char]0xFF15 + 'm') }
        @{ Case = 'Arabic-Indic digits'; Text = ([string][char]0x0661 + [string][char]0x0665 + 'm') }
        @{ Case = 'Devanagari digits in the ISO form'; Text = ('PT' + [string][char]0x0967 + [string][char]0x096B + 'M') }
        @{ Case = 'a zero-width space after the unit'; Text = ('15m' + [string][char]0x200B) }
        @{ Case = 'a zero-width space inside the number'; Text = ('1' + [string][char]0x200B + '5m') }
        @{ Case = 'a soft hyphen inside the unit text'; Text = ('PT15' + [string][char]0x00AD + 'M') }
        @{ Case = 'the Kelvin sign for a K'; Text = ([string][char]0x212A + '1') }
        @{ Case = 'a lower case ISO form'; Text = 'pt15m' }
        @{ Case = 'a P with nothing after it'; Text = 'P' }
        @{ Case = 'a P and a number'; Text = 'P1' }
        @{ Case = 'a time part with no unit'; Text = 'PT15' }
        @{ Case = 'a day part with a T and no time'; Text = 'P1DT' }
        @{ Case = 'units in the wrong order'; Text = 'PT1M1H' }
        @{ Case = 'a unit twice'; Text = 'PT1H1H' }
        @{ Case = 'a negative number inside the time part'; Text = 'PT-5M' }
        @{ Case = 'a negative number of days'; Text = 'P-1D' }
        @{ Case = 'a fraction of a second'; Text = 'PT0.5S' }
        @{ Case = 'a fraction of a day'; Text = 'P1.5D' }
        @{ Case = 'zero everywhere in the ISO form'; Text = 'P0DT0H0M0S' }
        @{ Case = 'zero hours in the ISO form'; Text = 'PT0H' }
        @{ Case = 'a week with days'; Text = 'P1W1D' }
        @{ Case = 'one second more than 366 days (short form)'; Text = '31622401s' }
        @{ Case = '367 days (short form)'; Text = '367d' }
        @{ Case = 'one minute more than 366 days (short form)'; Text = '527041m' }
        @{ Case = 'one hour more than 366 days (short form)'; Text = '8785h' }
        @{ Case = 'one hour more than 366 days (ISO form)'; Text = 'PT8785H' }
        @{ Case = 'one second more than 366 days (ISO form)'; Text = 'P366DT1S' }
        @{ Case = 'a number that no long holds (short form)'; Text = '99999999999999999999d' }
        @{ Case = 'a number that no TimeSpan holds (ISO form)'; Text = 'P99999999999999999999D' }
        @{ Case = 'a number of hours that no TimeSpan holds'; Text = 'PT99999999999999999999H' }
        @{ Case = 'an empty string'; Text = '' }
        @{ Case = 'white space only'; Text = '   ' }
    )

    # Values that are no text at all: a number, a boolean, a TimeSpan, a list that holds the right text, a dictionary. Null too (the case below).
    $script:NotText = @(
        @{ Case = 'an integer'; Kind = 'integer' }
        @{ Case = 'a double'; Kind = 'double' }
        @{ Case = 'a boolean'; Kind = 'boolean' }
        @{ Case = 'a TimeSpan'; Kind = 'timespan' }
        @{ Case = 'a list that holds the text 15m'; Kind = 'list' }
        @{ Case = 'a dictionary'; Kind = 'dictionary' }
        @{ Case = 'null'; Kind = 'null' }
    )

    # The same value, 15 minutes, in the forms that are equal; each pair has to give the same TimeSpan.
    $script:EqualPair = @(
        @{ Left = 'PT15M'; Right = '15m' }
        @{ Left = 'PT1H'; Right = '1h' }
        @{ Left = 'PT4H'; Right = '4h' }
        @{ Left = 'P1D'; Right = '1d' }
        @{ Left = 'PT30S'; Right = '30s' }
        @{ Left = 'PT24H'; Right = '1d' }
        @{ Left = 'PT60M'; Right = '1h' }
        @{ Left = 'P1DT2H30M'; Right = '95400s' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'MeasuredRecoveryTestSupport.ps1')
    $script:Import = Import-MeasuredModule

    # What a call throws, as the error record, or $null when it throws nothing.
    function Get-ThrownError {
        param([Parameter(Mandatory)][scriptblock]$Call)
        try { & $Call } catch { return $_ }
        $null
    }
}

AfterAll {
    Remove-MeasuredModule -State $script:Import
}

Describe 'ConvertTo-RecoveryDuration: the forms that a target may take' {
    It 'reads <Text> as <Seconds> seconds and returns a [timespan]' -ForEach $script:Accepted {
        $span = ConvertTo-RecoveryDuration -Value $Text
        $span | Should -BeOfType ([timespan])
        $span.TotalSeconds | Should -Be $Seconds
    }

    It 'gives the same TimeSpan for <Left> and <Right>' -ForEach $script:EqualPair {
        (ConvertTo-RecoveryDuration -Value $Left) | Should -Be (ConvertTo-RecoveryDuration -Value $Right)
    }

    It 'reads 15m and PT15M as exactly 15 minutes' {
        (ConvertTo-RecoveryDuration -Value '15m') | Should -Be ([timespan]::FromMinutes(15))
        (ConvertTo-RecoveryDuration -Value 'PT15M') | Should -Be ([timespan]::FromMinutes(15))
    }
}

Describe 'ConvertTo-RecoveryDuration: what it refuses' {
    It 'refuses <Case> with the typed InvalidTarget' -ForEach $script:Refused {
        $record = Get-ThrownError -Call { ConvertTo-RecoveryDuration -Value $Text }
        $record | Should -Not -BeNullOrEmpty
        $record | Should -BeOfType ([System.Management.Automation.ErrorRecord])
        $record.FullyQualifiedErrorId | Should -BeExactly 'InvalidTarget'
    }

    It 'refuses <Case> with the typed InvalidTarget, and Should -Throw -ErrorId says the same' -ForEach $script:NotText {
        $value = switch ($Kind) {
            'integer' { 15 }
            'double' { 15.5 }
            'boolean' { $true }
            'timespan' { [timespan]::FromMinutes(15) }
            'list' { , @('15m') }
            'dictionary' { @{ rto = '15m' } }
            default { $null }
        }
        { ConvertTo-RecoveryDuration -Value $value } | Should -Throw -ErrorId 'InvalidTarget'
        (Get-ThrownError -Call { ConvertTo-RecoveryDuration -Value $value }).FullyQualifiedErrorId | Should -BeExactly 'InvalidTarget'
    }

    It 'throws a terminating error, so that -ErrorAction SilentlyContinue cannot hide it' {
        { ConvertTo-RecoveryDuration -Value 'P1M' -ErrorAction SilentlyContinue } | Should -Throw -ErrorId 'InvalidTarget'
    }

    It 'never lets a value that can hold an identity into the message: the value is named only when it is at most 32 characters of letters, digits and . + -' {
        $named = Get-ThrownError -Call { ConvertTo-RecoveryDuration -Value 'P1M' }
        $named.Exception.Message | Should -BeLike '*P1M*'
        $named.Exception.Message | Should -BeLike "*'Value'*"

        $negative = Get-ThrownError -Call { ConvertTo-RecoveryDuration -Value '-5m' }
        $negative.Exception.Message | Should -BeLike '*-5m*'

        $words = Get-ThrownError -Call { ConvertTo-RecoveryDuration -Value 'five minutes' }
        $words.Exception.Message | Should -Not -BeLike '*five*'

        $shape = Get-ThrownError -Call { ConvertTo-RecoveryDuration -Value ('P' + ('1' * 30) + 'D') }
        $shape.Exception.Message | Should -BeLike ('*P' + ('1' * 30) + 'D*') -Because 'a value of 32 characters is named'

        $over = Get-ThrownError -Call { ConvertTo-RecoveryDuration -Value ('P' + ('1' * 31) + 'D') }
        $over.Exception.Message | Should -Not -BeLike '*111*' -Because 'a value of 33 characters is not named'

        $hidden = Get-ThrownError -Call { ConvertTo-RecoveryDuration -Value ('P1M' + [string][char]0x200B) }
        $hidden.Exception.Message | Should -Not -BeLike '*P1M*' -Because 'a value that holds a character outside the set is never quoted'

        $slash = Get-ThrownError -Call { ConvertTo-RecoveryDuration -Value '/subscriptions/x' }
        $slash.Exception.Message | Should -Not -BeLike '*subscriptions*'
    }

    It 'checks the shape before it converts: the ISO forms that XmlConvert reads leniently are refused by the pattern (P1M, P1Y, PT0S, P0D and -PT5M)' {
        foreach ($text in @('P1M', 'P1Y', 'PT0S', 'P0D', '-PT5M')) {
            # The premise: the converter alone reads each of them, so only the pattern in front of it can refuse them.
            { [System.Xml.XmlConvert]::ToTimeSpan($text) } | Should -Not -Throw
            { ConvertTo-RecoveryDuration -Value $text } | Should -Throw -ErrorId 'InvalidTarget'
        }
    }
}
