# Install pinned language servers below this checkout. Never modify PATH,
# JAVA_HOME, npm's global packages or the project being edited.
[CmdletBinding()]
param(
    [ValidateSet("clangd", "pyright", "jdtls", "zig-analyzer", "taplo", "neocmakelsp", "lemminx", "html", "css", "yaml", "gopls", "rust-analyzer", "csharp", "typescript")]
    [string[]]$Server = @("clangd", "pyright", "jdtls", "zig-analyzer", "taplo", "neocmakelsp", "lemminx", "html", "css", "yaml", "gopls", "rust-analyzer", "csharp", "typescript"),
    [switch]$VerifyOnly,
    [string]$GoRoot,
    [string]$GoplsPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot ".."))
$tools = Join-Path $root "tools\lsp"
$cache = Join-Path $root ".zig-cache\lsp-downloads"
$packages = @(
    @{
        Name = "rust-analyzer"
        Url = "https://github.com/rust-lang/rust-analyzer/releases/download/2026-12-21/rust-analyzer-x86_64-pc-windows-msvc.zip"
        FileName = "rust-analyzer-2026-12-21-x86_64-pc-windows-msvc.zip"
        Digest = "7017954a289487bf62a7d72a95f122ad70278a24bbbb8914b30492bb73ab7138"
        Folder = "rust-analyzer-2026-12-21"
        Entry = "rust-analyzer.exe"
        Strip = 0
    },
    @{
        Name = "csharp"
        Url = "https://api.nuget.org/v3-flatcontainer/csharp-ls/0.28.0/csharp-ls.0.28.0.nupkg"
        Digest = "8f815e4f22674106a8244beba07e4b4b062e31528e404aa8489312effb8c0e0c"
        Folder = "csharp-ls-0.28.0"
        Entry = "tools\net10.0\any\CSharpLanguageServer.dll"
        Strip = 0
    },
    @{
        Name = "typescript"
        Url = "https://registry.npmjs.org/typescript-language-server/-/typescript-language-server-6.1.0.tgz"
        Digest = "7e32f3958f4ce9f6e5d7169dd091602456896d2768a62a32b5abc62ea51767b0"
        Folder = "typescript-language-server-6.1.0"
        Entry = "lib\cli.mjs"
        Strip = 1
    },
    @{
        Name = "typescript"
        Url = "https://registry.npmjs.org/typescript/-/typescript-6.0.3.tgz"
        Digest = "33cd0ee1beaa8c9e9d15a9da836c62ddea4c34a42d7c2d349dbc80d94165d22a"
        Folder = "typescript-6.0.3"
        Entry = "lib\tsserver.js"
        Strip = 1
    },
    @{
        Name = "taplo"
        Url = "https://github.com/tamasfe/taplo/releases/download/0.10.0/taplo-windows-x86_64.zip"
        Digest = "1615eed140039bd58e7089109883b1c434de5d6de8f64a993e6e8c80ca57bdf9"
        Folder = "taplo-0.10.0"
        Entry = "taplo.exe"
        Strip = 0
    },
    @{
        Name = "neocmakelsp"
        Url = "https://github.com/neocmakelsp/neocmakelsp/releases/download/v0.12.1/neocmakelsp-x86_64-pc-windows-msvc.zip"
        Digest = "dd4673f14bcbc781a987df18a8157b85ba6bc133b0f8d13f5b3dba4f94fdfd64"
        Folder = "neocmakelsp-0.12.1"
        Entry = "neocmakelsp.exe"
        Strip = 0
    },
    @{
        Name = "lemminx"
        Url = "https://repo.eclipse.org/content/repositories/lemminx-releases/org/eclipse/lemminx/org.eclipse.lemminx/0.40.1/org.eclipse.lemminx-0.40.1-uber.jar"
        Digest = "be6a796299089553043c3c17d496da399b82f4a3abda5503c711156ff6597efe"
        Folder = "lemminx-0.40.1"
        Entry = "org.eclipse.lemminx-0.40.1-uber.jar"
    },
    @{
        Name = "zig-analyzer"
        Url = "https://github.com/jinzhongjia/zig-analyzer/releases/download/v0.9.1/zig-analyzer-v0.9.1-x86_64-windows-ReleaseSafe.zip"
        Digest = "33eccc6af9f955f5e189a26151b6837c6b5f8d49f26c1539876af2869ac167a7"
        Folder = "zig-analyzer-0.9.1"
        Entry = "zig-analyzer.exe"
        Strip = 1
    },
    @{
        Name = "clangd"
        Url = "https://github.com/clangd/clangd/releases/download/23.1.0/clangd-windows-23.1.0.zip"
        Digest = "23412a240756a162e7b98a282f36aa2a23a88db5ce16a0cbc4fef7253768c810"
        Folder = "clangd_23.1.0"
        Entry = "bin\clangd.exe"
        Strip = 1
    },
    @{
        Name = "pyright"
        Url = "https://registry.npmjs.org/pyright/-/pyright-1.1.414.tgz"
        Digest = "bf5f473f6167c0d14175492c3263d783b4489a6956e1c06c18e15228e3a3fa42"
        Folder = "pyright-1.1.414"
        Entry = "langserver.index.js"
        Strip = 1
    },
    @{
        Name = "jdtls"
        Url = "https://download.eclipse.org/jdtls/milestones/1.64.0/jdt-language-server-1.64.0-202612071418.tar.gz"
        Digest = "3621cbc4649c676873676bfde8bcf07bf3ed08da19e04bd98ab8aff5debdf6fd"
        Folder = "jdtls-1.64.0"
        Entry = "plugins\org.eclipse.equinox.launcher_1.8.0.v20260804-1928.jar"
        Strip = 0
    }
)

