param([string]$Only = '*', [int]$Part = 1, [int]$Of = 1)

$ErrorActionPreference = 'Stop'
$kit = Split-Path -Parent $PSScriptRoot
$shell = (Get-Process -Id $PID).Path
$root = Join-Path ([IO.Path]::GetTempPath()) ('apply-patches-' + [guid]::NewGuid().ToString('N'))
$owner = Join-Path $root 'owner'
$agent = Join-Path $root 'agent'
$out = Join-Path $root 'out'
$utf8 = New-Object Text.UTF8Encoding $false
$eAcute = [string][char]0xE9
$script:failed = 0
$script:ran = 0
$script:seen = 0

function Invoke-Git([string]$Repo) {
    & git -C $Repo -c core.autocrlf=false -c core.protectNTFS=false @args
    if ($LASTEXITCODE -ne 0) { throw "git $args failed in $Repo" }
}

function Set-RepoFile([string]$Repo, [string]$Path, [string]$Text) {
    $full = Join-Path $Repo $Path
    New-Item -ItemType Directory -Force (Split-Path -Parent $full) | Out-Null
    [IO.File]::WriteAllText($full, $Text, $utf8)
}

function Set-Identity([string]$Repo, [string]$Email) {
    Invoke-Git $Repo config user.name Owner
    Invoke-Git $Repo config user.email $Email
    Invoke-Git $Repo config commit.gpgsign false
    Invoke-Git $Repo config core.autocrlf false
}

function Add-IndexEntry([string]$Path, [string]$Text) {
    $file = Join-Path $root 'blob.txt'
    [IO.File]::WriteAllText($file, $Text, $utf8)
    $blob = Invoke-Git $agent hash-object -w $file
    Invoke-Git $agent update-index --add --cacheinfo "100644,$blob,$Path"
}

function Test-Batch {
    param([string]$Name, [scriptblock]$Change, [string]$Expect, [switch]$Allow, [string]$Answer = 'APPLY', [string]$Email = 'owner@example.com')
    if ($Name -notlike $Only) { return }
    $script:seen++
    if (($script:seen % $Of) -ne ($Part % $Of)) { return }
    $script:ran++
    Invoke-Git $owner reset -q --hard $base
    Invoke-Git $agent checkout -q -f -B work $base
    Invoke-Git $agent clean -q -f -d -x
    Invoke-Git $agent config user.email $Email
    & $Change
    $batch = "case$($script:ran)-base-$($base.Substring(0, 12))"
    $dir = Join-Path $out $batch
    New-Item -ItemType Directory $dir | Out-Null
    Invoke-Git $agent format-patch -q --binary "$base..HEAD" -o $dir | Out-Null

    $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $owner '.agent-sandbox/scripts/apply-patches.ps1'), '-Batch', $batch)
    if ($Allow) { $arguments += '-AllowSandboxChanges' }
    $preference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $text = ($Answer | & $shell @arguments 2>&1 | Out-String)
    $code = $LASTEXITCODE
    $ErrorActionPreference = $preference

    $landed = (Invoke-Git $owner rev-parse HEAD) -ne $base
    $clean = -not (Invoke-Git $owner status --porcelain)
    $sameTree = (Invoke-Git $owner rev-parse 'HEAD^{tree}') -eq (Invoke-Git $agent rev-parse 'HEAD^{tree}')
    $leftovers = @(Invoke-Git $owner worktree list --porcelain | Where-Object { $_ -like 'worktree *' }).Count - 1
    $flat = $text -replace '\s+', ' '
    if ($Expect -eq 'applied') {
        $ok = $code -eq 0 -and $landed -and $sameTree
    }
    else {
        $ok = $code -ne 0 -and -not $landed -and $flat.Contains($Expect)
    }
    if ($ok -and $clean -and $leftovers -eq 0) {
        Write-Output "PASS  $Name"
    }
    else {
        $script:failed++
        Write-Output "FAIL  $Name (exit $code, landed $landed, clean $clean, leftover worktrees $leftovers), expected: $Expect"
        Write-Output $text
    }
}

