param(
    [string]$Reference7Zip = (Join-Path $PSScriptRoot '../target/archive-lab-reference/x64/7za.exe')
)

$ErrorActionPreference = 'Stop'
$Reference7Zip = (Resolve-Path -LiteralPath $Reference7Zip).Path
$rust = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot 'target/release/archive-lab.exe')).Path
$root = New-Item -ItemType Directory -Path (Join-Path $PSScriptRoot "target/check-$([guid]::NewGuid().ToString('N'))")
$inputDir = New-Item -ItemType Directory -Path (Join-Path $root.FullName 'input')
$nested = New-Item -ItemType Directory -Path (Join-Path $inputDir.FullName 'nested')
$unicodeName = 'caf' + [char]0x00E9 + '.txt'
$paths = 'notes.txt', "nested/$unicodeName", 'nested/empty.txt', 'nested/bytes.bin'
Set-Content -LiteralPath (Join-Path $inputDir.FullName $paths[0]) -Value ('Archive lab sample text. ' * 2048) -Encoding utf8NoBOM
Set-Content -LiteralPath (Join-Path $nested.FullName $unicodeName) -Value 'Unicode file name' -Encoding utf8NoBOM
[IO.File]::WriteAllBytes((Join-Path $nested.FullName 'empty.txt'), [byte[]]@())
[IO.File]::WriteAllBytes((Join-Path $nested.FullName 'bytes.bin'), [byte[]]((0..255) * 16))

$cases = @(
    @{ Name = 'zip-copy'; Format = 'zip'; Method = 'Copy'; Codec = 'Stored'; Options = @('-mcu=on') }
    @{ Name = 'zip-deflate'; Format = 'zip'; Method = 'Deflate'; Codec = 'Deflated'; Options = @('-mcu=on') }
    @{ Name = '7z-copy'; Format = '7z'; Method = 'Copy'; Codec = 'COPY'; Options = @('-ms=off') }
    @{ Name = '7z-lzma'; Format = '7z'; Method = 'LZMA'; Codec = 'LZMA'; Options = @('-ms=off') }
    @{ Name = '7z-lzma2'; Format = '7z'; Method = 'LZMA2'; Codec = 'LZMA2'; Options = @('-ms=off') }
    @{ Name = '7z-solid'; Format = '7z'; Method = 'LZMA2'; Codec = 'LZMA2'; Options = @('-ms=on'); Solid = $true }
)

function Invoke-Checked($executable, $arguments) {
    & $executable @arguments
    if ($LASTEXITCODE -ne 0) { throw "$(Split-Path -Leaf $executable) exited with $LASTEXITCODE" }
}

