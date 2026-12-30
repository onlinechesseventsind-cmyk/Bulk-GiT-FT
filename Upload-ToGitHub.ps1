<#
.SYNOPSIS
    Upload a whole local folder (PDFs, images, any files) to a specific folder
    in a GitHub repository in ONE commit, using the GitHub REST API.

.DESCRIPTION
    Browser drag-and-drop on github.com has a 25 MB per-file limit.
    This script bypasses the browser completely: it reads files from your local
    folder and pushes them to the repo through GitHub's Git Data API.
    GitHub allows up to 100 MB per file this way (hard limit).

    - No git / GitHub Desktop required, only a GitHub Personal Access Token.
    - Sub-folders are uploaded recursively with the same structure.
    - Files whose content is already in the repo (same path + same content) are skipped.
    - Everything goes in a single commit.
    - Existing files in the repo are never deleted, only added/updated.
    - Token is asked only ONCE: it is remembered for the whole session and saved
      encrypted (Windows DPAPI, only your Windows user can decrypt it), so the
      next runs don't ask for it again.
    - After every upload you can press A to upload another folder / repo / target
      folder without entering the token again.

.PARAMETER LocalFolder
    Local folder to upload. If not given, a folder picker window opens.

.PARAMETER Repo
    Target repository as "owner/repo" or a GitHub URL.

.PARAMETER TargetFolder
    Folder inside the repo (e.g. "7TH CLASS/SCIENCE"). Empty = repo root.
    A full GitHub folder URL is also accepted. If not given, you are asked.

.PARAMETER Branch
    Branch name. Default: the repo's default branch (or the branch in the URL).

.PARAMETER Message
    Commit message. Default: "Upload N file(s) from '<folder name>'".

.PARAMETER Token
    GitHub token. If not given: GITHUB_TOKEN env var -> saved token -> hidden prompt.

.PARAMETER Extensions
    Optional filter, e.g. ".pdf" or ".pdf,.png". Default: all files.

.PARAMETER DryRun
    Only list what would be uploaded. No token needed, nothing is uploaded.

.PARAMETER ResetToken
    Delete the saved token; the next run asks for a token again.

.PARAMETER UseApi
    Force the GitHub API upload method. By default the script uses "git push"
    when git is installed (one request, avoids GitHub API abuse/rate limits),
    and falls back to the GitHub API when git is not available.

.EXAMPLE
    .\Upload-ToGitHub.ps1 -LocalFolder "D:\PDFs" -Repo "myname/myrepo" -TargetFolder "books" -DryRun

.EXAMPLE
    .\Upload-ToGitHub.ps1 -LocalFolder "D:\PDFs" -Repo "myname/myrepo" -TargetFolder "books" -Extensions ".pdf"
#>
[CmdletBinding()]
param(
    [string]$LocalFolder,
    [string]$Repo,
    [string]$TargetFolder,
    [string]$Branch,
    [string]$Message,
    [string]$Token,
    [string[]]$Extensions,
    [switch]$DryRun,
    [switch]$ResetToken,
    [switch]$UseApi
)

$ErrorActionPreference = 'Stop'
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    [Net.ServicePointManager]::Expect100Continue = $false
} catch { }

$script:LastApiError = @{ Status = 0; Message = '' }
$script:TokenFile = Join-Path $env:APPDATA 'Upload-ToGitHub\token.dat'
$MaxFileBytes  = 100MB   # GitHub hard limit per file
$WarnFileBytes = 50MB

function Format-Size {
    param([long]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N2} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N1} KB' -f ($Bytes / 1KB)) }
    return "$Bytes B"
}

function Select-LocalFolder {
    try {
        Add-Type -AssemblyName System.Windows.Forms | Out-Null
        $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
        $dlg.Description = 'Wo local folder select karo jisme upload karne wali files hain'
        $dlg.ShowNewFolderButton = $false
        $ownerForm = New-Object System.Windows.Forms.Form
        $ownerForm.TopMost = $true
        $result = $dlg.ShowDialog($ownerForm)
        $ownerForm.Dispose()
        if ($result -eq [System.Windows.Forms.DialogResult]::OK) { return $dlg.SelectedPath }
        return $null
    } catch {
        return $null
    }
}

# Same algorithm git uses for blob ids: sha1("blob <size>\0" + content)
function Get-GitBlobSha1 {
    param([string]$Path)
    $len = (Get-Item -LiteralPath $Path).Length
    $sha1 = [System.Security.Cryptography.SHA1]::Create()
    $fs = [System.IO.File]::OpenRead($Path)
    try {
        $header = [System.Text.Encoding]::ASCII.GetBytes("blob $len`0")
        $buf = New-Object byte[] (1MB)
        $out = New-Object byte[] (1MB)
        $sha1.TransformBlock($header, 0, $header.Length, $out, 0) | Out-Null
        while (($read = $fs.Read($buf, 0, $buf.Length)) -gt 0) {
            $sha1.TransformBlock($buf, 0, $read, $out, 0) | Out-Null
        }
        $sha1.TransformFinalBlock([byte[]]@(), 0, 0) | Out-Null
        return (($sha1.Hash | ForEach-Object { $_.ToString('x2') }) -join '')
    } finally {
        $fs.Dispose()
        $sha1.Dispose()
    }
}

