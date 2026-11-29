<#
  Test harness: calls the bridge's own functions without going through a real request.

  The bridge is a script, not a module, and its functions are not exported. The only way to
  reach them without copying them into the test is to dot-source the real file — so this
  process is handed a harmless request on stdin (the bridge answers it with an "unknown op"
  line, which the caller ignores) and the scenarios come from a JSON file named in argv,
  because the bridge consumes all of stdin.

  Scenario kinds:
    proof      Find-NewRecycleRecord against a hand-written fake bin (the default)
    diagnosis  Get-FailureDiagnosis for one SHFileOperation code and path
    quota      Get-BinQuota for one volume root
    binfull    Test-BinFull for a limit and a usage figure

  Usage: pwsh -NoProfile -File test/proof-harness.ps1 <descriptor.json>
  Descriptor: { "scenarios": [ … ] }
  Output: one `RESULT <json>` line with one object per scenario.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$descriptorPath = $args[0]
$descriptor = Get-Content -LiteralPath $descriptorPath -Raw | ConvertFrom-Json

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here '..' 'scripts' 'recycle-bin.ps1')

$has = { param($obj, $name) $obj.PSObject.Properties.Name -contains $name }

$results = foreach ($scenario in $descriptor.scenarios) {
    $kind = if (& $has $scenario 'kind') { [string]$scenario.kind } else { 'proof' }
    switch ($kind) {
        'diagnosis' {
            $threw = $false
            $text = $null
            try {
                $text = Get-FailureDiagnosis -Code ([int]$scenario.code) -Path ([string]$scenario.path)
            } catch {
                $threw = $true
                $text = $_.Exception.Message.Split([char]10)[0]
            }
            [pscustomobject]@{ name = $scenario.name; kind = 'diagnosis'; threw = $threw; text = $text }
        }
        'quota' {
            $quota = Get-BinQuota -Root ([string]$scenario.root)
            [pscustomobject]@{ name = $scenario.name; kind = 'quota'; status = $quota.status; maxBytes = $quota.maxBytes; nuke = $quota.nuke }
        }
        'binfull' {
            # The parentheses matter: `& $has $scenario 'maxBytes' -and …` would pass `-and` and
            # the rest to the script block as more arguments.
            $max = $null
            if ((& $has $scenario 'maxBytes') -and ($null -ne $scenario.maxBytes)) { $max = [int64]$scenario.maxBytes }
            $full = Test-BinFull -MaxBytes $max -UsedBytes ([int64]$scenario.usedBytes)
            [pscustomobject]@{ name = $scenario.name; kind = 'binfull'; full = $full }
        }
        'binmessage' {
            $text = Format-BinFullMessage -Root ([string]$scenario.root) `
                -UsedBytes ([int64]$scenario.usedBytes) -MaxBytes ([int64]$scenario.maxBytes) -Items ([int64]$scenario.items)
            [pscustomobject]@{ name = $scenario.name; kind = 'binmessage'; text = $text }
        }
        default {
            $records = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($path in $scenario.before) { [void]$records.Add($path) }
            $beforeStatus = if (& $has $scenario 'beforeStatus') { $scenario.beforeStatus } else { 'ok' }
            $before = [pscustomobject]@{ status = $beforeStatus; records = $records }
            $proof = Find-NewRecycleRecord -Root $scenario.root -Path $scenario.target `
                -Before $before -WantDirectory ([bool]$scenario.wantDirectory)
            [pscustomobject]@{ name = $scenario.name; kind = 'proof'; status = $proof.status; record = $proof.record }
        }
    }
}

Write-Output ('RESULT ' + (ConvertTo-Json @($results) -Depth 5 -Compress))