New-Item -ItemType Directory $owner, $out | Out-Null
try {
    Invoke-Git $owner init -q -b main
    Set-Identity $owner 'owner@example.com'
    Set-RepoFile $owner 'README.md' "hello`n"
    Set-RepoFile $owner 'notes.txt' "name: notes`non: push`n"
    Set-RepoFile $owner 'logo.bin' "a$([char]0)b"
    Set-RepoFile $owner '.github/workflows/ci.yml' "name: ci`n"
    Set-RepoFile $owner 'infra/main.tf' "terraform`n"
    Set-RepoFile $owner 'agent-sandbox.allowlist.txt' "example.com`n"
    Set-RepoFile $owner 'agent-sandbox.psd1' "@{ OutDir = '$out'; WorkVolume = 'unused'; ProtectedPaths = @('infra/') }`n"
    foreach ($script in 'apply-patches.ps1') {
        Set-RepoFile $owner ".agent-sandbox/scripts/$script" ([IO.File]::ReadAllText((Join-Path $kit "scripts/$script")))
    }
    Invoke-Git $owner add .
    Invoke-Git $owner commit -q -m base
    $base = Invoke-Git $owner rev-parse HEAD
    & git clone -q $owner $agent
    if ($LASTEXITCODE -ne 0) { throw 'clone failed' }
    Set-Identity $agent 'owner@example.com'

    $protected = 'change the sandbox, its configuration or CI'
    $commit = { Invoke-Git $agent add -A; Invoke-Git $agent commit -q -m change }

    Test-Batch 'an ordinary change is applied' { Set-RepoFile $agent 'src/a.txt' "a`n"; & $commit } 'applied'
    Test-Batch 'an ordinary rename and a binary change are applied' {
        Invoke-Git $agent mv notes.txt moved.txt; Set-RepoFile $agent 'logo.bin' "c$([char]0)d"; & $commit
    } 'applied'
    Test-Batch 'nothing is applied without the typed confirmation' { Set-RepoFile $agent 'src/a.txt' "a`n"; & $commit } 'Nothing was applied' -Answer 'no'

    Test-Batch 'a new CI file is refused' { Set-RepoFile $agent '.github/workflows/a.yml' "a`n"; & $commit } $protected
    Test-Batch 'a new CI file is applied with -AllowSandboxChanges' { Set-RepoFile $agent '.github/workflows/a.yml' "a`n"; & $commit } 'applied' -Allow
    Test-Batch 'a file moved into CI is refused' { Invoke-Git $agent mv notes.txt .github/workflows/deploy.yml; & $commit } $protected
    Test-Batch 'a CI file moved away is refused' { Invoke-Git $agent mv .github/workflows/ci.yml ci.txt; & $commit } $protected
    Test-Batch 'the allowlist moved away is refused' { Invoke-Git $agent mv agent-sandbox.allowlist.txt old.txt; & $commit } $protected
    Test-Batch 'a CI file with an accent in its name is refused' { Set-RepoFile $agent ".github/workflows/d$eAcute.yml" "a`n"; & $commit } $protected
    Test-Batch 'an empty CI file is refused' { Set-RepoFile $agent '.github/workflows/empty.yml' ''; & $commit } $protected
    Test-Batch 'a binary CI file is refused' { Set-RepoFile $agent '.github/data.bin' "a$([char]0)b"; & $commit } $protected
    Test-Batch 'a mode change on a sandbox script is refused' {
        Invoke-Git $agent update-index --chmod=+x .agent-sandbox/scripts/apply-patches.ps1; Invoke-Git $agent commit -q -m change
    } $protected
    Test-Batch 'a CI folder in capitals is refused' { Add-IndexEntry '.GITHUB/workflows/a.yml' "a`n"; Invoke-Git $agent commit -q -m change } $protected
    Test-Batch 'a CI file added and removed again is refused' {
        Set-RepoFile $agent '.github/workflows/a.yml' "a`n"; & $commit
        Invoke-Git $agent rm -q .github/workflows/a.yml; Set-RepoFile $agent 'b.txt' "b`n"; & $commit
    } $protected
    Test-Batch 'a path the owner protected is refused' { Invoke-Git $agent mv notes.txt infra/extra.tf; & $commit } $protected
    Test-Batch 'a Windows short name is refused' { Add-IndexEntry 'AGENT-~1/scripts/apply-patches.ps1' "a`n"; Invoke-Git $agent commit -q -m change } 'Refusing.'

    Test-Batch 'a short name that matches nothing yet is refused' { Add-IndexEntry 'GITHUB~9/workflows/a.yml' "a`n"; Invoke-Git $agent commit -q -m change } 'look like Windows short names'
    Test-Batch 'a CI folder with a trailing dot is refused' { Add-IndexEntry '.github./workflows/a.yml' "a`n"; Invoke-Git $agent commit -q -m change } 'Refusing.'
    Test-Batch 'a file that replaces a protected folder is refused' {
        Invoke-Git $agent rm -q '-r' .github; Set-RepoFile $agent '.github' "x`n"; & $commit
    } $protected
    Test-Batch 'a similar name outside the protected folder is applied' { Set-RepoFile $agent '.github-notes.md' "a`n"; & $commit } 'applied'

    Test-Batch 'a hook file is refused even with -AllowSandboxChanges' {
        New-Item -ItemType Directory (Join-Path $agent '.husky') | Out-Null; Invoke-Git $agent mv notes.txt .husky/pre-commit; & $commit
    } 'Git metadata or hook paths' -Allow
    Test-Batch 'another author is refused' { Set-RepoFile $agent 'src/a.txt' "a`n"; & $commit } 'not authored with your Git email' -Email 'other@example.com'

    Write-Output "$($script:ran - $script:failed) of $($script:ran) passed"
    if ($script:ran -eq 0) { throw 'No test ran.' }
}
finally {
    Remove-Item -Recurse -Force $root -ErrorAction SilentlyContinue
}
if ($script:failed -gt 0) { exit 1 }
