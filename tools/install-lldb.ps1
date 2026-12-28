# Install the Windows x64 LLDB adapter or optional Clang layout and LLVM disassembly readers in this checkout only.
# SHA-256 from https://github.com/llvm/llvm-project/releases/tag/llvmorg-22.1.8
# The clang+llvm SDK archive omits LLDB. Read the NSIS package as an
# archive with 7-Zip. Never launch the installer or register anything.
[CmdletBinding()]
param(
    [string]$SevenZip,
    [switch]$ClassLayout,
    [switch]$Disassembly,
    [switch]$VerifyOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot ".."))
if ($Disassembly -and $ClassLayout) { throw "Select one optional LLVM component per invocation." }
$dest = if ($Disassembly) { Join-Path $root "tools\lsp\llvm-disasm" } elseif ($ClassLayout) { Join-Path $root "tools\lsp\clang-layout" } else { Join-Path $root "tools\lldb" }
$cache = Join-Path $root ".zig-cache\lldb-downloads"
$version = "22.1.8"
$digest = "16e5709785fef73c854646241c4a92c5cd574318d1b33c63330dd7721903e55c"

function Assert-ZideDebuggerPath([string]$Path) {
    $full = [IO.Path]::GetFullPath($Path)
    if (!$full.StartsWith("$root\", [StringComparison]::OrdinalIgnoreCase)) { throw "Path outside checkout: $full" }
    while ($full -ne $root) {
        if ((Test-Path -LiteralPath $full) -and
            ((Get-Item -LiteralPath $full -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Refusing a linked installation path: $full"
        }
        $full = [IO.Path]::GetDirectoryName($full)
    }
}

function Confirm-ZideDebuggerFile([string]$Path, [string]$Digest) {
    Assert-ZideDebuggerPath $Path
    if ((Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash -ne $Digest) {
        throw "SHA-256 mismatch, file left untouched: $Path"
    }
    Write-Host "SHA-256 OK  $Path"
}

function Get-ZideDebuggerArchive([string]$Url, [string]$Digest) {
    $file = Join-Path $cache ([IO.Path]::GetFileName($Url))
    Assert-ZideDebuggerPath $file
    if (Test-Path -LiteralPath $file -PathType Leaf) {
        Confirm-ZideDebuggerFile $file $Digest
        return $file
    }
    $part = "$file.partial"
    Assert-ZideDebuggerPath $part
    $complete = $false
    if (Test-Path -LiteralPath $part -PathType Leaf) {
        # An interrupted transfer may already contain a complete archive.
        $probe = [IO.File]::Open($part, "Open", "Read", "None")
        $probe.Dispose()
        $complete = (Get-FileHash -Algorithm SHA256 -LiteralPath $part).Hash -eq $Digest
    }
    if (!$complete) {
        Write-Host "Downloading $Url"
        & curl.exe --fail --location --proto '=https' --proto-redir '=https' --retry 4 --connect-timeout 30 --max-time 14400 --continue-at - --output $part $Url
        if ($LASTEXITCODE -ne 0) { throw "Download interrupted. Run the installer again to resume $part" }
    }
    Confirm-ZideDebuggerFile $part $Digest
    Assert-ZideDebuggerPath $file
    Move-Item -LiteralPath $part -Destination $file
    return $file
}

function Expand-ZideDebugger([string]$Archive, [string]$Stage) {
    $extractor = $SevenZip
    if (!$extractor) {
        $default = Join-Path $env:ProgramFiles "7-Zip\7z.exe"
        if (Test-Path -LiteralPath $default -PathType Leaf) {
            $extractor = $default
        } else {
            $cmd = Get-Command 7z.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($cmd) { $extractor = $cmd.Source }
        }
    }
    if (!$extractor -or ![IO.Path]::IsPathRooted($extractor) -or !(Test-Path -LiteralPath $extractor -PathType Leaf)) {
        throw "7-Zip is required to extract LLDB without a system install. Use -SevenZip <absolute path to 7z.exe>."
    }
    if ($Disassembly) {
        Write-Host "Extracting  LLVM static disassembler from $Archive"
        & $extractor x -bd -y "-o$Stage" $Archive "bin\LLVM-C.dll" "bin\llvm-readobj.exe" "LICENSE.TXT"
        if ($LASTEXITCODE -ne 0) { throw "Disassembler extraction failed: $Stage" }
        return
    }
    if ($ClassLayout) {
        Write-Host "Extracting  Clang record layout support from $Archive"
        & $extractor x -bd -y "-o$Stage" $Archive "bin\libclang.dll" "lib\clang\22\include\*" "LICENSE.TXT"
        if ($LASTEXITCODE -ne 0) { throw "Clang extraction failed: $Stage" }
        return
    }
    Write-Host "Extracting  LLDB from $Archive"
    $selected = @("bin\lldb.exe", "bin\lldb-dap.exe", "bin\lldb-argdumper.exe",
        "bin\lldb-server.exe", "bin\liblldb.dll", "bin\llvm-readobj.exe",
        "lib\site-packages\lldb\*", "lib\clang\22\include\*")
    & $extractor x -bd -y "-o$Stage" $Archive @selected
    if ($LASTEXITCODE -ne 0) { throw "LLVM extraction failed: $Stage" }
    foreach ($file in @("bin\lldb-dap.exe", "bin\liblldb.dll", "bin\llvm-readobj.exe", "lib\site-packages\lldb\__init__.py")) {
        $path = Join-Path $Stage $file
        Assert-ZideDebuggerPath $path
        if (!(Test-Path -LiteralPath $path -PathType Leaf)) { throw "Missing LLDB file: $file" }
    }
}

function Install-ZideDebuggerPython([string]$Stage) {
    $binDir = Join-Path $Stage "bin"
    $inspect = Join-Path $binDir "llvm-readobj.exe"
    if (!(Test-Path -LiteralPath $inspect -PathType Leaf)) { return }
    Assert-ZideDebuggerPath $inspect
    # Windows builds can be linked against a specific Python minor version.
    # Ask LLVM's own reader for import names before starting the adapter.
    $imports = & $inspect --coff-imports (Join-Path $binDir "liblldb.dll")
    if ($LASTEXITCODE -ne 0) { throw "Cannot inspect the runtime dependencies of liblldb.dll" }
    Remove-Item -LiteralPath $inspect
    $match = [regex]::Match(($imports -join " "), '(?i)Name:\s+(python3(\d{2})\.dll)\b')
    if (!$match.Success) { return }
    $dll = $match.Groups[1].Value
    if (Test-Path -LiteralPath (Join-Path $binDir $dll) -PathType Leaf) { return }

    # SHA-256 from the release's python.org .zip.sigstore message digest.
    # Use the Windows embeddable distribution, never a global Python install.
    $packages = @{
        "11" = @("3.11.9",  "009d6bf7e3b2ddca3d784fa09f90fe54336d5b60f0e0f305c37f400bf83cfd3b")
        "12" = @("3.12.10", "4acbed6dd1c744b0376e3b1cf57ce906f9dc9e95e68824584c8099a63025a3c3")
        "13" = @("3.13.17", "9e35319bffedab8b36ad44d8f377cb4f1733bcec257a0b6d04d94f01486ddb38")
        "14" = @("3.14.11", "52b9775fe08eb7344068fb2ea161482cd78fdccbbe921603271cd60aaaec5964")
    }
    $minor = $match.Groups[2].Value
    if (!$packages.ContainsKey($minor)) { throw "Unknown Python runtime required by LLDB: $dll" }
    $py = $packages[$minor]
    $archive = Get-ZideDebuggerArchive "https://www.python.org/ftp/python/$($py[0])/python-$($py[0])-embed-amd64.zip" $py[1]
    & tar.exe -xf $archive -C $binDir --exclude "python*.exe"
    if ($LASTEXITCODE -ne 0 -or !(Test-Path -LiteralPath (Join-Path $binDir $dll))) {
        throw "Cannot extract the Windows Python runtime for LLDB"
    }
    $paths = Join-Path $binDir "python3$minor._pth"
    [IO.File]::AppendAllText($paths, "`r`n..\lib\site-packages`r`n..\lib\python3.$minor\site-packages`r`n", [Text.Encoding]::ASCII)
}

function Confirm-ZideDebugger([string]$Folder) {
    $binDir = Join-Path $Folder "bin"
    $entry = Join-Path $binDir "lldb-dap.exe"
    foreach ($file in @($entry, (Join-Path $binDir "liblldb.dll"))) {
        Assert-ZideDebuggerPath $file
        if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing debugger component: $file" }
    }
    # --version initializes liblldb, catching missing DLLs before publication.
    # Do not inherit the current workspace as a DLL search location.
    $process = [Diagnostics.Process]::new()
    try {
        $start = $process.StartInfo
        $start.FileName = $entry
        $start.Arguments = "--version"
        $start.WorkingDirectory = $binDir
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $start.EnvironmentVariables["PYTHONDONTWRITEBYTECODE"] = "1"
        [void]$process.Start()
        $out = $process.StandardOutput.ReadToEndAsync()
        $err = $process.StandardError.ReadToEndAsync()
        if (!$process.WaitForExit(15000)) {
            $process.Kill()
            throw "Timed out checking $entry"
        }
        if ($process.ExitCode -ne 0 -or !$out.Result.Contains($version)) {
            throw "Unexpected LLDB version or missing runtime (exit $($process.ExitCode)): $($err.Result) $($out.Result)"
        }
        Write-Host $out.Result.Trim()
    } finally {
        $process.Dispose()
    }
}

function Confirm-ZideLLVMComponent([string]$Stage) {
    if ($Disassembly) {
        foreach ($file in @("bin\LLVM-C.dll", "bin\llvm-readobj.exe")) {
            $path = Join-Path $Stage $file
            Assert-ZideDebuggerPath $path
            if (!(Test-Path -LiteralPath $path -PathType Leaf)) { throw "Missing LLVM file: $file" }
        }
        return
    }
    if (!$ClassLayout) { Confirm-ZideDebugger $Stage; return }
    foreach ($file in @("bin\libclang.dll", "lib\clang\22\include\stddef.h")) {
        $path = Join-Path $Stage $file
        Assert-ZideDebuggerPath $path
        if (!(Test-Path -LiteralPath $path -PathType Leaf)) { throw "Missing Clang file: $file" }
    }
}

Assert-ZideDebuggerPath $dest
Assert-ZideDebuggerPath $cache
$name = "LLVM-$version-win64.exe"
$archive = Join-Path $cache $name
if ($VerifyOnly -or (Test-Path -LiteralPath $dest)) {
    if (Test-Path -LiteralPath $archive -PathType Leaf) {
        Confirm-ZideDebuggerFile $archive $digest
    }
    Confirm-ZideLLVMComponent $dest
    Write-Host "Verified    $dest"
    return
}

[void][IO.Directory]::CreateDirectory($cache)
$stage = Join-Path $cache ("stage-" + [guid]::NewGuid().ToString("N"))
Assert-ZideDebuggerPath $stage
$archive = Get-ZideDebuggerArchive "https://github.com/llvm/llvm-project/releases/download/llvmorg-$version/$name" $digest
[void][IO.Directory]::CreateDirectory($stage)
Expand-ZideDebugger $archive $stage
if (!$ClassLayout -and !$Disassembly) { Install-ZideDebuggerPython $stage }
Confirm-ZideLLVMComponent $stage
Assert-ZideDebuggerPath $stage
Assert-ZideDebuggerPath $dest
if (Test-Path -LiteralPath $dest) { throw "Destination already exists: $dest" }
Move-Item -LiteralPath $stage -Destination $dest
Write-Host "Installed   $dest"