function Invoke-GitHubApi {
    param(
        [string]$Method,
        [string]$Path,
        [string]$Token,
        $Body
    )
    $uri = 'https://api.github.com' + $Path
    $headers = @{
        Authorization          = "Bearer $Token"
        Accept                 = 'application/vnd.github+json'
        'X-GitHub-Api-Version' = '2022-11-28'
        'User-Agent'           = 'Upload-ToGitHub-PS'
    }
    $params = @{
        Method      = $Method
        Uri         = $uri
        Headers     = $headers
        ErrorAction = 'Stop'
        TimeoutSec  = 900
    }
    if ($null -ne $Body) {
        if ($Body -is [string]) {
            $params.Body = $Body
        } else {
            $params.Body = ($Body | ConvertTo-Json -Depth 10 -Compress)
        }
        $params.ContentType = 'application/json; charset=utf-8'
    }
    # Retry with backoff for transient problems: network errors, 429, 5xx,
    # secondary rate limits and GitHub's HTML "Whoa there!" block.
    $waits = @(5, 15, 30, 60)
    $maxAttempts = $waits.Count + 1
    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        try {
            return Invoke-RestMethod @params
        } catch {
            $errRec = $_
            $status = 0
            $apiMsg = ''
            $raw = ''
            $ex = $errRec.Exception
            $resp = $null
            try { $resp = $ex.Response } catch { }
            if ($resp) {
                try { $status = [int]$resp.StatusCode } catch { }
                try {
                    $stream = $null
                    if ($resp.PSObject.Methods['GetResponseStream']) { $stream = $resp.GetResponseStream() }
                    if ($stream) {
                        $reader = New-Object System.IO.StreamReader($stream)
                        $raw = $reader.ReadToEnd()
                        $reader.Dispose()
                    }
                } catch { }
                if (-not $raw -and $errRec.ErrorDetails -and $errRec.ErrorDetails.Message) { $raw = [string]$errRec.ErrorDetails.Message }
                if ($raw) {
                    try { $apiMsg = [string](($raw | ConvertFrom-Json).message) } catch { $apiMsg = $raw }
                }
            }
            if (-not $apiMsg) { $apiMsg = [string]$ex.Message }
            $isWhoa = ($raw -match 'Whoa there') -or ($apiMsg -match 'Whoa there')
            $isSecondary = (($status -eq 403) -or ($status -eq 429)) -and ($apiMsg -match 'secondary rate limit|abuse detection|rate limit')
            $isTransient = ($status -eq 0) -or ($status -eq 429) -or ($status -ge 500) -or (($isWhoa -or ($raw -match 'invalid request')) -and $status -eq 400) -or $isSecondary
            if ($isTransient -and ($attempt -lt $maxAttempts)) {
                $wait = [int]$waits[$attempt - 1]
                Write-Host ''
                Write-Host ("  GitHub ne request rok di (abuse/rate limit ya network). {0} second baad retry kar raha hoon (retry {1}/{2})..." -f $wait, $attempt, ($maxAttempts - 1)) -ForegroundColor Yellow
                Start-Sleep -Seconds $wait
                continue
            }
            if ($isWhoa -or (($status -eq 400) -and ($raw -match 'invalid request'))) {
                $apiMsg = 'GitHub "Whoa there!" - GitHub ne bahut rapid/large requests ki wajah se block kiya (abuse / rate limit). Kuch minute wait karke dobara try karo.'
            } elseif ($apiMsg.Length -gt 500) {
                $apiMsg = $apiMsg.Substring(0, 500) + '...'
            }
            $script:LastApiError = @{ Status = $status; Message = [string]$apiMsg }
            throw ("GitHub API error [{0} {1}] -> HTTP {2}: {3}" -f $Method, $Path, $status, $apiMsg)
        }
    }
    throw 'GitHub API request failed.'
}

function Resolve-RepoSlug {
    param([string]$Value)
    $v = $Value.Trim()
    if ($v -match '^git@github\.com:(.+)$') { $v = $Matches[1] }
    elseif ($v -match '^https?://(?:www\.)?github\.com/(.+)$') { $v = $Matches[1] }
    $v = ($v -replace '[?#].*$', '').Trim('/')
    $v = $v -replace '\.git$', ''
    $parts = @($v -split '/')
    if ($parts.Count -ge 2 -and $parts[0] -match '^[A-Za-z0-9_.-]+$' -and $parts[1] -match '^[A-Za-z0-9_.-]+$') {
        return ($parts[0] + '/' + $parts[1])
    }
    return $null
}

# Accepts either a plain folder path ("7TH CLASS/SCIENCE") or a full GitHub URL
# ("https://github.com/owner/repo/tree/main/7TH%20CLASS") and returns
# @{ Target = "7TH CLASS"; Branch = "main" } (Branch is $null if not in a URL).
function Resolve-TargetFolder {
    param([string]$Value)
    $result = @{ Target = ''; Branch = $null }
    if (-not $Value) { return $result }
    $rawTarget = $Value.Trim()
    if ($rawTarget -match '^https?://(?:www\.)?github\.com/[^/]+/[^/]+/tree/([^/]+)(?:/([^?#]*))?') {
        $result.Branch = [uri]::UnescapeDataString($Matches[1])
        $rawTarget = ''
        if ($Matches[2]) { $rawTarget = [uri]::UnescapeDataString($Matches[2]).Trim('/') }
        $shown = '(repo root)'
        if ($rawTarget) { $shown = $rawTarget }
        Write-Host ("URL se target folder samjha: '{0}' (branch: {1})" -f $shown, $result.Branch) -ForegroundColor DarkCyan
    } elseif ($rawTarget -match '^https?://(?:www\.)?github\.com/[^/]+/[^/]+/(?:blob|blame)/') {
        throw 'Ye kisi file ka URL lagta hai. Folder ka path do (jaise 7TH CLASS/SCIENCE) ya folder wala URL do.'
    } elseif ($rawTarget -match '^https?://(?:www\.)?github\.com/[^/]+/[^/]+/?$') {
        $rawTarget = ''
    } elseif ($rawTarget -match '^[a-zA-Z][a-zA-Z0-9+.-]*://') {
        throw 'Target folder me full URL galat hai. Example: https://github.com/OWNER/REPO/tree/main/7TH%20CLASS  ya sirf  7TH CLASS/SCIENCE'
    }
    $target = ($rawTarget.Trim() -replace '\\', '/').Trim('/')
    $target = $target -replace '/{2,}', '/'
    if ($target) {
        foreach ($seg in ($target -split '/')) {
            if ($seg -eq '' -or $seg -eq '.' -or $seg -eq '..' -or $seg -match '[<>:"|?*\x00-\x1F]') {
                throw ("Target folder path galat hai: '{0}'. Example: 7TH CLASS/SCIENCE" -f $Value)
            }
        }
    }
    $result.Target = $target
    return $result
}