function Assert-ZideLocalPath([string]$Path) {
    $full = [IO.Path]::GetFullPath($Path)
    if (!$full.StartsWith("$root\", [StringComparison]::OrdinalIgnoreCase)) {
        throw "Path outside checkout: $full"
    }
    while ($full -ne $root) {
        if ((Test-Path -LiteralPath $full) -and
            ((Get-Item -LiteralPath $full -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Refusing linked installation path: $full"
        }
        $full = [IO.Path]::GetDirectoryName($full)
    }
}

function Confirm-ZideArchive([string]$Path, [string]$Digest) {
    Assert-ZideLocalPath $Path
    if ((Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash -ne $Digest) {
        throw "SHA-256 mismatch: $Path"
    }
}

function Save-ZideArchive([string]$Url, [string]$Path) {
    # Some Windows machines have only a system proxy. PowerShell can use
    # those settings when curl cannot establish a connection. Neither route
    # accepts an archive until the pinned SHA-256 check below succeeds.
    for ($attempt = 0; $attempt -lt 3; $attempt++) {
        Assert-ZideLocalPath $Path
        & curl.exe --fail --location --proto '=https' --proto-redir '=https' --continue-at - --connect-timeout 20 --max-time 1800 --output $Path $Url
        if ($LASTEXITCODE -eq 0) { return }
        if ($LASTEXITCODE -notin @(5, 6, 7, 18, 28, 33, 35, 52, 55, 56)) { throw "Download failed: $Url" }
        if ($LASTEXITCODE -eq 33) { break } # The server doesn't support byte ranges.
    }
    Assert-ZideLocalPath $Path
    $ProgressPreference = "SilentlyContinue"
    Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $Path -TimeoutSec 1800
}

# HTML, CSS and YAML share an isolated, versioned set of npm dependencies.
# npm ci only runs inside a fresh staging directory. The checked-in lockfile
# pins every transitive tarball and integrity digest. Never run lifecycle hooks.
function Install-ZideNodeServers {
    $manifest = Join-Path $PSScriptRoot "lsp-node"
    $dest = Join-Path $tools "node-1.0.0"
    $entries = @(
        "node_modules\vscode-langservers-extracted\bin\vscode-html-language-server",
        "node_modules\vscode-langservers-extracted\bin\vscode-css-language-server",
        "node_modules\yaml-language-server\bin\yaml-language-server"
    )
    Assert-ZideLocalPath $dest
    Assert-ZideLocalPath $manifest
    $existing = Test-Path -LiteralPath $dest
    if ($existing) {
        $stage = $dest
    } else {
        if ($VerifyOnly) { throw "Missing Node language servers: $dest" }
        $stage = Join-Path $cache ("stage-" + [guid]::NewGuid().ToString("N"))
        Assert-ZideLocalPath $stage
        [void][IO.Directory]::CreateDirectory($stage)
        foreach ($name in @("package.json", "package-lock.json")) {
            Copy-Item -LiteralPath (Join-Path $manifest $name) -Destination $stage
        }
        $npmCache = Join-Path $cache "npm"
        Assert-ZideLocalPath $npmCache
        $nodeCache = Join-Path $cache "node-compile-cache"
        Assert-ZideLocalPath $nodeCache
        $previous = $env:NPM_CONFIG_CACHE
        $previousNode = $env:NODE_COMPILE_CACHE
        try {
            $env:NPM_CONFIG_CACHE = $npmCache
            $env:NODE_COMPILE_CACHE = $nodeCache
            & npm.cmd ci --prefix $stage --ignore-scripts --omit=dev --no-bin-links --no-audit --no-fund --no-update-notifier --registry=https://registry.npmjs.org/
            if ($LASTEXITCODE -ne 0) { throw "Could not install Node language servers in $stage" }
        } finally {
            $env:NPM_CONFIG_CACHE = $previous
            $env:NODE_COMPILE_CACHE = $previousNode
        }
    }
    $expected = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $manifest "package-lock.json")).Hash
    Confirm-ZideArchive (Join-Path $stage "package-lock.json") $expected
    foreach ($name in $entries) {
        $entry = Join-Path $stage $name
        Assert-ZideLocalPath $entry
        if (!(Test-Path -LiteralPath $entry -PathType Leaf)) { throw "Missing language server: $entry" }
    }
    if (!$existing) {
        Assert-ZideLocalPath $stage
        Assert-ZideLocalPath $dest
        if (Test-Path -LiteralPath $dest) { throw "Destination already exists: $dest" }
        Move-Item -LiteralPath $stage -Destination $dest
    }
    Write-Host "Verified    $dest (HTML, CSS, YAML)"
}

function Install-ZideGoServer {
    $dest = Join-Path $tools "gopls-0.23.0"
    $entry = Join-Path $dest "gopls.exe"
    $marker = Join-Path $dest "go-root.txt"
    Assert-ZideLocalPath $entry
    Assert-ZideLocalPath $marker
    $existing = Test-Path -LiteralPath $entry -PathType Leaf
    if ($GoRoot) {
        $sdk = [IO.Path]::GetFullPath($GoRoot)
    } elseif (Test-Path -LiteralPath $marker -PathType Leaf) {
        $sdk = [IO.File]::ReadAllText($marker).Trim()
    } elseif ($env:GOROOT) {
        $sdk = $env:GOROOT
    } else {
        $goCmd = Get-Command -Name "go.exe" -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (!$goCmd) { throw "Go SDK not found. Supply -GoRoot pointing to the directory containing bin\go.exe." }
        $sdk = [IO.Path]::GetDirectoryName([IO.Path]::GetDirectoryName($goCmd.Source))
    }
    $go = Join-Path $sdk "bin\go.exe"
    if (![IO.Path]::IsPathRooted($sdk) -or !(Test-Path -LiteralPath $go -PathType Leaf)) { throw "Invalid Go SDK: $go" }
    $stage = $dest
    if (!$existing) {
        if ($VerifyOnly) { throw "Missing gopls: $entry" }
        if (Test-Path -LiteralPath $dest) { throw "Incomplete installation, will not overwrite: $dest" }
        $stage = Join-Path $cache ("stage-" + [guid]::NewGuid().ToString("N"))
        Assert-ZideLocalPath $stage
        [void][IO.Directory]::CreateDirectory($stage)
    }
    $values = @{
        GOROOT = $sdk; GOENV = "off"; GOTOOLCHAIN = "local"; GOWORK = "off"; GOBIN = $stage
        GOFLAGS = ""; GOSUMDB = "sum.golang.org"; GOPROXY = "https://proxy.golang.org"
        GOPRIVATE = ""; GONOPROXY = ""; GONOSUMDB = ""; CGO_ENABLED = "0"
    }
    foreach ($key in @("GOPATH", "GOMODCACHE", "GOCACHE", "GOTELEMETRYDIR", "TEMP", "APPDATA", "LOCALAPPDATA")) {
        $folder = Join-Path $cache "go\$key"
        Assert-ZideLocalPath $folder
        if (!$VerifyOnly) { [void][IO.Directory]::CreateDirectory($folder) }
        $values[$key] = $folder
    }
    # Even for an exact version Go requests the module's version list. Reuse
    # a populated local module cache as a file proxy before going online.
    $mirror = Join-Path $values.GOMODCACHE "cache\download"
    Assert-ZideLocalPath $mirror
    if (Test-Path -LiteralPath $mirror -PathType Container) {
        $values.GOPROXY = ([uri]$mirror).AbsoluteUri.Replace(",", "%2C") + "," + $values.GOPROXY
    }
    $values.TMP = $values.TEMP
    $before = @{}
    try {
        foreach ($key in $values.Keys) {
            $before[$key] = [Environment]::GetEnvironmentVariable($key, "Process")
            [Environment]::SetEnvironmentVariable($key, $values[$key], "Process")
        }
        $file = Join-Path $stage "gopls.exe"
        if (!$existing) {
            if ($GoplsPath) {
                Copy-Item -LiteralPath $GoplsPath -Destination $file
            } else {
                & $go install -trimpath golang.org/x/tools/gopls@v0.23.0
                if ($LASTEXITCODE -ne 0) { throw "Could not build gopls v0.23.0. Use Go 1.26+ or supply -GoplsPath." }
            }
        }
        # Inspect build metadata without running a user-supplied executable.
        $metadata = & $go version -m $file
        if ($LASTEXITCODE -ne 0 -or
            !($metadata -match '^\s*path\s+golang\.org/x/tools/gopls$') -or
            !($metadata -match '^\s*mod\s+golang\.org/x/tools/gopls\s+v0\.23\.0\s+h1:Dn6mf9WXu9iLnTftDDMb9wV0c6Se7PjzEMqP0LEe08Y=$') -or
            !($metadata -match '^\s*build\s+GOOS=windows$') -or
            !($metadata -match '^\s*build\s+GOARCH=amd64$')) {
            throw "Expected a Windows amd64 release of golang.org/x/tools/gopls v0.23.0."
        }
        if (!$VerifyOnly) {
            $record = Join-Path $stage "go-root.txt"
            Assert-ZideLocalPath $record
            [IO.File]::WriteAllText($record, $sdk)
            if (!$existing) {
                Assert-ZideLocalPath $stage
                Assert-ZideLocalPath $dest
                if (Test-Path -LiteralPath $dest) { throw "Destination already exists: $dest" }
                Move-Item -LiteralPath $stage -Destination $dest
            }
        }
        Write-Host "Verified    $entry using $sdk"
    } finally {
        foreach ($key in $before.Keys) {
            [Environment]::SetEnvironmentVariable($key, $before[$key], "Process")
        }
    }
}

if (!$VerifyOnly) {
    foreach ($path in @($tools, $cache)) {
        Assert-ZideLocalPath $path
        [void][IO.Directory]::CreateDirectory($path)
    }
    $marker = Join-Path $tools ".zide-tools"
    Assert-ZideLocalPath $marker
    if (!(Test-Path -LiteralPath $marker)) { [IO.File]::WriteAllText($marker, "Zide language servers") }
}

foreach ($p in $packages) {
    if ($Server -notcontains $p.Name) { continue }
    $dest = Join-Path $tools $p.Folder
    $entry = Join-Path $dest $p.Entry
    $archive = Join-Path $cache $(if ($p.ContainsKey("FileName")) { $p.FileName } else { [IO.Path]::GetFileName($p.Url) })
    Assert-ZideLocalPath $entry
    if (Test-Path -LiteralPath $archive -PathType Leaf) {
        Confirm-ZideArchive $archive $p.Digest
        Write-Host "SHA-256 OK  $archive"
    }
    if (Test-Path -LiteralPath $entry -PathType Leaf) {
        Write-Host "Found       $entry"
        continue
    }
    if ($VerifyOnly) { throw "Missing language server: $entry" }
    if (Test-Path -LiteralPath $dest) { throw "Incomplete installation, will not overwrite: $dest" }
    if (!(Test-Path -LiteralPath $archive -PathType Leaf)) {
        $part = "$archive.$([guid]::NewGuid().ToString('N')).download"
        Assert-ZideLocalPath $part
        Save-ZideArchive $p.Url $part
        Confirm-ZideArchive $part $p.Digest
        Assert-ZideLocalPath $archive
        Move-Item -LiteralPath $part -Destination $archive
    }
    $stage = Join-Path $cache ("stage-" + [guid]::NewGuid().ToString("N"))
    Assert-ZideLocalPath $stage
    [void][IO.Directory]::CreateDirectory($stage)
    if ($p.ContainsKey("Strip")) {
        & tar.exe -xf $archive --strip-components $p.Strip -C $stage
        if ($LASTEXITCODE -ne 0) { throw "Extraction failed: $archive" }
    } else {
        Copy-Item -LiteralPath $archive -Destination (Join-Path $stage $p.Entry)
    }
    if (!(Test-Path -LiteralPath (Join-Path $stage $p.Entry) -PathType Leaf)) {
        throw "Unexpected package layout in $stage"
    }
    Assert-ZideLocalPath $stage
    Assert-ZideLocalPath $dest
    if (Test-Path -LiteralPath $dest) { throw "Destination already exists: $dest" }
    Move-Item -LiteralPath $stage -Destination $dest
    Write-Host "Installed   $entry"
}

if ($Server -contains "html" -or $Server -contains "css" -or $Server -contains "yaml") {
    Install-ZideNodeServers
}

if ($Server -contains "gopls") {
    # Go distributes gopls as a versioned module. Keep GOBIN, build cache,
    # downloaded modules and checksum database inside this checkout.
    Install-ZideGoServer
}
