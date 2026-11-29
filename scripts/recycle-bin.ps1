<#
.SYNOPSIS
  Recycle Bin bridge for the dsh-delete-guard plugin.

.DESCRIPTION
  Reads one JSON request from stdin and writes one JSON response to stdout.

  Requests:
    { "op": "recycle",  "paths": ["C:\\a\\b.txt", ...] }
    { "op": "usage",    "drive": "C:" }
  Responses:
    { "recycled": [...], "failures": [{ "path": "...", "error": "..." }] }
    { "items": 12, "bytes": 345678 }
    { "freeBytes": 99999999 }

  The recycle operation uses SHFileOperationW with FOF_ALLOWUNDO, the same
  Win32 path Explorer uses, so the bin's $I/$R metadata is written correctly.
  A failed move is reported, never silently escalated to a permanent delete.
  Paths whose volume has no bin at all (UNC shares, mapped network drives,
  exFAT/FAT32 volumes) are refused before the call: SHFileOperationW would
  erase them and return 0.
  Success is reported only when a `$I` record that did not exist before the call appears for
  that path **and** the `$R` item beside it exists with the same kind. A path that vanished
  without a record is reported as an erasure — "the path is gone" is what a permanent delete
  looks like too.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# stdin/stdout are UTF-8 by contract with the Node bridge in lib/recycle.js.
# [Console]::InputEncoding is NOT UTF-8 here: it follows the OEM code page (936
# on a zh-CN box), so reading through [Console]::In decodes the incoming UTF-8
# bytes as GBK. Every non-ASCII path then arrives as mojibake (UTF-8 bytes
# reinterpreted as GBK), and the shell rejects the whole batch as invalid.
# Decode the raw standard-input stream explicitly instead of trusting the
# console's configured code page.
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8NoBom = [System.Text.UTF8Encoding]::new($false)

# --- Win32 interop -----------------------------------------------------------