function Invoke-GitRun {
    param(
        [string[]]$GitArgs,
        [switch]$Show
    )
    $ErrorActionPreference = 'Continue'
    if (-not $Show) {
        $output = & git @GitArgs 2>&1
        $code = $LASTEXITCODE
        $text = (@($output) | ForEach-Object { "$_" }) -join "`n"
        return @{ Code = $code; Text = $text }
    }
    # Live mode: print git output (clone/push progress) line by line while collecting it
    $lines = New-Object System.Collections.ArrayList
    & git @GitArgs 2>&1 | ForEach-Object {
        $t = "$_"
        [void]$lines.Add($t)
        Write-Host $t
    }
    $code = $LASTEXITCODE
    return @{ Code = $code; Text = ($lines -join "`n") }
}

function Test-GitNetworkError {
    param([string]$Text)
    if (-not $Text) { return $false }
    return ($Text -match 'Could not resolve host|Failed to connect|Could not connect|Connection (timed out|reset|refused)|Operation timed out|timed out|early EOF|RPC failed|remote end hung up|unexpected disconnect|gnutls_handshake|SSL certificate|Empty reply|transfer closed|HTTP 5\d\d|returned error: 5\d\d|Connection closed|Recv failure|Send failure|network is unreachable|No route to host')
}

