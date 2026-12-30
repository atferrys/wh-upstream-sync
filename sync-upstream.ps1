[CmdletBinding()]
param(
    [string]$ConfigPath = "sync-upstream.config.ps1"
)

$ErrorActionPreference = "Stop"

if((Resolve-Path ".").Path -eq $PSScriptRoot) {
    throw "The Sync script must be run from the mod repo root, not from the sync script directory!"
}

if(-not (Test-Path $ConfigPath)) {
    throw "Upstream Sync Config file not found: $ConfigPath"
}

$cfg = . (Resolve-Path $ConfigPath).Path

if(-not $cfg -or [string]::IsNullOrWhiteSpace($cfg.LocalSourceFile)) {
    throw "Upstream Sync Config must specify LocalSourceFile."
}

$LocalSourceFile = ($cfg.LocalSourceFile -replace '\\', '/').TrimStart('/')

$UpstreamUrl = "https://github.com/ramensoftware/windhawk-mods"
$UpstreamRepoDir = Join-Path $PSScriptRoot "windhawk-mods"
$UpstreamSourceFile = "mods/$LocalSourceFile"

function Get-GitFileContentAtCommit {

    param(
        [Parameter(Mandatory = $true)][string]$CommitHash,
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string]$RepoRoot = (Get-Location).Path
    )

    $normalizedFilePath = ($FilePath -replace '\\', '/').TrimStart('/')

    # Verify that the file exists in the given commit
    git -C $RepoRoot cat-file -e "${CommitHash}:${normalizedFilePath}" 2>$null

    if($LASTEXITCODE -ne 0) {
        return $null
    }

    # Read commit file cleanly without stupid formatting
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = "git"
    $psi.Arguments = "show `"${CommitHash}:${normalizedFilePath}`""
    $psi.WorkingDirectory = $RepoRoot
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true

    $proc = [System.Diagnostics.Process]::Start($psi)
    $content = $proc.StandardOutput.ReadToEnd()
    $proc.WaitForExit()

    if($proc.ExitCode -ne 0) {
        throw "Failed to read '$normalizedFilePath' at commit $CommitHash."
    }

    return $content

}

$EmbedPattern = '(?m)^[ \t]*@(?<path>[^\r\n,]+?)(?:,[ \t]*[^\r\n]*)?[ \t]*\r?$'

function Expand-FileEmbeds {

    param(
        [Parameter(Mandatory = $true)][string]$Content,
        [Parameter(Mandatory = $true)][string]$CommitHash,
        [string]$RepoRoot = (Get-Location).Path
    )

    return [regex]::Replace($Content, $EmbedPattern, {

        param($match)

        $embedPath = $match.Groups['path'].Value.Trim()
        $embedContent = Get-GitFileContentAtCommit -CommitHash $CommitHash -FilePath $embedPath -RepoRoot $RepoRoot

        if($null -eq $embedContent) {
            Write-Warning "Embed target '$embedPath' not found at commit $CommitHash. Not expanding."
            return $match.Value
        }

        # Strip a single trailing newline so block comments don't gain an extra blank line
        return ($embedContent -replace '(\r?\n)$', '')

    })

}

# Ensure we are inside a git repo
$repoRoot = (git rev-parse --show-toplevel 2>$null)

if($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($repoRoot)) {
    throw "Current directory is not a Git repository."
}

$repoRoot = $repoRoot.Trim()

# Clone upstream mods repo or force pull if already present
if(Test-Path (Join-Path $UpstreamRepoDir ".git")) {

    Write-Host "Updating existing '$UpstreamRepoDir' repository..."
    git -C $UpstreamRepoDir pull --force

    if($LASTEXITCODE -ne 0) {
        throw "git pull --force failed."
    }

} else {

    Write-Host "Cloning '$UpstreamUrl'..."
    git clone --depth 1 --filter=blob:none --single-branch $UpstreamUrl $UpstreamRepoDir

    if($LASTEXITCODE -ne 0) {
        throw "git clone failed."
    }

}

# Get the unix timestamp of the latest commit of the upstream source file in windhawk-mods
$latestUpstreamRaw = git -C $UpstreamRepoDir log -1 --format="%ct" -- $UpstreamSourceFile
[long]$latestUpstreamTimestamp = if([string]::IsNullOrWhiteSpace($latestUpstreamRaw)) { 0 } else { [long]$latestUpstreamRaw.Trim() }

Write-Host "Latest upstream commit timestamp for '$UpstreamSourceFile': $latestUpstreamTimestamp"

# Auto-discover tracked files (mod source + any embedded files)
$trackedFiles = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
[void]$trackedFiles.Add($LocalSourceFile)

$headSource = Get-GitFileContentAtCommit -CommitHash "HEAD" -FilePath $LocalSourceFile -RepoRoot $repoRoot

if($headSource) {
    foreach($m in [regex]::Matches($headSource, $EmbedPattern)) {
        [void]$trackedFiles.Add($m.Groups['path'].Value.Trim())
    }
}

$logArgs = @("log", "--reverse", "--format=%H|%ct|%cI", "--") + @($trackedFiles)
$localLogLines = git -C $repoRoot @logArgs

if(-not $localLogLines) {
    Write-Host "No local commits found for tracked files."
    exit 0
}

$commitsToSync = foreach($line in $localLogLines) {

    if([string]::IsNullOrWhiteSpace($line)) {
        continue
    }

    $parts = $line -split '\|', 3
    [long]$ts = [long]$parts[1]

    if($ts -gt $latestUpstreamTimestamp) {
        [PSCustomObject]@{
            Hash      = $parts[0]
            Timestamp = $ts
            IsoDate   = $parts[2]
        }
    }

}

if(-not $commitsToSync) {
    Write-Host "No local commits newer than upstream found."
    exit 0
}

$targetFullPath = Join-Path (Join-Path $repoRoot $UpstreamRepoDir) $UpstreamSourceFile
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)
$replacements = $cfg.Replacements

try {

    foreach($commit in $commitsToSync) {

        $sourceContent = Get-GitFileContentAtCommit -CommitHash $commit.Hash -FilePath $LocalSourceFile -RepoRoot $repoRoot

        if($null -eq $sourceContent) {
            Write-Warning "Skipping $($commit.Hash): '$LocalSourceFile' does not exist in this commit."
            continue
        }

        # Expand embedded files via @FILENAME
        $mergedContent = Expand-FileEmbeds -Content $sourceContent -CommitHash $commit.Hash -RepoRoot $repoRoot

        # Apply custom replacement functions set in the config script
        if($replacements) {

            foreach($entry in $replacements.GetEnumerator()) {

                $needle = [string]$entry.Key
                $handler = $entry.Value

                if(-not $mergedContent.Contains($needle)) {
                    continue
                }

                $ctx = [PSCustomObject]@{
                    Needle   = $needle
                    Content  = $mergedContent
                    Commit   = $commit
                    RepoRoot = $repoRoot
                }

                $replacement = & $handler $ctx

                if($null -ne $replacement) {
                    $mergedContent = $mergedContent.Replace($needle, [string]$replacement)
                }

            }

        }

        $targetDir = Split-Path -Parent $targetFullPath

        if(-not (Test-Path $targetDir)) {
            New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
        }

        [System.IO.File]::WriteAllText($targetFullPath, $mergedContent, $utf8NoBom)

        git -C $UpstreamRepoDir add $UpstreamSourceFile

        if($LASTEXITCODE -ne 0) {
            throw "git add failed for commit $($commit.Hash)."
        }

        # Skip committing if the file matches what is already in windhawk-mods
        git -C $UpstreamRepoDir diff --cached --quiet

        if($LASTEXITCODE -eq 0) {
            Write-Host "Skipping $($commit.Hash) ($($commit.IsoDate)): no resulting changes in '$UpstreamSourceFile'."
            continue
        }

        $commitMessage = (git -C $repoRoot log -1 --format="%B" $commit.Hash) -join "`n"
        $tempMsgFile = [System.IO.Path]::GetTempFileName()

        try {

            [System.IO.File]::WriteAllText($tempMsgFile, $commitMessage, $utf8NoBom)

            # Use original commit date and time
            $env:GIT_AUTHOR_DATE = $commit.IsoDate
            $env:GIT_COMMITTER_DATE = $commit.IsoDate

            git -C $UpstreamRepoDir commit -F $tempMsgFile

            if($LASTEXITCODE -ne 0) {
                throw "git commit failed for local commit $($commit.Hash)."
            }

            Write-Host "Committed $($commit.Hash) -> '$UpstreamSourceFile' ($($commit.IsoDate))"

        } finally {
            Remove-Item -Path $tempMsgFile -Force -ErrorAction SilentlyContinue
        }

    }
    
} finally {
    Remove-Item Env:GIT_AUTHOR_DATE -ErrorAction SilentlyContinue
    Remove-Item Env:GIT_COMMITTER_DATE -ErrorAction SilentlyContinue
}