if (-not ('RecycleBinNative' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

[StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode, Pack = 8)]
public struct SHFILEOPSTRUCTW
{
    public IntPtr hwnd;
    public uint   wFunc;
    [MarshalAs(UnmanagedType.LPWStr)] public string pFrom;
    [MarshalAs(UnmanagedType.LPWStr)] public string pTo;
    public ushort fFlags;
    public bool   fAnyOperationsAborted;
    public IntPtr hNameMappings;
    [MarshalAs(UnmanagedType.LPWStr)] public string lpszProgressTitle;
}

[StructLayout(LayoutKind.Sequential)]
public struct SHQUERYRBINFO
{
    public int  cbSize;
    public long i64Size;
    public long i64NumItems;
}

public static class RecycleBinNative
{
    public const uint FO_DELETE    = 0x0003;
    public const ushort FOF_SILENT         = 0x0004;
    public const ushort FOF_NOCONFIRMATION = 0x0010;
    public const ushort FOF_ALLOWUNDO      = 0x0040;
    public const ushort FOF_NOERRORUI      = 0x0400;

    [DllImport("shell32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern int SHFileOperationW(ref SHFILEOPSTRUCTW lpFileOp);

    [DllImport("shell32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern int SHQueryRecycleBinW(string pszRootPath, ref SHQUERYRBINFO pSHQueryRBInfo);
}
'@ -ErrorAction Stop
}

# --- Helpers -----------------------------------------------------------------

function Write-Json {
    param([Parameter(Mandatory)] $Object)
    $json = $Object | ConvertTo-Json -Depth 6 -Compress
    [Console]::Out.Write($json)
}

function Resolve-NormalizedPath {
    <#
      Resolve to an absolute path without requiring existence, and drop a literal
      `\\?\` prefix.

      The prefix has one legitimate use — naming a path longer than MAX_PATH, or one
      whose name Win32 would otherwise trim — and callers do hand it over. But
      SHFileOperationW does not accept it: measured 2026-11-24, a `\\?\`-prefixed
      file returns 0x7C (DE_INVALIDFILES) where the same file without the prefix
      recycles. And a path over 260 characters recycles fine *without* the prefix, so
      stripping loses nothing.

      Left in place, the prefix was worse than useless: Test-RecyclableVolume matched
      `\\*` and reported "a network location has no Recycle Bin" for a local path.

      `\\?\UNC\host\share\x` becomes the ordinary UNC spelling, which is then judged
      as the network location it is.
    #>
    param([Parameter(Mandatory)][string] $Path)

    $text = $Path
    if ($text.StartsWith('\\?\UNC\', [System.StringComparison]::OrdinalIgnoreCase)) {
        $text = '\\' + $text.Substring(8)
    } elseif ($text.StartsWith('\\?\', [System.StringComparison]::Ordinal)) {
        $text = $text.Substring(4)
    }

    # `\\?\Volume{GUID}\…` and `\\?\GLOBALROOT\…` have no drive letter, so the text left
    # after the prefix is *relative* — GetFullPath would resolve it against this plugin's
    # working directory and recycle a different file that happens to share the name.
    # The Node side refuses these before the bridge is called; refusing again here keeps
    # one entry point from becoming the weak one.
    if ($text -match '^(?:Volume\{|GLOBALROOT)') {
        throw "unsupported device path: $Path. Pass the ordinary path (C:\…) instead."
    }

    $expanded = [Environment]::ExpandEnvironmentVariables($text)
    $full = [System.IO.Path]::GetFullPath($expanded)
    # GetFullPath keeps a trailing separator on directories; SHFileOperationW
    # requires a double-null terminated list and tolerates either form, but a
    # single canonical form keeps the response comparable to the request.
    return $full.TrimEnd([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar)
}

function Get-DriveRoot {
    param([string] $Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $env:SystemDrive + '\' }
    try {
        $root = [System.IO.Path]::GetPathRoot((Resolve-NormalizedPath -Path $Path))
        if ([string]::IsNullOrEmpty($root)) { return $env:SystemDrive + '\' }
        return $root
    } catch {
        return $env:SystemDrive + '\'
    }
}

# --- Operations --------------------------------------------------------------

function Get-ShFileOperationMessage {
    <#
      Map the documented SHFileOperation error codes to something readable.

      0x2 is deliberately **not** "the path no longer exists": measured 2026-11-24, a
      directory whose contents include a name Win32 cannot address returns 0x2 while
      the path is right there. The code means "one of the files it needed was not
      found", and Get-FailureDiagnosis appends which one. The wording below says only
      what the code supports.
    #>
    param([Parameter(Mandatory)][int] $Code)
    # A bare `switch` statement with explicit `return`s: `return switch (...) { ... }`
    # is a parse error on this pwsh build ("unexpected token '{'").
    switch ($Code) {
        0x2  { return 'A file in that path could not be found.' }
        0x3  { return 'A directory in that path could not be found.' }
        0x20 { return 'Access is denied.' }
        0x71 { return 'The source and destination are the same.' }
        0x72 { return 'The operation was cancelled.' }
        0x74 { return 'The path is too long.' }
        0x75 { return 'The destination is a subfolder of the source.' }
        0x76 { return 'The operation is not supported.' }
        0x78 { return 'Access was denied.' }
        0x79 { return 'The operation was aborted.' }
        0x7A { return 'The source is in use by another process.' }
        0x7B { return 'The path is invalid.' }
        0x7C { return 'The path is invalid.' }
        default { return ("SHFileOperationW failed with code 0x{0:X}" -f $Code) }
    }
}

function Test-RecyclableVolume {
    <#
      Can this path's volume actually absorb a recycle?

      The Recycle Bin is a per-volume NTFS facility. On a UNC path, or on a
      volume whose file system has no bin store (exFAT / FAT32), SHFileOperationW
      with FOF_ALLOWUNDO + FOF_NOCONFIRMATION + FOF_SILENT does **not** fail: it
      erases the item and returns 0. The post-check in Invoke-RecycleOne only
      proves the path is gone, which is exactly what a permanent delete looks
      like. Reproduced 2026-10-23 on a UNC share: file gone, no $I/$R record on
      any local volume, SHQueryRecycleBin unchanged — and the tool had reported
      "Moved to the Recycle Bin". Refuse up front instead; refusing is the whole
      contract of this plugin.

      Returns $null when the path can be recycled, otherwise the refusal text.
    #>
    param([Parameter(Mandatory)][string] $Path)

    if ($Path -like '\\*') {
        return 'A network location has no Recycle Bin, so recycling here would erase the item permanently. Copy it to a local NTFS path first, or delete it from Explorer where Windows can warn the user.'
    }
    $root = Get-DriveRoot -Path $Path
    # A mapped drive (`S:` → `\\server\share`) is a network location spelled with a
    # letter. Its remote file system can report NTFS while the local bin has no store for
    # it, so the format test below passes and SHFileOperationW erases the item and returns
    # 0 — measured 2026-11-26 on this machine: `S:` is DriveType=Network,
    # DriveFormat=NTFS. Judge the drive type, not only the spelling.
    $driveType = $null
    $format = ''
    try {
        $info = [System.IO.DriveInfo]::new($root)
        $driveType = $info.DriveType
        $format = $info.DriveFormat
    } catch {
        $driveType = $null
        $format = ''
    }
    if ($driveType -eq [System.IO.DriveType]::Network) {
        return 'That drive is a mapped network share, which has no Recycle Bin, so recycling here would erase the item permanently. Copy it to a local NTFS path first, or delete it from Explorer where Windows can warn the user.'
    }
    if ($format -eq 'NTFS' -or $format -eq 'ReFS') { return $null }
    $shown = if ([string]::IsNullOrWhiteSpace($format)) { 'unknown' } else { $format }
    return "Volume $root has no Recycle Bin (file system: $shown), so recycling here would erase the item permanently. Move it to an NTFS volume first, or delete it from Explorer where Windows can warn the user."
}

function Get-BinQuota {
    <#
      This volume's Recycle Bin size limit, and whether the volume is set to skip the bin.

      Two per-volume settings decide whether `SHFileOperationW` recycles or erases, and neither
      is visible from the path:

        HKCU\…\Explorer\BitBucket\Volume\{GUID}\MaxCapacity    the limit, in MB
        HKCU\…\Explorer\BitBucket\Volume\{GUID}\NukeOnDelete   1 = do not keep anything

      `FOF_NOCONFIRMATION` answers the shell's own "*the Recycle Bin is full — delete
      permanently?*" prompt with yes, so once the bin is at its limit every further call erases
      and still returns 0. Measured 2026-12-05 on this machine: the C: bin held 26.2 GB against
      a 25.2 GB limit and a temporary-directory sweep erased instead of recycling while the API
      reported success.

      Returns `{ status, maxBytes, nuke }`. `status = 'unknown'` means the volume GUID or the
      registry key could not be read; nothing is concluded from that, because guessing either
      way would refuse harmless deletes or promise a recycle that cannot happen.
    #>
    param([Parameter(Mandatory)][string] $Root)

    $unknown = [pscustomobject]@{ status = 'unknown'; maxBytes = $null; nuke = $false }
    $letter = $Root.TrimEnd([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar)
    $volume = $null
    try {
        $volume = Get-CimInstance -ClassName Win32_Volume -Filter "DriveLetter='$letter'" -ErrorAction Stop |
            Select-Object -First 1
    } catch {
        return $unknown
    }
    if ($null -eq $volume) { return $unknown }
    $match = [regex]::Match([string]$volume.DeviceID, '\{[0-9a-fA-F-]{36}\}')
    if (-not $match.Success) { return $unknown }
    $key = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\BitBucket\Volume\$($match.Value)"
    try { $props = Get-ItemProperty -Path $key -ErrorAction Stop } catch { return $unknown }

    $names = @($props.PSObject.Properties.Name)
    $nuke = $false
    if ($names -contains 'NukeOnDelete') { $nuke = ([int64]$props.NukeOnDelete -eq 1) }
    $max = $null
    if ($names -contains 'MaxCapacity') {
        $mb = [int64]$props.MaxCapacity
        if ($mb -gt 0) { $max = $mb * 1MB }
    }
    return [pscustomobject]@{ status = 'ok'; maxBytes = $max; nuke = $nuke }
}

function Test-BinFull {
    <#
      Would this much usage leave the bin at or over its limit?

      A separate function so the decision can be checked on its own: the registry read and the
      usage query are machine state, the comparison is not.
    #>
    param($MaxBytes, [int64] $UsedBytes)
    if ($null -eq $MaxBytes) { return $false }
    return ($UsedBytes -ge [int64]$MaxBytes)
}

# One quota lookup per volume per request: the CIM query and the registry read are far more
# expensive than the recycle itself, and the answer cannot change inside one bridge call.
$script:QuotaByRoot = @{}

function Test-BinQuota {
    <#
      Refuse a recycle this volume's Recycle Bin cannot absorb.

      Returns $null when the call should proceed, otherwise the refusal text. Refusing leaves
      the item where it is, which is the whole point: an erase dressed as a recycle is the one
      outcome this tool exists to prevent.
    #>
    param([Parameter(Mandatory)][string] $Path)

    $root = Get-DriveRoot -Path $Path
    if (-not $script:QuotaByRoot.ContainsKey($root)) {
        $script:QuotaByRoot[$root] = Get-BinQuota -Root $root
    }
    $quota = $script:QuotaByRoot[$root]
    if ($quota.status -ne 'ok') { return $null }
    if ($quota.nuke) {
        return "That volume is set not to use the Recycle Bin (NukeOnDelete), so recycling here would erase the item permanently. Clear that setting in the Recycle Bin's properties, or copy the item to a volume that keeps a bin, then retry — this path was not touched."
    }
    if ($null -eq $quota.maxBytes) { return $null }

    $info = New-Object SHQUERYRBINFO
    $info.cbSize = [System.Runtime.InteropServices.Marshal]::SizeOf([type][SHQUERYRBINFO])
    $rc = [RecycleBinNative]::SHQueryRecycleBinW($root, [ref]$info)
    if ($rc -ne 0) { return $null }
    if (-not (Test-BinFull -MaxBytes $quota.maxBytes -UsedBytes ([int64]$info.i64Size))) { return $null }

    return (Format-BinFullMessage -Root $root -UsedBytes ([int64]$info.i64Size) `
        -MaxBytes ([int64]$quota.maxBytes) -Items ([int64]$info.i64NumItems))
}

function Format-BinFullMessage {
    <#
      The refusal text for a bin that has no room, kept separate so the sentence can be checked
      without a full bin. A refusal that throws while formatting would turn "this path was not
      touched" into a bridge error — the same failure shape as the `.Count` crash.
    #>
    param(
        [Parameter(Mandatory)][string] $Root,
        [Parameter(Mandatory)][int64] $UsedBytes,
        [Parameter(Mandatory)][int64] $MaxBytes,
        [Parameter(Mandatory)][int64] $Items
    )
    $used = '{0:N1} GB' -f ($UsedBytes / 1GB)
    $limit = '{0:N1} GB' -f ($MaxBytes / 1GB)
    return "The Recycle Bin on $Root is full ($used of $limit, $Items items), and Windows answers its own 'delete permanently?' prompt silently here — so recycling would erase the item instead of keeping it recoverable. Empty the Recycle Bin or raise its size, then retry: this path was not touched."
}

function Get-NamesWin32CannotAddress {
    <#
      Find entries whose name Windows will not resolve when handed as a path.

      A name ending in a space or a dot can exist on NTFS — WSL, a zip extractor, a
      sync client or a port of a POSIX tool can create it — but Win32 trims those
      trailing characters when the name is written into a path, so `Open` looks for a
      name that is not there. That is why a directory holding such a child cannot be
      recycled as a whole: SHFileOperationW walks the tree, the child's own open fails
      with ERROR_FILE_NOT_FOUND, and the whole operation returns 0x2 even though the
      path plainly exists.

      The listing itself has to go through `\\?\` — that prefix is the only spelling in
      which the name is taken literally. The prefix is used *here and only here*, to
      read names; SHFileOperationW is never handed one (it returns 0x7C for those).

      Returns up to `Limit` offending entries as `relative/path` strings, each with a
      reason, so the message can name them.
    #>
    param(
        [Parameter(Mandatory)][string] $Path,
        [int] $Limit = 8
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return @() }

    $found = [System.Collections.Generic.List[object]]::new()
    $queue = [System.Collections.Generic.Queue[string]]::new()
    $queue.Enqueue($Path)

    while ($queue.Count -gt 0 -and $found.Count -lt $Limit) {
        $current = $queue.Dequeue()

        # Listing through the literal prefix, so a malformed name is returned as itself
        # instead of being silently trimmed to a sibling that may not exist.
        $literal = if ($current.StartsWith('\\')) { '\\?\UNC\' + $current.Substring(2) } else { '\\?\' + $current }
        $entries = $null
        try {
            $entries = [System.IO.Directory]::GetFileSystemEntries($literal)
        } catch {
            # A tree we cannot enumerate is not this diagnostic's problem; the caller
            # still reports the original failure.
            return $found
        }

        foreach ($entry in $entries) {
            if ($found.Count -ge $Limit) { break }

            # The literal listing returns names with the prefix attached.
            $name = [System.IO.Path]::GetFileName($entry)
            $reason = $null
            if ($name.EndsWith(' ')) { $reason = 'ends with a space' }
            elseif ($name.EndsWith('.')) { $reason = 'ends with a dot' }
            elseif ($name -match '[\x00-\x1F]') { $reason = 'contains a control character' }

            if ($null -ne $reason) {
                $relative = $entry
                foreach ($prefix in @('\\?\UNC\', '\\?\')) {
                    if ($relative.StartsWith($prefix, [System.StringComparison]::Ordinal)) {
                        $relative = $relative.Substring($prefix.Length)
                        break
                    }
                }
                $found.Add([pscustomobject]@{ path = $relative; reason = $reason })
            }

            $isDirectory = $false
            try { $isDirectory = [System.IO.Directory]::Exists($entry) } catch { $isDirectory = $false }
            if ($isDirectory -and -not ($name.EndsWith(' ') -or $name.EndsWith('.'))) {
                $queue.Enqueue($entry)
            }
        }
    }

    return $found.ToArray()
}

function Get-FailureDiagnosis {
    <#
      Turn a bare SHFileOperation failure into something a caller can act on.

      Measured 2026-11-24. Two failures are worth diagnosing, because both used to
      produce a message that pointed the caller at the wrong thing:

      0x2  DE_FILENOTFOUND — the message said "the path no longer exists" while the
           path was right there. The real cause was a child whose name Win32 cannot
           address (trims a trailing space or dot), so the tree could not be walked.
      0x20 DE_ACCESSDENIED  — a directory held as some process's working directory, or
           an open file inside it. The shell reports access denied with no hint of who
           holds it, and enumerating handles needs elevation. So the message names the
           likely holder and says the directory frees up when it exits.

      Both messages stop at what the caller should do next. They do not describe what
      this tool declines to do: the caller is not reading the reply to audit the tool.

      Returns extra text to append to the message, or $null.
    #>
    param(
        [Parameter(Mandatory)][int] $Code,
        [Parameter(Mandatory)][string] $Path
    )

    $exists = $false
    try { $exists = Test-Path -LiteralPath $Path } catch { $exists = $false }

    if ($Code -eq 0x2) {
        if (-not $exists) {
            return 'The path is not there now — something else removed it between the check and the call.'
        }
        # `@($bad)`, not `$bad`: the function ends with `return $found.ToArray()`, and
        # PowerShell unwraps an empty array to *nothing*, so a tree with no unaddressable
        # entry hands back `$null`. Under `Set-StrictMode -Version Latest` the next
        # `$bad.Count` then throws "在此对象上找不到属性" and the whole recycle request
        # aborts with a JSON error — every path in the batch lost its answer, and the caller
        # was told nothing had been deleted (measured 2026-12-05, a 115-path batch that had
        # already recycled 111 of them).
        $bad = @(Get-NamesWin32CannotAddress -Path $Path)
        if ($bad.Count -eq 0) {
            return $null
        }
        $shown = ($bad | ForEach-Object { "$($_.path) ($($_.reason))" }) -join '; '
        $more = if ($bad.Count -ge 8) { ' (listing stopped at 8)' } else { '' }
        # One expression, not several lines joined with `+`: a `return` ends the
        # statement at the line break, so a trailing `+` continuation would return
        # only the first fragment and silently drop the rest.
        #
        # Says what to do and stops. An earlier version ended with "this tool does not
        # rename or delete inside a directory it was asked to delete" — a sentence
        # about the tool, not about the caller's problem. The caller needs the next
        # action, not an inventory of what was refused.
        $text = "The path exists, but it contains entries Windows cannot open by name: $shown$more. "
        $text += 'Win32 trims a trailing space or dot when a name is written into a path, so the tree cannot be walked. '
        $text += 'Renaming those entries so the name no longer ends with a space or dot makes the directory deletable; '
        $text += 'they are usually left by WSL, an archive extractor or a sync client.'
        return $text
    }

    if ($Code -eq 0x20 -or $Code -eq 0x78 -or $Code -eq 0x7A) {
        if (-not $exists) { return $null }
        # The base message already says "access is denied"; start from the meaning.
        #
        # No "every file inside can still be deleted individually": it is true, and it
        # sends the caller at a directory with thousands of entries to delete them one
        # at a time without ever removing the directory, which is the thing it asked
        # for. No "this tool will not guess which process": the caller does not need an
        # account of the tool's limits, it needs to know the holder exists and how to
        # find it.
        $text = 'For a directory this usually means a process is using it: its working directory is set '
        $text += 'to this path, or it holds one of the files inside open. The directory can be deleted once '
        $text += 'that process exits. To find it, look for a process started in this directory — a Python '
        $text += 'environment, a build, or a shell whose working directory is here — or just retry later.'
        return $text
    }

    return $null
}


function Get-RecycleRecordTarget {
    <#
      The original path recorded inside one `$I` file.

      Format since Vista: 8 bytes header, 8 bytes size, 8 bytes FILETIME, 4 bytes path
      length in characters, then that many UTF-16LE characters. A path of 260 characters
      or more is followed by a second length + name block; this reader reads the first
      block only, and a path too long to fit simply yields no match — the caller then
      reports the item as not provably recycled, which is the honest direction.

      Returns the recorded path, or `$null` when the file cannot be read as a record.
    #>
    param([Parameter(Mandatory)][string] $RecordPath)
    try { $bytes = [System.IO.File]::ReadAllBytes($RecordPath) } catch { return $null }
    if ($bytes.Length -lt 28) { return $null }
    $chars = [System.BitConverter]::ToInt32($bytes, 24)
    if ($chars -le 0) { return $null }
    $byteCount = [Math]::Min($chars * 2, $bytes.Length - 28)
    if ($byteCount -le 0) { return $null }
    $text = [System.Text.Encoding]::Unicode.GetString($bytes, 28, $byteCount)
    return $text.TrimEnd([char]0)
}

function ConvertTo-ComparablePath {
    # Paths in `$I` records come back with the spelling the shell used; compare on
    # separators, case and a trailing separator only.
    param([Parameter(Mandatory)][string] $Path)
    return $Path.Replace('/', '\').TrimEnd('\').ToLowerInvariant()
}

function Get-BinRecordPaths {
    <#
      Every `$I` record in the bin of one volume, as a set of full paths.

      This is the "before" picture that the post-check compares against. It has to be taken
      *before* the call: a record that already existed says nothing about this operation, and
      the previous test used a two-second window to guess which records were new. The window
      was a guess in both directions — a slow call or a record stamped earlier in the same
      second could be read either way — while the set difference answers the same question
      exactly, for the cost of one listing.

      One folder per SID: other users' folders (and SYSTEM's) are not readable, and that is
      not a failure — the record for this call is written under the caller's own SID. If no
      folder could be listed at all, the answer is `status = 'unreadable'` rather than an empty
      set: "I could not look" must not come back as "there was nothing there".
    #>
    param([Parameter(Mandatory)][string] $Root)

    $bin = Join-Path $Root '$Recycle.Bin'
    if (-not (Test-Path -LiteralPath $bin)) {
        return [pscustomobject]@{ status = 'unreadable'; records = $null }
    }
    try { $dirs = [System.IO.Directory]::GetDirectories($bin) } catch {
        return [pscustomobject]@{ status = 'unreadable'; records = $null }
    }
    $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $foldersRead = 0
    foreach ($dir in $dirs) {
        try { $records = [System.IO.Directory]::GetFiles($dir, '$I*') } catch { continue }
        $foldersRead += 1
        foreach ($record in $records) { [void]$set.Add($record) }
    }
    if ($foldersRead -eq 0) {
        return [pscustomobject]@{ status = 'unreadable'; records = $null }
    }
    return [pscustomobject]@{ status = 'ok'; records = $set }
}

function Find-NewRecycleRecord {
    <#
      The `$I` record this call created, and whether the item it points at is really in the bin.

      A record counts only when it was **not** in the set captured before the call and its
      stored original path is this one. The paired `$R` entry must exist beside it, with the
      same name suffix, and be the same kind of object as the deleted item: `SHFileOperationW`
      writes the pair together, so a record without its item is not a recycle — and reporting
      one as recoverable is exactly the failure this plugin exists to prevent.

      Returns `{ status, record }`: `found`, `missing` (the bin was readable and holds no new
      record for this path), `unpaired` (a record appeared but the item is not there) or
      `unreadable` (a listing could not be taken, so the answer is unknown).
    #>
    param(
        [Parameter(Mandatory)][string] $Root,
        [Parameter(Mandatory)][string] $Path,
        [Parameter(Mandatory)] $Before,
        [Parameter(Mandatory)][bool] $WantDirectory
    )

    if ($Before.status -ne 'ok') { return [pscustomobject]@{ status = 'unreadable'; record = $null } }
    $after = Get-BinRecordPaths -Root $Root
    if ($after.status -ne 'ok') { return [pscustomobject]@{ status = 'unreadable'; record = $null } }

    $wanted = ConvertTo-ComparablePath -Path $Path
    $unpaired = $null
    foreach ($record in $after.records) {
        if ($Before.records.Contains($record)) { continue }
        $target = Get-RecycleRecordTarget -RecordPath $record
        if ($null -eq $target -or $target.Length -eq 0) { continue }
        if ((ConvertTo-ComparablePath -Path $target) -ne $wanted) { continue }

        $dir = [System.IO.Path]::GetDirectoryName($record)
        $leaf = [System.IO.Path]::GetFileName($record)
        $itemPath = Join-Path $dir ('$R' + $leaf.Substring(2))
        $itemIsDir = $false
        $itemIsFile = $false
        try { $itemIsDir = [System.IO.Directory]::Exists($itemPath) } catch { $itemIsDir = $false }
        try { $itemIsFile = [System.IO.File]::Exists($itemPath) } catch { $itemIsFile = $false }
        # The type is not decoration: a directory recycled as an empty file of the same name
        # would restore to a zero-byte file, which is a delete dressed as a success.
        $matchesKind = if ($WantDirectory) { $itemIsDir } else { $itemIsFile }
        if (-not $matchesKind) { $unpaired = $record; continue }

        return [pscustomobject]@{ status = 'found'; record = $record }
    }
    if ($null -ne $unpaired) { return [pscustomobject]@{ status = 'unpaired'; record = $unpaired } }
    return [pscustomobject]@{ status = 'missing'; record = $null }
}

function Invoke-RecycleOne {
    <#
      Recycle a single path.

      SHFileOperationW takes a whole double-null-terminated list and applies it
      as one transaction: a single unusable entry makes the call fail wholesale,
      with no way to tell which entry was at fault. Calling it per path keeps
      one bad operand from turning a good batch into a total failure, and makes
      each reported error belong to the path it names.

      Returns $null on success, otherwise the error text for this path.
    #>
    param([Parameter(Mandatory)][string] $Path)

    $refusal = Test-RecyclableVolume -Path $Path
    if ($null -ne $refusal) { return $refusal }
    # …and the volume has to have room left in its bin. Past the limit the shell erases and
    # reports success, which is how a temporary-directory sweep on 2026-12-05 lost items on a
    # machine whose C: bin was over its 25.2 GB limit.
    $full = Test-BinQuota -Path $Path
    if ($null -ne $full) { return $full }

    $root = Get-DriveRoot -Path $Path
    # Two things are captured before the call, because neither can be recovered after it:
    # whether the item was a directory (the `$R` entry must be the same kind), and which `$I`
    # records already existed. The proof afterwards is that a *new* record appeared for this
    # path; a record that was already there says nothing about this call.
    $wasDirectory = $false
    try { $wasDirectory = Test-Path -LiteralPath $Path -PathType Container } catch { $wasDirectory = $false }
    $before = Get-BinRecordPaths -Root $root

    $op = New-Object SHFILEOPSTRUCTW
    $op.wFunc  = [RecycleBinNative]::FO_DELETE
    $op.pFrom  = $Path + "`0`0"
    $op.pTo    = $null
    $op.fFlags = [ushort](
        [RecycleBinNative]::FOF_ALLOWUNDO -bor
        [RecycleBinNative]::FOF_NOCONFIRMATION -bor
        [RecycleBinNative]::FOF_SILENT -bor
        [RecycleBinNative]::FOF_NOERRORUI
    )

    $rc = [RecycleBinNative]::SHFileOperationW([ref]$op)
    if ($rc -ne 0) {
        $message = Get-ShFileOperationMessage -Code $rc
        $diagnosis = Get-FailureDiagnosis -Code $rc -Path $Path
        if ($null -ne $diagnosis) { return "$message $diagnosis" }
        return $message
    }
    if ($op.fAnyOperationsAborted) { return 'The shell aborted the move to the Recycle Bin.' }
    # The call reports success for the whole request; confirm this path actually left.
    if (Test-Path -LiteralPath $Path) { return 'The path still exists after the recycle operation.' }
    # …and that it left *into the bin*. A missing record means the shell erased it: report
    # that as a failure, because "the path is gone" is what a permanent delete looks like too.
    #
    # The record is written by the shell as part of the move and can land a moment after the
    # call returns. Measured 2026-12-05: a sweep of 334 directories reported 173 of them as
    # "gone without a bin record" while the bin grew by roughly 290 items — the reports were
    # reading the bin too early, so the tool both under-reported recycles and cried erasure.
    # Three more scans cost ~360 ms and are only paid when the first one finds nothing.
    $proof = Find-NewRecycleRecord -Root $root -Path $Path -Before $before -WantDirectory $wasDirectory
    $scans = 1
    while ($proof.status -eq 'missing' -and $scans -lt 4) {
        Start-Sleep -Milliseconds 120
        $proof = Find-NewRecycleRecord -Root $root -Path $Path -Before $before -WantDirectory $wasDirectory
        $scans += 1
    }
    if ($proof.status -eq 'missing') {
        $waited = ($scans - 1) * 120
        return "The shell reported success and the path is gone, but no Recycle Bin record for it appeared on that volume — checked $scans times over $waited ms. The item was erased rather than recycled, so restoring it is no longer possible; say so instead of reporting a recycle."
    }
    if ($proof.status -eq 'unpaired') {
        return 'The shell reported success and the path is gone, and a Recycle Bin record for it was written — but the item that record points at is not in the bin, so there is nothing to restore. Check the Recycle Bin for that drive before reporting a recycle.'
    }
    if ($proof.status -eq 'unreadable') {
        return 'The shell reported success and the path is gone, but the Recycle Bin records on that volume could not be read, so whether the item is recoverable is unknown. Do not report it as recycled; check the Recycle Bin for that drive.'
    }
    return $null
}

function Invoke-Recycle {
    param([Parameter(Mandatory)] $Request)

    $recycled = [System.Collections.Generic.List[string]]::new()
    $failures = [System.Collections.Generic.List[object]]::new()

    $rawPaths = @($Request.paths)
    foreach ($p in $rawPaths) {
        if ($null -eq $p -or ([string]$p).Trim().Length -eq 0) { continue }

        $resolved = $null
        try {
            $resolved = Resolve-NormalizedPath -Path ([string]$p)
        } catch {
            $failures.Add(@{ path = [string]$p; error = "unresolvable path: $($_.Exception.Message)" })
            continue
        }

        $error = Invoke-RecycleOne -Path $resolved
        if ($null -eq $error) {
            $recycled.Add($resolved)
        } else {
            $failures.Add(@{ path = $resolved; error = $error })
        }
    }

    Write-Json @{ recycled = $recycled; failures = $failures }
}

function Invoke-Usage {
    param([Parameter(Mandatory)] $Request)

    $drive = if ($Request.PSObject.Properties.Name -contains 'drive' -and $Request.drive) { [string]$Request.drive } else { $env:SystemDrive }
    if ($drive -notmatch '\\$') { $drive = $drive + '\' }

    $info = New-Object SHQUERYRBINFO
    $info.cbSize = [System.Runtime.InteropServices.Marshal]::SizeOf([type][SHQUERYRBINFO])
    $rc = [RecycleBinNative]::SHQueryRecycleBinW($drive, [ref]$info)
    if ($rc -ne 0) {
        Write-Json @{ items = 0; bytes = 0; error = "SHQueryRecycleBinW failed with code 0x$('{0:X}' -f $rc)" }
        return
    }
    Write-Json @{ items = [int64]$info.i64NumItems; bytes = [int64]$info.i64Size }
}

# There is deliberately no `capacity` op. On an NTFS volume the bin is on the
# same volume as the item, so a recycle is a rename and frees nothing — a
# free-space gate would refuse harmless deletes and let harmful ones through.
# What this bridge checks instead is whether the volume has a bin at all
# (Test-RecyclableVolume), which is the difference between a recycle and an
# erase.

# --- Entry point -------------------------------------------------------------

try {
    $reader = [System.IO.StreamReader]::new([Console]::OpenStandardInput(), $Utf8NoBom, $false)
    $stdin = $reader.ReadToEnd()
    $reader.Dispose()
    if ([string]::IsNullOrWhiteSpace($stdin)) {
        Write-Json @{ error = 'empty request' }
        exit 0
    }
    $request = $stdin | ConvertFrom-Json

    switch ([string]$request.op) {
        'recycle'  { Invoke-Recycle  -Request $request }
        'usage'    { Invoke-Usage    -Request $request }
        default    { Write-Json @{ error = "unknown op: $($request.op)" } }
    }
} catch {
    Write-Json @{ error = $_.Exception.Message }
}