function ConvertTo-SparsePattern {
    param([string]$RepoPath)
    $p = $RepoPath.Replace('\', '/')
    $p = $p.Replace('[', '\[').Replace(']', '\]').Replace('*', '\*').Replace('?', '\?')
    if ($p.EndsWith(' ')) {
        $trimmed = $p.TrimEnd(' ')
        $p = $trimmed + ('\ ' * ($p.Length - $trimmed.Length))
    }
    return '/' + $p
}

function Remove-GitTempDir {
    param([string]$Path)
    if (-not $Path) { return }
    if (Test-Path -LiteralPath $Path) {
        try {
            Get-ChildItem -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object { try { $_.Attributes = 'Normal' } catch { } }
        } catch { }
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Uploads with git (blob-less sparse clone -> copy files -> commit -> push).
# Only commits + folder structure are downloaded, NOT the existing PDFs, so it is
# fast even for big repos. ONE push instead of dozens of large API requests.
function Invoke-GitUpload {
    param(
        [string]$FullSlug,
        [string]$Branch,
        [string]$Token,
        [string]$Target,
        [string]$RootWithSep,
        [object[]]$Files,
        [string]$Message,
        [string]$FolderName,
        [string]$RemoteUrl
    )
    $remote = $RemoteUrl
    if (-not $remote) { $remote = "https://github.com/$FullSlug.git" }
    $tmp = Join-Path $env:TEMP ("utg-" + [guid]::NewGuid().ToString('N').Substring(0, 12))
    $authB64 = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("x-access-token:$Token"))
    $envNames = @('GIT_TERMINAL_PROMPT', 'GIT_ASKPASS', 'GIT_CONFIG_COUNT', 'GIT_CONFIG_KEY_0', 'GIT_CONFIG_VALUE_0', 'GIT_CONFIG_KEY_1', 'GIT_CONFIG_VALUE_1', 'GIT_CONFIG_KEY_2', 'GIT_CONFIG_VALUE_2', 'GIT_CONFIG_KEY_3', 'GIT_CONFIG_VALUE_3', 'GIT_CONFIG_KEY_4', 'GIT_CONFIG_VALUE_4')
    $oldEnv = @{}
    foreach ($n in $envNames) { $oldEnv[$n] = [Environment]::GetEnvironmentVariable($n, 'Process') }
    try {
        $env:GIT_TERMINAL_PROMPT = '0'
        $env:GIT_ASKPASS = 'echo'
        $env:GIT_CONFIG_COUNT = '5'
        $env:GIT_CONFIG_KEY_0 = 'http.https://github.com/.extraheader'
        $env:GIT_CONFIG_VALUE_0 = "AUTHORIZATION: basic $authB64"
        $env:GIT_CONFIG_KEY_1 = 'core.autocrlf'
        $env:GIT_CONFIG_VALUE_1 = 'false'
        $env:GIT_CONFIG_KEY_2 = 'core.longpaths'
        $env:GIT_CONFIG_VALUE_2 = 'true'
        $env:GIT_CONFIG_KEY_3 = 'http.lowSpeedLimit'
        $env:GIT_CONFIG_VALUE_3 = '1000'
        $env:GIT_CONFIG_KEY_4 = 'http.lowSpeedTime'
        $env:GIT_CONFIG_VALUE_4 = '120'

        # Remove leftover temp clones from earlier interrupted runs (older than 6 hours)
        try {
            Get-ChildItem -LiteralPath $env:TEMP -Directory -Filter 'utg-*' -ErrorAction SilentlyContinue |
                Where-Object { $_.FullName -ne $tmp -and $_.LastWriteTime -lt (Get-Date).AddHours(-6) } |
                ForEach-Object { Remove-GitTempDir -Path $_.FullName }
        } catch { }

        # Blob-less, no-checkout shallow clone: only commits + folder structure are
        # downloaded (a few MB), NOT the existing PDFs. Files we upload that already
        # exist in the repo are fetched via sparse-checkout below.
        Write-Host 'Repo clone ho raha hai (git, sirf zaroori hissa - fast)...' -ForegroundColor Cyan
        $maxAttempts = 3
        $clone = $null
        for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
            if ($attempt -gt 1) {
                Remove-GitTempDir -Path $tmp
                $waitSec = 5 * $attempt
                Write-Host ("Network problem thi - {0} second baad retry {1}/{2}..." -f $waitSec, $attempt, $maxAttempts) -ForegroundColor Yellow
                Start-Sleep -Seconds $waitSec
            }
            $clone = Invoke-GitRun -Show -GitArgs @('-c', 'credential.helper=', 'clone', '--filter=blob:none', '--no-checkout', '--progress', '--depth', '1', '--branch', $Branch, '--single-branch', '--', $remote, $tmp)
            if ($clone.Code -eq 0) { break }
            if (-not (Test-GitNetworkError -Text $clone.Text)) { break }
        }
        if ($clone.Code -ne 0) {
            $t = $clone.Text
            if (Test-GitNetworkError -Text $t) {
                if ($t -match 'Could not resolve host') {
                    throw 'Internet/DNS problem: github.com resolve nahi ho raha. Wi-Fi/hotspot check karke thodi der baad dobara try karo.'
                }
                throw ("Network problem ki wajah se repo clone nahi hua (3 baar try kiya). Detail: {0}" -f (($t -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 2) -join ' | '))
            }
            if ($t -match 'Authentication failed|could not read Username|terminal prompts disabled|returned error: 40[13]|Permission to .* denied') {
                throw ("GitHub login/permission fail hui. Token galat/expire hai ya us repo me likhne ki permission nahi. Detail: {0}" -f (($t -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 2) -join ' | '))
            }
            $lsr = Invoke-GitRun -GitArgs @('-c', 'credential.helper=', 'ls-remote', '--heads', $remote)
            if ($lsr.Code -ne 0) {
                throw ("Repo access nahi mila: {0}" -f (($lsr.Text -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 2) -join ' | '))
            }
            $heads = @($lsr.Text -split "`n" | Where-Object { $_ -match "`trefs/heads/" } | ForEach-Object { (($_ -split "`t")[1]) -replace '^refs/heads/', '' })
            if ($heads.Count -eq 0) {
                Write-Host 'Repo abhi khaali hai (koi commit nahi). Pehla commit is script se banega.' -ForegroundColor Yellow
                Remove-GitTempDir -Path $tmp
                $init = Invoke-GitRun -GitArgs @('init', '--quiet', $tmp)
                if ($init.Code -ne 0) { throw ("git init fail: {0}" -f $init.Text) }
                $ra = Invoke-GitRun -GitArgs @('-C', $tmp, 'remote', 'add', 'origin', $remote)
                if ($ra.Code -ne 0) { throw ("git remote add fail: {0}" -f $ra.Text) }
            } elseif ($heads -contains $Branch) {
                throw ("Branch '{0}' clone nahi ho payi: {1}" -f $Branch, (($t -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 2) -join ' | '))
            } else {
                throw ("Branch '{0}' nahi mila. Is repo me ye branches hain: {1}. -Branch ke saath sahi branch do." -f $Branch, ($heads -join ', '))
            }
        }

        # Sparse checkout: materialise only the files we are uploading if they already
        # exist in the repo; everything else stays untouched and is never downloaded.
        $destRoot = $tmp
        if ($Target) { $destRoot = Join-Path $tmp ($Target -replace '/', '\') }
        $repoPaths = New-Object System.Collections.ArrayList
        foreach ($f in $Files) {
            $rel = $f.FullName.Substring($RootWithSep.Length).Replace('\', '/')
            if ($Target) { [void]$repoPaths.Add(($Target.TrimEnd('/') + '/' + $rel)) }
            else { [void]$repoPaths.Add($rel) }
        }
        $sparsePatterns = @($repoPaths | ForEach-Object { ConvertTo-SparsePattern -RepoPath $_ })
        $sparseFile = Join-Path $tmp '.git\info\sparse-checkout'
        [IO.File]::WriteAllLines($sparseFile, [string[]]$sparsePatterns, (New-Object System.Text.UTF8Encoding($false)))
        [void](Invoke-GitRun -GitArgs @('-C', $tmp, 'config', 'core.sparseCheckout', 'true'))
        [void](Invoke-GitRun -GitArgs @('-C', $tmp, 'config', 'core.sparseCheckoutCone', 'false'))
        $rt = Invoke-GitRun -GitArgs @('-C', $tmp, 'read-tree', '-m', '-u', 'HEAD')
        if ($rt.Code -ne 0) {
            if ($rt.Text -notmatch 'Not a valid object name|ambiguous argument|did not match any') {
                throw ("Repo files checkout fail: {0}" -f (($rt.Text -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 2) -join ' | '))
            }
        }

        # Copy local files into the clone at the target folder (same sub-folder structure)
        if (-not (Test-Path -LiteralPath $destRoot)) { New-Item -ItemType Directory -Path $destRoot -Force | Out-Null }
        foreach ($f in $Files) {
            $rel = $f.FullName.Substring($RootWithSep.Length)
            $dest = Join-Path $destRoot $rel
            $destDir = Split-Path -Parent $dest
            if (-not (Test-Path -LiteralPath $destDir)) { New-Item -ItemType Directory -Path $destDir -Force | Out-Null }
            Copy-Item -LiteralPath $f.FullName -Destination $dest -Force
        }

        # Stage & check if anything actually changed (unchanged files are skipped automatically)
        $add = Invoke-GitRun -GitArgs @('-C', $tmp, 'add', '-A', '--')
        if ($add.Code -ne 0) { throw ("git add fail: {0}" -f $add.Text) }
        $st = Invoke-GitRun -GitArgs @('-C', $tmp, 'status', '--porcelain')
        $changed = @($st.Text -split "`n" | Where-Object { $_.Trim() })
        if ($changed.Count -eq 0) {
            Write-Host ''
            Write-Host 'Sab kuch already up to date hai (files pehle se same hain). Koi naya commit nahi bana.' -ForegroundColor Green
            return
        }

        $commitMsg = $Message
        $added = @($changed | Where-Object { $_ -notmatch '^\s*D' }).Count
        if (-not $commitMsg) { $commitMsg = "Upload $added file(s) from '$FolderName'" }
        $ci = Invoke-GitRun -GitArgs @('-C', $tmp, '-c', 'user.name=GitHub Uploader', '-c', 'user.email=uploader@users.noreply.github.com', 'commit', '--quiet', '-m', $commitMsg)
        if ($ci.Code -ne 0) { throw ("git commit fail: {0}" -f $ci.Text) }

        $push = $null
        for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
            if ($attempt -gt 1) {
                $waitSec = 5 * $attempt
                Write-Host ("Network problem thi - {0} second baad push retry {1}/{2}..." -f $waitSec, $attempt, $maxAttempts) -ForegroundColor Yellow
                Start-Sleep -Seconds $waitSec
            }
            Write-Host 'GitHub pe push ho raha hai (files ka size zyada hai to thoda time lagega)...' -ForegroundColor Cyan
            $push = Invoke-GitRun -Show -GitArgs @('-C', $tmp, '-c', 'credential.helper=', 'push', '--progress', 'origin', ("HEAD:refs/heads/{0}" -f $Branch))
            if ($push.Code -eq 0) { break }
            if (-not (Test-GitNetworkError -Text $push.Text)) { break }
        }
        if ($push.Code -ne 0) {
            $pt = $push.Text
            if ($pt -match 'Authentication failed|could not read Username|terminal prompts disabled|returned error: 40[13]|Permission to .* denied|protected branch|GH006') {
                throw ("GitHub ne push reject kar diya (token permission ya protected branch). Detail: {0}" -f (($pt -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 3) -join ' | '))
            }
            if ($pt -match 'non-fast-forward|fetch first|rejected') {
                throw 'Push reject hua (lagta hai repo me koi aur change kar raha hai). A dabao aur dobara try karo.'
            }
            if (Test-GitNetworkError -Text $pt) {
                throw ("Network problem ki wajah se push nahi hua (3 baar try kiya). Detail: {0}" -f (($pt -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 2) -join ' | '))
            }
            throw ("git push fail: {0}" -f (($pt -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 4) -join ' | '))
        }

        $sha = (Invoke-GitRun -GitArgs @('-C', $tmp, 'rev-parse', 'HEAD')).Text.Trim()
        $urlPath = ((@($Target -split '/') | Where-Object { $_ } | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/')
        $url = "https://github.com/$FullSlug/tree/$Branch"
        if ($urlPath) { $url += "/$urlPath" }
        Write-Host ''
        Write-Host ("Done! {0} file(s) upload ho gayi (ek hi commit me)." -f $added) -ForegroundColor Green
        Write-Host ("Commit: {0}" -f $sha)
        Write-Host ("Dekho : {0}" -f $url) -ForegroundColor Cyan
        Write-Host ''
    } finally {
        foreach ($n in $envNames) {
            if ($null -eq $oldEnv[$n]) { Remove-Item -Path ("Env:" + $n) -ErrorAction SilentlyContinue }
            else { Set-Item -Path ("Env:" + $n) -Value $oldEnv[$n] }
        }
        Remove-GitTempDir -Path $tmp
    }
}

# ---- token save/load (Windows DPAPI: encrypted, only this Windows user can read) ----
function Save-Token {
    param([string]$Value)
    try {
        $dir = Split-Path -Parent $script:TokenFile
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $sec = ConvertTo-SecureString -String $Value -AsPlainText -Force
        $enc = ConvertFrom-SecureString -SecureString $sec
        Set-Content -LiteralPath $script:TokenFile -Value $enc -NoNewline -Encoding ASCII
        return $true
    } catch {
        return $false
    }
}

function Load-SavedToken {
    try {
        if (-not (Test-Path -LiteralPath $script:TokenFile)) { return $null }
        $enc = (Get-Content -LiteralPath $script:TokenFile -Raw).Trim()
        if (-not $enc) { return $null }
        $sec = ConvertTo-SecureString -String $enc
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try { return ([Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr)).Trim() }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    } catch {
        return $null
    }
}

function Remove-SavedToken {
    try {
        if (Test-Path -LiteralPath $script:TokenFile) { Remove-Item -LiteralPath $script:TokenFile -Force }
    } catch { }
}

function Read-TokenFromUser {
    while ($true) {
        $secure = Read-Host 'Token' -AsSecureString
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
        try { $plain = [Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr) }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
        $plain = "$plain".Trim()
        if ($plain) { return $plain }
        Write-Host 'Token khaali tha, dobara paste karo.' -ForegroundColor Yellow
    }
}

function Read-ContinueChoice {
    Write-Host ''
    Write-Host '------------------------------------------------------------' -ForegroundColor DarkGray
    Write-Host 'Aur upload karna hai?' -ForegroundColor Cyan
    Write-Host '  [A] Haan - naya folder / repo / target folder select karo (token dobara nahi poochhega)'
    Write-Host '  [X] Nahi - script band karo'
    while ($true) {
        $ans = Read-Host 'A ya X likho'
        $a = "$ans".Trim().ToLowerInvariant()
        if ($a -eq 'a' -or $a -eq 'y' -or $a -eq 'yes') { return $true }
        if ($a -eq 'x' -or $a -eq 'n' -or $a -eq 'no') { return $false }
        Write-Host 'A (aur upload karo) ya X (band karo) likho.' -ForegroundColor Yellow
    }
}

# ---- token bootstrap: ask only once, then reuse ----
if ($ResetToken) {
    Remove-SavedToken
    Write-Host 'Saved token delete kar diya gaya.' -ForegroundColor Yellow
}
if (-not $Token) { $Token = $env:GITHUB_TOKEN }
if ($Token) { $Token = $Token.Trim() }
if (-not $Token) {
    $saved = Load-SavedToken
    if ($saved) {
        $Token = $saved
        Write-Host ''
        Write-Host 'Saved token mil gaya - wahi use hoga, dobara paste nahi karna padega.' -ForegroundColor Green
        Write-Host 'Badalna ho to: Upload-ToGitHub.bat -ResetToken  (ya %APPDATA%\Upload-ToGitHub\token.dat delete karo)' -ForegroundColor DarkGray
    }
}

$targetParamBound = $PSBoundParameters.ContainsKey('TargetFolder')
$firstIteration = $true

try {
    Write-Host ''
    Write-Host '=== GitHub Folder Uploader v3.2 - git push mode (fast clone, one commit) ===' -ForegroundColor Cyan

    while ($true) {
        $isFirst = $firstIteration
        $firstIteration = $false
        $iterBranch = $Branch
        $iterMessage = $Message
        $script:LastApiError = @{ Status = 0; Message = '' }

        try {
            # ---------- 1. Local folder ----------
            if (-not $LocalFolder) {
                Write-Host ''
                Write-Host 'Local folder select karo...' -ForegroundColor Yellow
                $LocalFolder = Select-LocalFolder
                if (-not $LocalFolder) {
                    $LocalFolder = Read-Host 'Local folder ka full path paste karo (e.g. D:\PDFs)'
                }
            }
            $LocalFolder = $LocalFolder.Trim().Trim('"')
            if (-not (Test-Path -LiteralPath $LocalFolder -PathType Container)) {
                throw "Local folder nahi mila: $LocalFolder"
            }
            $root = (Resolve-Path -LiteralPath $LocalFolder).Path.TrimEnd('\')
            $rootWithSep = $root + '\'
            $folderName = Split-Path -Leaf $root
            if (-not $folderName) { $folderName = $root }

            # ---------- 2. Collect files ----------
            $extFilter = @()
            if ($Extensions) {
                foreach ($e in (($Extensions -join ',') -split ',')) {
                    $t = $e.Trim().ToLowerInvariant()
                    if ($t) {
                        if (-not $t.StartsWith('.')) { $t = '.' + $t }
                        $extFilter += $t
                    }
                }
            }
            $allFiles = @(Get-ChildItem -LiteralPath $root -File -Recurse -ErrorAction SilentlyContinue |
                Where-Object { $extFilter.Count -eq 0 -or $extFilter -contains $_.Extension.ToLowerInvariant() } |
                Sort-Object FullName)
            if ($allFiles.Count -eq 0) {
                throw "Is folder me koi file nahi mili: $root"
            }

            $totalBytes = [long](($allFiles | Measure-Object Length -Sum).Sum)
            Write-Host ("Folder : {0}" -f $root)
            Write-Host ("Files  : {0} file(s), total {1}" -f $allFiles.Count, (Format-Size $totalBytes))
            Write-Host ''

            $tooBig = @($allFiles | Where-Object { $_.Length -gt $MaxFileBytes })
            if ($tooBig.Count -gt 0) {
                Write-Host 'Ye file(s) GitHub ki 100 MB per-file limit se badi hain:' -ForegroundColor Red
                foreach ($f in $tooBig) {
                    Write-Host ("  - {0} ({1})" -f $f.FullName, (Format-Size $f.Length)) -ForegroundColor Red
                }
                throw '100 MB se badi file normal git push se bhi upload nahi hoti. Use Git LFS or split the file.'
            }
            foreach ($f in @($allFiles | Where-Object { $_.Length -gt $WarnFileBytes })) {
                Write-Host ("Warning: {0} is {1} (>50 MB) - GitHub warning de sakta hai, upload phir bhi chalega." -f $f.Name, (Format-Size $f.Length)) -ForegroundColor Yellow
            }

            if ($DryRun) {
                Write-Host 'DRY RUN - kuch bhi upload nahi hoga. Ye files upload hongi:' -ForegroundColor Yellow
                $i = 0
                foreach ($f in $allFiles) {
                    $i++
                    $rel = $f.FullName.Substring($rootWithSep.Length).Replace('\', '/')
                    Write-Host ("  [{0}/{1}] {2}  ({3})" -f $i, $allFiles.Count, $rel, (Format-Size $f.Length))
                }
                Write-Host ''
                Write-Host 'Dry run complete. Bina -DryRun ke chalao to actually upload hoga.' -ForegroundColor Green
                break
            }

            # ---------- 3. Repo ----------
            if (-not $Repo) {
                Write-Host ''
                Write-Host 'GitHub repo batao (format: owner/repo, ya full URL paste karo).' -ForegroundColor Yellow
                Write-Host 'Example: myname/my-notes  ya  https://github.com/myname/my-notes'
                $Repo = Read-Host 'Repo'
            }
            $slug = Resolve-RepoSlug -Value $Repo
            if (-not $slug) { throw "Repo format galat hai: $Repo (sahi format: owner/repo)" }
            $slugParts = @($slug -split '/', 2)
            $owner = $slugParts[0]
            $repoName = $slugParts[1]
            $fullSlug = "$owner/$repoName"

            # ---------- 4. Target folder ----------
            if (-not ($isFirst -and $targetParamBound)) {
                Write-Host ''
                Write-Host 'Repo ke andar kis folder me upload karna hai? (khaali chhod do = repo root)' -ForegroundColor Yellow
                Write-Host 'Example: 7TH CLASS/SCIENCE   (folder wala GitHub URL bhi paste kar sakte ho)'
                $TargetFolder = Read-Host 'Target folder'
            }
            $target = ''
            $branchFromUrl = $null
            if ($TargetFolder) {
                $tf = Resolve-TargetFolder -Value $TargetFolder
                $target = $tf.Target
                $branchFromUrl = $tf.Branch
            }

            # ---------- 5. Token (asked only once, then remembered) ----------
            if (-not $Token) {
                Write-Host ''
                Write-Host 'GitHub Personal Access Token chahiye (us repo ke liye repo/Contents: Read and write).' -ForegroundColor Yellow
                Write-Host 'Token paste karo (screen pe dikhega nahi). Ye sirf ek hi baar poochha jayega:'
                $Token = Read-TokenFromUser
                if (Save-Token -Value $Token) {
                    Write-Host 'Token aapke PC pe encrypted save kar diya gaya - agli baar nahi poochhenge.' -ForegroundColor DarkGray
                }
            }

            # ---------- 6. Repo info ----------
            Write-Host ''
            Write-Host ("Repo connect ho raha hai: {0}" -f $fullSlug) -ForegroundColor Cyan
            $repoInfo = Invoke-GitHubApi -Method GET -Path ("/repos/{0}" -f $fullSlug) -Token $Token
            if (-not $iterBranch) {
                if ($branchFromUrl) { $iterBranch = $branchFromUrl }
                else { $iterBranch = $repoInfo.default_branch }
            }
            if (-not $iterBranch) { $iterBranch = 'main' }
            Write-Host ("Branch: {0}  |  Target folder: {1}" -f $iterBranch, $(if ($target) { $target } else { '(repo root)' }))

            # Prefer git push (single request, no API burst limits). API is the fallback / -UseApi.
            $useGit = ([bool](Get-Command git -ErrorAction SilentlyContinue)) -and (-not $UseApi)
            if ($useGit) {
                Write-Host 'Upload mode: git push (fast + reliable)' -ForegroundColor DarkCyan
                Invoke-GitUpload -FullSlug $fullSlug -Branch $iterBranch -Token $Token -Target $target -RootWithSep $rootWithSep -Files $allFiles -Message $iterMessage -FolderName $folderName
            } else {
            Write-Host 'Upload mode: GitHub API' -ForegroundColor DarkCyan

            # ---------- 7. Head commit / empty repo ----------
            $emptyRepo = $false
            $headSha = $null
            $headTreeSha = $null
            try {
                $ref = Invoke-GitHubApi -Method GET -Path ("/repos/{0}/git/ref/heads/{1}" -f $fullSlug, $iterBranch) -Token $Token
                $headSha = $ref.object.sha
                $headCommit = Invoke-GitHubApi -Method GET -Path ("/repos/{0}/git/commits/{1}" -f $fullSlug, $headSha) -Token $Token
                $headTreeSha = $headCommit.tree.sha
            } catch {
                $err = $script:LastApiError
                $errMsg = [string]$err.Message
                if ($errMsg -match 'empty') {
                    $emptyRepo = $true
                    Write-Host 'Repo abhi khaali hai (koi commit nahi). Pehla commit is script se banega.' -ForegroundColor Yellow
                } elseif ($err.Status -eq 404) {
                    $branchList = @()
                    try {
                        $branches = Invoke-GitHubApi -Method GET -Path ("/repos/{0}/branches?per_page=100" -f $fullSlug) -Token $Token
                        $branchList = @($branches | ForEach-Object { $_.name })
                    } catch { }
                    if ($branchList.Count -gt 0) {
                        throw ("Branch '{0}' nahi mila. Is repo me ye branches hain: {1}. -Branch ke saath sahi branch do." -f $iterBranch, ($branchList -join ', '))
                    }
                    throw ("Branch '{0}' nahi mila (repo: {1})." -f $iterBranch, $fullSlug)
                } else {
                    throw
                }
            }

            # ---------- 8. Existing tree (to skip unchanged files) ----------
            $existing = @{}
            if (-not $emptyRepo -and $headTreeSha) {
                try {
                    $tree = Invoke-GitHubApi -Method GET -Path ("/repos/{0}/git/trees/{1}?recursive=1" -f $fullSlug, $headTreeSha) -Token $Token
                    if (-not $tree.truncated) {
                        foreach ($item in @($tree.tree)) {
                            if ($item.type -eq 'blob') { $existing[$item.path] = $item.sha }
                        }
                    }
                } catch {
                    Write-Host 'Existing files ka list nahi mila; sab files upload hongi.' -ForegroundColor Yellow
                    $existing = @{}
                }
            }

            # ---------- 9. Upload blobs ----------
            $blobEntries = New-Object System.Collections.ArrayList
            $uploaded = 0
            $skipped = 0
            $idx = 0
            foreach ($f in $allFiles) {
                $idx++
                $rel = $f.FullName.Substring($rootWithSep.Length).Replace('\', '/')
                if ($target) { $remotePath = "$target/$rel" } else { $remotePath = $rel }

                $localSha = Get-GitBlobSha1 -Path $f.FullName
                if ($existing.ContainsKey($remotePath) -and $existing[$remotePath] -eq $localSha) {
                    $skipped++
                    Write-Host ("  [same] {0}" -f $remotePath) -ForegroundColor DarkGray
                    continue
                }

                Write-Host ("  [{0}/{1}] uploading {2} ({3}) ..." -f $idx, $allFiles.Count, $remotePath, (Format-Size $f.Length)) -NoNewline
                $bytes = [System.IO.File]::ReadAllBytes($f.FullName)
                $b64 = [Convert]::ToBase64String($bytes)
                $bytes = $null
                $blobJson = '{"content":"' + $b64 + '","encoding":"base64"}'
                $b64 = $null
                $blob = Invoke-GitHubApi -Method POST -Path ("/repos/{0}/git/blobs" -f $fullSlug) -Token $Token -Body $blobJson
                $blobJson = $null
                [void]$blobEntries.Add(@{
                    path = $remotePath
                    mode = '100644'
                    type = 'blob'
                    sha  = $blob.sha
                })
                $uploaded++
                Write-Host ' done' -ForegroundColor Green
                Start-Sleep -Milliseconds 700
            }

            Write-Host ''
            if ($uploaded -eq 0) {
                Write-Host ("Sab kuch already up to date hai ({0} file(s) same thi). Koi naya commit nahi bana." -f $skipped) -ForegroundColor Green
            } else {
                # ---------- 10. Create tree + commit + update branch ----------
                $commitMsg = $iterMessage
                if (-not $commitMsg) { $commitMsg = "Upload $uploaded file(s) from '$folderName'" }

                if ($emptyRepo) {
                    $newTree = Invoke-GitHubApi -Method POST -Path ("/repos/{0}/git/trees" -f $fullSlug) -Token $Token -Body @{ tree = $blobEntries }
                    $newCommit = Invoke-GitHubApi -Method POST -Path ("/repos/{0}/git/commits" -f $fullSlug) -Token $Token -Body @{
                        message = $commitMsg
                        tree    = $newTree.sha
                        parents = @()
                    }
                    [void](Invoke-GitHubApi -Method POST -Path ("/repos/{0}/git/refs" -f $fullSlug) -Token $Token -Body @{
                        ref = "refs/heads/$iterBranch"
                        sha = $newCommit.sha
                    })
                } else {
                    $newTree = Invoke-GitHubApi -Method POST -Path ("/repos/{0}/git/trees" -f $fullSlug) -Token $Token -Body @{
                        base_tree = $headTreeSha
                        tree      = $blobEntries
                    }
                    $newCommit = Invoke-GitHubApi -Method POST -Path ("/repos/{0}/git/commits" -f $fullSlug) -Token $Token -Body @{
                        message = $commitMsg
                        tree    = $newTree.sha
                        parents = @($headSha)
                    }
                    [void](Invoke-GitHubApi -Method PATCH -Path ("/repos/{0}/git/refs/heads/{1}" -f $fullSlug, $iterBranch) -Token $Token -Body @{
                        sha   = $newCommit.sha
                        force = $false
                    })
                }

                $urlPath = ((@($target -split '/') | Where-Object { $_ } | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/')
                $url = "https://github.com/$fullSlug/tree/$iterBranch"
                if ($urlPath) { $url += "/$urlPath" }
                Write-Host ("Done! {0} file(s) upload hue, {1} file(s) pehle se same thi (skip)." -f $uploaded, $skipped) -ForegroundColor Green
                Write-Host ("Commit: {0}" -f $newCommit.sha)
                Write-Host ("Dekho : {0}" -f $url) -ForegroundColor Cyan
            }
            Write-Host ''
            }
        } catch {
            $st = 0
            try { $st = [int]$script:LastApiError.Status } catch { }
            Write-Host ''
            Write-Host ("ERROR: {0}" -f $_.Exception.Message) -ForegroundColor Red
            if ($st -eq 401) {
                Write-Host 'Hint: Token galat ya expire ho gaya hai.' -ForegroundColor Yellow
                Remove-SavedToken
                $Token = $null
                Write-Host 'Saved token hata diya gaya. A dabao aur naya token paste karo.' -ForegroundColor Yellow
            } elseif ($st -eq 403) {
                Write-Host 'Hint: Token me us repo ke liye likhne ki permission nahi hai.' -ForegroundColor Yellow
                Write-Host '      Classic token use karo: https://github.com/settings/tokens/new -> "repo" checkbox tick karo -> Generate.' -ForegroundColor Yellow
                Write-Host '      Phir: Upload-ToGitHub.bat -ResetToken  se saved token hata ke naya paste karo.' -ForegroundColor Yellow
            } elseif ($st -eq 400) {
                Write-Host 'Hint: GitHub ne request block ki (abuse / rate limit - "Whoa there!"). 1-2 minute ruk ke A dabao aur dobara try karo.' -ForegroundColor Yellow
            } elseif ($st -eq 404) {
                Write-Host 'Hint: Repo ka naam galat hai ya token me us repo ka access nahi hai.' -ForegroundColor Yellow
            }
            if ($_.Exception.Message -match 'Internet/DNS|Network problem') {
                Write-Host 'Hint: Internet connection / DNS problem lag rahi hai. Wi-Fi/hotspot check karke thodi der baad A dabao.' -ForegroundColor Yellow
            }
            Write-Host 'Kuch samajh na aaye to README.md ka Troubleshooting section dekho.' -ForegroundColor DarkYellow
        }

        if ($DryRun) { break }

        if (-not (Read-ContinueChoice)) { break }
        $LocalFolder = $null
        $Repo = $null
    }
} catch {
    Write-Host ''
    Write-Host ("ERROR: {0}" -f $_.Exception.Message) -ForegroundColor Red
    Write-Host 'Kuch samajh na aaye to README.md ka Troubleshooting section dekho.' -ForegroundColor DarkYellow
    exit 1
}

Write-Host ''
Write-Host 'Bye!' -ForegroundColor Cyan