$previousEncoding = [Console]::OutputEncoding
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
try {
    foreach ($case in $cases) {
        $archive = Join-Path $root.FullName "$($case.Name).$($case.Format)"
        Push-Location $inputDir.FullName
        try {
            $createArgs = @('a', "-t$($case.Format)", "-m0=$($case.Method)") + $case.Options + @($archive, 'notes.txt', 'nested')
            Invoke-Checked $Reference7Zip $createArgs | Out-Null
        } finally {
            Pop-Location
        }

        $referenceDir = New-Item -ItemType Directory -Path (Join-Path $root.FullName "$($case.Name)-reference")
        $rustDir = New-Item -ItemType Directory -Path (Join-Path $root.FullName "$($case.Name)-rust")
        Invoke-Checked $Reference7Zip @('x', "-o$($referenceDir.FullName)", $archive) | Out-Null
        $referenceRows = [Collections.Generic.Dictionary[string,long]]::new([StringComparer]::Ordinal)
        $technical = (Invoke-Checked $Reference7Zip @('l', '-slt', '-sccUTF-8', $archive)) -join "`n"
        if ($case.Format -eq '7z') {
            $solidFlag = if ($case.Solid) { '+' } else { '-' }
            if ($technical -notmatch "(?m)^Solid = $([regex]::Escape($solidFlag))$") {
                throw "Unexpected solid setting for $($case.Name)"
            }
        }
        $entryBlocks = ($technical -split '(?m)^----------$', 2)[1] -split '\n\n'
        foreach ($block in $entryBlocks) {
            if ($block -match '(?m)^Path = (.+)$') {
                $name = $Matches[1].Replace('\', '/').TrimEnd('/')
                if ($block -match '(?m)^Size = (\d+)$') { $referenceRows.Add($name, [long]$Matches[1]) }
            }
        }

        $rustRows = [Collections.Generic.Dictionary[string,long]]::new([StringComparer]::Ordinal)
        foreach ($line in (Invoke-Checked $rust @('list', $archive))) {
            $size, $codec, $quotedName = $line -split "`t", 3
            $name = (ConvertFrom-Json -InputObject $quotedName).Replace('\', '/').TrimEnd('/')
            $rustRows.Add($name, [long]$size)
            if ($name -eq 'notes.txt' -and $codec -cne $case.Codec) {
                throw "Expected $($case.Codec) for $name but got $codec"
            }
        }
        if ($rustRows.Count -lt $paths.Count -or $rustRows.Count -ne $referenceRows.Count) { throw "Listing count mismatch for $($case.Name)" }
        foreach ($name in $referenceRows.Keys) {
            if (!$rustRows.ContainsKey($name) -or $rustRows[$name] -ne $referenceRows[$name]) { throw "Listing mismatch for $name" }
        }

        foreach ($path in $paths) {
            $output = Join-Path $rustDir.FullName $path
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $output))
            Invoke-Checked $rust @('extract', $archive, $path, $output)
            $referenceBytes = [IO.File]::ReadAllBytes((Join-Path $referenceDir.FullName $path))
            $rustBytes = [IO.File]::ReadAllBytes($output)
            if (![Linq.Enumerable]::SequenceEqual[byte]($referenceBytes, $rustBytes)) { throw "Extracted bytes differ for $path" }
        }

        $existingOutput = Join-Path $rustDir.FullName 'notes.txt'
        $before = (Get-FileHash -LiteralPath $existingOutput).Hash
        & $rust extract $archive $paths[1] $existingOutput 2>$null
        if ($LASTEXITCODE -ne 1 -or (Get-FileHash -LiteralPath $existingOutput).Hash -ne $before) {
            throw 'Existing file was not protected'
        }
        $missingOutput = Join-Path $rustDir.FullName 'missing.txt'
        & $rust extract $archive 'missing.txt' $missingOutput 2>$null
        if ($LASTEXITCODE -ne 1 -or (Test-Path -LiteralPath $missingOutput)) { throw 'Missing entry was not rejected cleanly' }
        Write-Output "$($case.Name): listings match and all $($paths.Count) files match byte for byte."
    }

    $truncated = Join-Path $root.FullName 'truncated.zip'
    [IO.File]::WriteAllBytes($truncated, [byte[]](0x50, 0x4B, 0x03, 0x04))
    & $rust list $truncated 2>$null
    if ($LASTEXITCODE -ne 1) { throw 'Truncated ZIP was not rejected' }

    $truncated7z = Join-Path $root.FullName 'truncated.7z'
    $copyArchive = [IO.File]::ReadAllBytes((Join-Path $root.FullName '7z-copy.7z'))
    [IO.File]::WriteAllBytes($truncated7z, [byte[]]($copyArchive[0..7]))
    & $rust list $truncated7z 2>$null
    if ($LASTEXITCODE -ne 1) { throw 'Truncated 7z was not rejected' }

    $corrupted = Join-Path $root.FullName 'corrupted.7z'
    $changedByte = [Text.Encoding]::Latin1.GetString($copyArchive).IndexOf('Archive lab sample text.', [StringComparison]::Ordinal)
    if ($changedByte -lt 0) { throw 'Could not locate the stored fixture bytes' }
    $copyArchive[$changedByte] = $copyArchive[$changedByte] -bxor 1
    [IO.File]::WriteAllBytes($corrupted, $copyArchive)
    $badOutput = Join-Path $root.FullName 'corrupted-output.txt'
    & $rust extract $corrupted 'notes.txt' $badOutput 2>$null
    if ($LASTEXITCODE -ne 1 -or (Test-Path -LiteralPath $badOutput)) { throw 'Bad 7z CRC was not rejected cleanly' }

    Write-Output 'Overwrite, missing-entry, truncation, and CRC checks passed.'
    Write-Output "Fixtures and extracted files: $($root.FullName)"
} finally {
    [Console]::OutputEncoding = $previousEncoding
}
