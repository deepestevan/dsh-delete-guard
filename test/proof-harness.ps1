<#
  Test harness: drives the bridge's proof functions against a **fake** volume.

  The bridge is a script, not a module, and its functions are not exported. The only way to
  reach the ones that matter without copying them into the test is to dot-source the real
  file — so this process is handed a harmless request on stdin (the bridge answers it with an
  "unknown op" line, which the caller ignores) and the scenarios come from a JSON file named
  in argv instead, because the bridge consumes all of stdin.

  Why a fake volume at all: the two failure modes this proves cannot be produced against a
  real one. A record that is not new, or a record whose `$R` item is missing, can only be
  arranged by writing the bin's `$I`/`$R` files by hand.

  Usage: pwsh -NoProfile -File test/proof-harness.ps1 <descriptor.json>
  Descriptor: { "scenarios": [ { name, root, target, wantDirectory, before: [...],
                                 beforeStatus? } ] }
  Output: one `RESULT <json>` line with `[{ name, status, record }]`.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$descriptorPath = $args[0]
$descriptor = Get-Content -LiteralPath $descriptorPath -Raw | ConvertFrom-Json

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here '..' 'scripts' 'recycle-bin.ps1')

$results = foreach ($scenario in $descriptor.scenarios) {
    $records = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($path in $scenario.before) { [void]$records.Add($path) }
    $beforeStatus = if ($scenario.PSObject.Properties.Name -contains 'beforeStatus') { $scenario.beforeStatus } else { 'ok' }
    $before = [pscustomobject]@{ status = $beforeStatus; records = $records }
    $proof = Find-NewRecycleRecord -Root $scenario.root -Path $scenario.target `
        -Before $before -WantDirectory ([bool]$scenario.wantDirectory)
    [pscustomobject]@{ name = $scenario.name; status = $proof.status; record = $proof.record }
}

Write-Output ('RESULT ' + (ConvertTo-Json @($results) -Depth 5 -Compress))
