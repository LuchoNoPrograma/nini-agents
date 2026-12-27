$script:RepoRoot = Split-Path -Parent $PSScriptRoot
$script:LauncherPath = Join-Path $script:RepoRoot 'nini-agents.ps1'

function New-OverlayScratch {
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ("mcli_overlay_" + [guid]::NewGuid().ToString('N'))
    $userHome = Join-Path $root 'home'
    $profiles = Join-Path $root 'profiles'
    $tools = Join-Path $root 'tools'
    New-Item -ItemType Directory -Force -Path $userHome, $profiles, (Join-Path $tools 'fixture') | Out-Null
    return [pscustomobject]@{ Root = $root; UserHome = $userHome; Profiles = $profiles; Tools = $tools }
}

function Write-OverlayAdapter {
    param($Scratch)
    $adapter = [ordered]@{
        schemaVersion = 2
        id = 'fixture'
        displayName = 'Fixture CLI'
        kind = 'cli'
        binary = [ordered]@{ windows = @('fixture.exe'); macos = @('fixture'); linux = @('fixture') }
        isolation = [ordered]@{
            strategy = 'accountOverlay'
            mode = 'foreground'
            env = [ordered]@{ FIXTURE_HOME = '{runtimeRoot}' }
            clearEnv = @('GLOBAL_FIXTURE_TOKEN')
        }
        account = [ordered]@{
            mechanism = 'fileOverlay'
            credentialFiles = @('auth.json')
            credentialPrecedence = @('auth.json')
            logoutScope = 'profile'
        }
        normalState = [ordered]@{
            root = [ordered]@{
                windows = '%USERPROFILE%\.fixture'
                macos = '$HOME/.fixture'
                linux = '$HOME/.fixture'
            }
            sharedPaths = @('config.toml', 'agents')
            sessionPaths = @('sessions', 'history.jsonl')
            filePaths = @('config.toml', 'history.jsonl')
            unsafePaths = @()
        }
        concurrency = [ordered]@{ level = 'multiWriter'; singletonScope = 'none' }
        support = [ordered]@{
            windows = [ordered]@{ level = 'supported'; reason = 'Fixture only.' }
            macos = [ordered]@{ level = 'supported'; reason = 'Fixture only.' }
            linux = [ordered]@{ level = 'supported'; reason = 'Fixture only.' }
        }
    }
    $adapter | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath (Join-Path $Scratch.Tools 'fixture\adapter.json') -Encoding UTF8
}

function Invoke-OverlayLauncher {
    param($Scratch, [string[]]$Arguments, [string]$Probe, [string]$Capture, [string]$Launcher = $script:LauncherPath)
    $environment = @{
        USERPROFILE = $Scratch.UserHome
        HOME = $Scratch.UserHome
        APPDATA = (Join-Path $Scratch.UserHome 'AppData\Roaming')
        LOCALAPPDATA = (Join-Path $Scratch.UserHome 'AppData\Local')
        MULTICLI_HOME = $Scratch.Profiles
        MULTICLI_TOOLS_DIR = $Scratch.Tools
        PATH = "$($Scratch.Profiles)\bin;$env:PATH"
    }
    if ($Probe) { $environment['MULTICLI_OVERRIDE_BINARY'] = $Probe }
    if ($Capture) { $environment['CAPTURE_OUTPUT'] = $Capture }
    $original = @{}
    foreach ($entry in $environment.GetEnumerator()) {
        $original[$entry.Key] = [Environment]::GetEnvironmentVariable($entry.Key, 'Process')
        [Environment]::SetEnvironmentVariable($entry.Key, $entry.Value, 'Process')
    }
    # Child stderr is captured output here, not an error of the test.
    $ErrorActionPreference = 'Continue'
    try {
        $output = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Launcher @Arguments 2>&1
        $exitCode = $LASTEXITCODE
    } finally {
        foreach ($name in $original.Keys) { [Environment]::SetEnvironmentVariable($name, $original[$name], 'Process') }
    }
    return [pscustomobject]@{ ExitCode = $exitCode; Output = ($output | Out-String) }
}

Describe 'schema-v2 account overlay on Windows' {
    It 'links documented Codex instructions rules and logs as shared normal state' {
        $scratch = New-OverlayScratch
        try {
            $codexTools = Join-Path $scratch.Tools 'codex'
            New-Item -ItemType Directory -Force -Path $codexTools | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'ai-tools\codex\adapter.json') -Destination (Join-Path $codexTools 'adapter.json')
            $codexHome = Join-Path $scratch.UserHome '.codex'
            $rules = Join-Path $codexHome 'rules'
            $log = Join-Path $codexHome 'log'
            New-Item -ItemType Directory -Force -Path $rules, $log | Out-Null
            Set-Content -LiteralPath (Join-Path $codexHome 'AGENTS.md') -Value 'global guidance' -Encoding ASCII
            Set-Content -LiteralPath (Join-Path $codexHome 'AGENTS.override.md') -Value 'global override' -Encoding ASCII
            Set-Content -LiteralPath (Join-Path $rules 'default.rules') -Value 'prefix_rule(pattern=["git", "status"], decision="allow")' -Encoding ASCII
            Set-Content -LiteralPath (Join-Path $log 'codex.log') -Value 'shared log' -Encoding ASCII
            $probe = Join-Path $scratch.Root 'noop.cmd'
            '@exit /b 0' | Set-Content -LiteralPath $probe -Encoding ASCII

            (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('new', 'codex/account-a', '--no-seed')).ExitCode | Should Be 0
            $result = Invoke-OverlayLauncher -Scratch $scratch -Arguments @('launch', 'codex/account-a') -Probe $probe

            if ($result.ExitCode -ne 0) { Write-Host $result.Output }
            $result.ExitCode | Should Be 0
            $runtimeRules = Join-Path $scratch.Profiles 'codex\account-a\.runtime\rules'
            $runtimeAgents = Join-Path $scratch.Profiles 'codex\account-a\.runtime\AGENTS.md'
            $runtimeAgentsOverride = Join-Path $scratch.Profiles 'codex\account-a\.runtime\AGENTS.override.md'
            $runtimeLog = Join-Path $scratch.Profiles 'codex\account-a\.runtime\log'
            (Test-Path -LiteralPath $runtimeRules -PathType Container) | Should Be $true
            (((Get-Item -LiteralPath $runtimeRules).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) | Should Be $true
            (Test-Path -LiteralPath $runtimeAgents -PathType Leaf) | Should Be $true
            (Test-Path -LiteralPath $runtimeAgentsOverride -PathType Leaf) | Should Be $true
            (Test-Path -LiteralPath $runtimeLog -PathType Container) | Should Be $true
            (((Get-Item -LiteralPath $runtimeLog).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) | Should Be $true
            (Get-Content -LiteralPath $runtimeAgents -Raw).Trim() | Should Be 'global guidance'
            (Get-Content -LiteralPath $runtimeAgentsOverride -Raw).Trim() | Should Be 'global override'
            (Get-Content -LiteralPath (Join-Path $runtimeRules 'default.rules') -Raw).Trim() | Should Be 'prefix_rule(pattern=["git", "status"], decision="allow")'
            (Get-Content -LiteralPath (Join-Path $runtimeLog 'codex.log') -Raw).Trim() | Should Be 'shared log'
            (Test-Path -LiteralPath (Join-Path $scratch.Profiles 'codex\account-a\auth\rules')) | Should Be $false
            (Test-Path -LiteralPath (Join-Path $scratch.Profiles 'codex\account-a\auth\AGENTS.md')) | Should Be $false
            (Test-Path -LiteralPath (Join-Path $scratch.Profiles 'codex\account-a\auth\AGENTS.override.md')) | Should Be $false
            (Test-Path -LiteralPath (Join-Path $scratch.Profiles 'codex\account-a\auth\log')) | Should Be $false
        } finally { Remove-Item -LiteralPath $scratch.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'uses the one-year token of a Claude profile, never an inherited one, except for login commands' {
        $scratch = New-OverlayScratch
        $inherited = $env:CLAUDE_CODE_OAUTH_TOKEN
        try {
            $claudeTools = Join-Path $scratch.Tools 'claude-cli'
            New-Item -ItemType Directory -Force -Path $claudeTools | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'ai-tools\claude-cli\adapter.json') -Destination (Join-Path $claudeTools 'adapter.json')
            $probe = Join-Path $scratch.Root 'probe.cmd'
            '@echo token=[%CLAUDE_CODE_OAUTH_TOKEN%]' | Set-Content -LiteralPath $probe -Encoding ASCII
            $env:CLAUDE_CODE_OAUTH_TOKEN = 'sk-ant-oat01-inherited'

            foreach ($case in @(@{ Name = 'overlay'; Extra = @() }, @{ Name = 'private'; Extra = @('--isolated') })) {
                $spec = "claude-cli/$($case.Name)"
                $tokenFile = Join-Path $scratch.Profiles "claude-cli\$($case.Name)\.oauth-token"
                (Invoke-OverlayLauncher -Scratch $scratch -Arguments (@('new', $spec, '--no-seed') + $case.Extra)).ExitCode | Should Be 0
                (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('launch', $spec) -Probe $probe).Output | Should Match 'token=\[\]'

                [IO.File]::WriteAllText($tokenFile, "sk-ant-oat01-own`n")
                (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('launch', $spec) -Probe $probe).Output | Should Match 'token=\[sk-ant-oat01-own\]'
                (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('exec', $spec, 'auth', 'status') -Probe $probe).Output | Should Match 'token=\[\]'
                $json = (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('list', '--json')).Output | ConvertFrom-Json
                ($json.data.profiles | Where-Object { $_.name -eq $case.Name }).hasAuthFile | Should Be $true

                [IO.File]::WriteAllText($tokenFile, 'broken value')
                $result = Invoke-OverlayLauncher -Scratch $scratch -Arguments @('launch', $spec) -Probe $probe
                $result.Output | Should Match 'token=\[\]'
                $result.Output | Should Match 'ignoring the invalid'
                $result.Output | Should Not Match 'broken value'
            }
        } finally {
            $env:CLAUDE_CODE_OAUTH_TOKEN = $inherited
            Remove-Item -LiteralPath $scratch.Root -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'passes arguments after -- through the installed entry point and keeps the exit code' {
        $scratch = New-OverlayScratch
        try {
            Write-OverlayAdapter -Scratch $scratch
            $entry = Join-Path $script:RepoRoot 'nini-agents-entry.ps1'
            $probe = Join-Path $scratch.Root 'probe.cmd'
            "@echo args=[%*]`r`n@exit /b 7" | Set-Content -LiteralPath $probe -Encoding ASCII
            (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('new', 'fixture/account-a', '--no-seed') -Launcher $entry).ExitCode | Should Be 0
            foreach ($command in @('launch', 'exec')) {
                $result = Invoke-OverlayLauncher -Scratch $scratch -Arguments @($command, 'fixture/account-a', '--', '-p', 'two words', '--json') -Probe $probe -Launcher $entry
                $result.Output | Should Match 'args=\[-p "two words" --json\]'
                $result.ExitCode | Should Be 7
            }
            $json = (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('--json', 'list') -Launcher $entry).Output | ConvertFrom-Json
            $json.data.count | Should Be 1
        } finally { Remove-Item -LiteralPath $scratch.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'creates stable profile metadata without copying normal state' {
        $scratch = New-OverlayScratch
        try {
            Write-OverlayAdapter -Scratch $scratch
            $result = Invoke-OverlayLauncher -Scratch $scratch -Arguments @('new', 'fixture/account-a', '--no-seed')
            $profile = Join-Path $scratch.Profiles 'fixture\account-a'

            if ($result.ExitCode -ne 0) { Write-Host $result.Output }
            $result.ExitCode | Should Be 0
            (Test-Path -LiteralPath (Join-Path $profile '.profile.json')) | Should Be $true
            (Test-Path -LiteralPath (Join-Path $profile 'auth') -PathType Container) | Should Be $true
            (Test-Path -LiteralPath (Join-Path $profile 'history.jsonl')) | Should Be $false
            $metadata = Get-Content -LiteralPath (Join-Path $profile '.profile.json') -Raw | ConvertFrom-Json
            $metadata.schemaVersion | Should Be 2
            $metadata.adapterId | Should Be 'fixture'
            ([guid]::Parse($metadata.profileId) -is [guid]) | Should Be $true
        } finally { Remove-Item -LiteralPath $scratch.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'treats legacy --shared as the schema-v2 default without creating a marker' {
        $scratch = New-OverlayScratch
        try {
            Write-OverlayAdapter -Scratch $scratch
            $result = Invoke-OverlayLauncher -Scratch $scratch -Arguments @('new', 'fixture/account-a', '--shared', '--no-seed')
            $profile = Join-Path $scratch.Profiles 'fixture\account-a'

            if ($result.ExitCode -ne 0) { Write-Host $result.Output }
            $result.ExitCode | Should Be 0
            (Test-Path -LiteralPath (Join-Path $profile '.profile.json')) | Should Be $true
            (Test-Path -LiteralPath (Join-Path $profile '.shared')) | Should Be $false
        } finally { Remove-Item -LiteralPath $scratch.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'rebuilds an existing runtime when the adapter shared root changes' {
        $scratch = New-OverlayScratch
        try {
            Write-OverlayAdapter -Scratch $scratch
            $oldRoot = Join-Path $scratch.UserHome '.fixture'
            New-Item -ItemType Directory -Force -Path $oldRoot | Out-Null
            Set-Content -LiteralPath (Join-Path $oldRoot 'config.toml') -Value 'old-root' -Encoding ASCII
            $probe = Join-Path $scratch.Root 'noop.cmd'
            '@exit /b 0' | Set-Content -LiteralPath $probe -Encoding ASCII
            (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('new', 'fixture/account-a', '--no-seed')).ExitCode | Should Be 0
            (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('launch', 'fixture/account-a') -Probe $probe).ExitCode | Should Be 0

            $newRoot = Join-Path $scratch.UserHome '.fixture-new'
            New-Item -ItemType Directory -Force -Path $newRoot | Out-Null
            Set-Content -LiteralPath (Join-Path $newRoot 'config.toml') -Value 'new-root' -Encoding ASCII
            $adapterPath = Join-Path $scratch.Tools 'fixture\adapter.json'
            $adapter = Get-Content -LiteralPath $adapterPath -Raw | ConvertFrom-Json
            $adapter.normalState.root.windows = '%USERPROFILE%\.fixture-new'
            $adapter | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $adapterPath -Encoding UTF8

            $result = Invoke-OverlayLauncher -Scratch $scratch -Arguments @('launch', 'fixture/account-a') -Probe $probe
            if ($result.ExitCode -ne 0) { Write-Host $result.Output }
            $result.ExitCode | Should Be 0
            (Get-Content -LiteralPath (Join-Path $scratch.Profiles 'fixture\account-a\.runtime\config.toml') -Raw).Trim() | Should Be 'new-root'
        } finally { Remove-Item -LiteralPath $scratch.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'shares normal state while credentials remain profile-local and inherited auth is cleared' {
        $scratch = New-OverlayScratch
        try {
            Write-OverlayAdapter -Scratch $scratch
            $shared = Join-Path $scratch.UserHome '.fixture'
            New-Item -ItemType Directory -Force -Path (Join-Path $shared 'sessions'), (Join-Path $shared 'agents') | Out-Null
            Set-Content -LiteralPath (Join-Path $shared 'history.jsonl') -Value 'shared-session' -Encoding ASCII
            Set-Content -LiteralPath (Join-Path $shared 'config.toml') -Value 'shared-config' -Encoding ASCII
            $probeScript = Join-Path $scratch.Root 'capture.ps1'
            $capture = Join-Path $scratch.Root 'capture.json'
            @'
@{
  runtime = $env:FIXTURE_HOME
  inherited = $env:GLOBAL_FIXTURE_TOKEN
  profile = $env:MULTICLI_PROFILE_ID
} | ConvertTo-Json | Set-Content -LiteralPath $env:CAPTURE_OUTPUT -Encoding UTF8
'@ | Set-Content -LiteralPath $probeScript -Encoding UTF8
            $probe = Join-Path $scratch.Root 'capture.cmd'
            "@powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$probeScript`"" | Set-Content -LiteralPath $probe -Encoding ASCII

            (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('new', 'fixture/account-a', '--no-seed')).ExitCode | Should Be 0
            (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('new', 'fixture/account-b', '--no-seed')).ExitCode | Should Be 0
            $env:GLOBAL_FIXTURE_TOKEN = 'wrong-account'
            $result = Invoke-OverlayLauncher -Scratch $scratch -Arguments @('launch', 'fixture/account-a') -Probe $probe -Capture $capture
            Remove-Item Env:GLOBAL_FIXTURE_TOKEN -ErrorAction SilentlyContinue

            if ($result.ExitCode -ne 0) { Write-Host $result.Output }
            $result.ExitCode | Should Be 0
            $captured = Get-Content -LiteralPath $capture -Raw | ConvertFrom-Json
            [string]::IsNullOrEmpty($captured.inherited) | Should Be $true
            (Get-Content -LiteralPath (Join-Path $captured.runtime 'history.jsonl') -Raw).Trim() | Should Be 'shared-session'
            Set-Content -LiteralPath (Join-Path $captured.runtime 'auth.json') -Value 'account-a' -Encoding ASCII
            (Get-Content -LiteralPath (Join-Path $scratch.Profiles 'fixture\account-a\auth\auth.json') -Raw).Trim() | Should Be 'account-a'
            [string]::IsNullOrEmpty((Get-Content -LiteralPath (Join-Path $scratch.Profiles 'fixture\account-b\auth\auth.json') -Raw)) | Should Be $true
        } finally { Remove-Item -LiteralPath $scratch.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'persists an atomically replaced profile credential after a foreground launch' {
        $scratch = New-OverlayScratch
        try {
            Write-OverlayAdapter -Scratch $scratch
            $probeScript = Join-Path $scratch.Root 'atomic-login.ps1'
            @'
$replacement = Join-Path $env:FIXTURE_HOME ('.auth.json.replacement.' + $PID)
[IO.File]::WriteAllText($replacement, '{"synthetic":"fresh-login"}')
Move-Item -LiteralPath $replacement -Destination (Join-Path $env:FIXTURE_HOME 'auth.json') -Force
'@ | Set-Content -LiteralPath $probeScript -Encoding UTF8
            $probe = Join-Path $scratch.Root 'atomic-login.cmd'
            "@powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$probeScript`"" | Set-Content -LiteralPath $probe -Encoding ASCII

            (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('new', 'fixture/account-a', '--no-seed')).ExitCode | Should Be 0
            $result = Invoke-OverlayLauncher -Scratch $scratch -Arguments @('launch', 'fixture/account-a') -Probe $probe

            if ($result.ExitCode -ne 0) { Write-Host $result.Output }
            $result.ExitCode | Should Be 0
            $profileAuth = Join-Path $scratch.Profiles 'fixture\account-a\auth\auth.json'
            $runtimeAuth = Join-Path $scratch.Profiles 'fixture\account-a\.runtime\auth.json'
            ((Get-Content -LiteralPath $profileAuth -Raw | ConvertFrom-Json).synthetic) | Should Be 'fresh-login'
            (Get-Item -LiteralPath $runtimeAuth).LinkType | Should Be 'HardLink'
            [IO.File]::WriteAllText($runtimeAuth, '{"synthetic":"same-file"}')
            ((Get-Content -LiteralPath $profileAuth -Raw | ConvertFrom-Json).synthetic) | Should Be 'same-file'
        } finally { Remove-Item -LiteralPath $scratch.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'persists a successful profile credential deletion as logout' {
        $scratch = New-OverlayScratch
        try {
            Write-OverlayAdapter -Scratch $scratch
            $probeScript = Join-Path $scratch.Root 'logout.ps1'
            "Remove-Item -LiteralPath (Join-Path `$env:FIXTURE_HOME 'auth.json') -Force" | Set-Content -LiteralPath $probeScript -Encoding UTF8
            $probe = Join-Path $scratch.Root 'logout.cmd'
            "@powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$probeScript`"" | Set-Content -LiteralPath $probe -Encoding ASCII
            (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('new', 'fixture/account-a', '--no-seed')).ExitCode | Should Be 0
            $profileAuth = Join-Path $scratch.Profiles 'fixture\account-a\auth\auth.json'
            $runtimeAuth = Join-Path $scratch.Profiles 'fixture\account-a\.runtime\auth.json'
            [IO.File]::WriteAllText($profileAuth, '{"synthetic":"signed-in"}')

            $result = Invoke-OverlayLauncher -Scratch $scratch -Arguments @('launch', 'fixture/account-a') -Probe $probe

            if ($result.ExitCode -ne 0) { Write-Host $result.Output }
            $result.ExitCode | Should Be 0
            (Get-Item -LiteralPath $profileAuth).Length | Should Be 0
            (Get-Item -LiteralPath $runtimeAuth).LinkType | Should Be 'HardLink'
            [IO.File]::WriteAllText($runtimeAuth, '{"synthetic":"same-file"}')
            ((Get-Content -LiteralPath $profileAuth -Raw | ConvertFrom-Json).synthetic) | Should Be 'same-file'
        } finally { Remove-Item -LiteralPath $scratch.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'reconciles profile credentials while preserving the child failure status' {
        $scratch = New-OverlayScratch
        try {
            Write-OverlayAdapter -Scratch $scratch
            $probeScript = Join-Path $scratch.Root 'atomic-failure.ps1'
            @'
$replacement = Join-Path $env:FIXTURE_HOME ('.auth.json.replacement.' + $PID)
[IO.File]::WriteAllText($replacement, '{"synthetic":"written-before-failure"}')
Move-Item -LiteralPath $replacement -Destination (Join-Path $env:FIXTURE_HOME 'auth.json') -Force
exit 37
'@ | Set-Content -LiteralPath $probeScript -Encoding UTF8
            $probe = Join-Path $scratch.Root 'atomic-failure.cmd'
            "@powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$probeScript`"" | Set-Content -LiteralPath $probe -Encoding ASCII
            (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('new', 'fixture/account-a', '--no-seed')).ExitCode | Should Be 0

            $result = Invoke-OverlayLauncher -Scratch $scratch -Arguments @('launch', 'fixture/account-a') -Probe $probe

            $result.ExitCode | Should Be 37
            $profileAuth = Join-Path $scratch.Profiles 'fixture\account-a\auth\auth.json'
            $runtimeAuth = Join-Path $scratch.Profiles 'fixture\account-a\.runtime\auth.json'
            ((Get-Content -LiteralPath $profileAuth -Raw | ConvertFrom-Json).synthetic) | Should Be 'written-before-failure'
            (Get-Item -LiteralPath $runtimeAuth).LinkType | Should Be 'HardLink'
        } finally { Remove-Item -LiteralPath $scratch.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'fails closed for an unexpected runtime credential hardlink' {
        $scratch = New-OverlayScratch
        try {
            Write-OverlayAdapter -Scratch $scratch
            $probe = Join-Path $scratch.Root 'noop.cmd'
            '@exit /b 0' | Set-Content -LiteralPath $probe -Encoding ASCII
            (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('new', 'fixture/account-a', '--no-seed')).ExitCode | Should Be 0
            (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('launch', 'fixture/account-a') -Probe $probe).ExitCode | Should Be 0
            $profileAuth = Join-Path $scratch.Profiles 'fixture\account-a\auth\auth.json'
            $runtimeAuth = Join-Path $scratch.Profiles 'fixture\account-a\.runtime\auth.json'
            $outside = Join-Path $scratch.Root 'outside-auth.json'
            [IO.File]::WriteAllText($profileAuth, '{"synthetic":"profile"}')
            [IO.File]::WriteAllText($outside, '{"synthetic":"outside"}')
            Remove-Item -LiteralPath $runtimeAuth -Force
            New-Item -ItemType HardLink -Path $runtimeAuth -Target $outside | Out-Null

            $result = Invoke-OverlayLauncher -Scratch $scratch -Arguments @('launch', 'fixture/account-a') -Probe $probe

            $result.ExitCode | Should Not Be 0
            $result.Output | Should Match 'runtime credential.*unexpected .*hardlink'
            ((Get-Content -LiteralPath $profileAuth -Raw | ConvertFrom-Json).synthetic) | Should Be 'profile'
            ((Get-Content -LiteralPath $outside -Raw | ConvertFrom-Json).synthetic) | Should Be 'outside'
        } finally { Remove-Item -LiteralPath $scratch.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'fails closed for an unexpected runtime credential directory' {
        $scratch = New-OverlayScratch
        try {
            Write-OverlayAdapter -Scratch $scratch
            $probe = Join-Path $scratch.Root 'noop.cmd'
            '@exit /b 0' | Set-Content -LiteralPath $probe -Encoding ASCII
            (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('new', 'fixture/account-a', '--no-seed')).ExitCode | Should Be 0
            (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('launch', 'fixture/account-a') -Probe $probe).ExitCode | Should Be 0
            $profileAuth = Join-Path $scratch.Profiles 'fixture\account-a\auth\auth.json'
            $runtimeAuth = Join-Path $scratch.Profiles 'fixture\account-a\.runtime\auth.json'
            [IO.File]::WriteAllText($profileAuth, '{"synthetic":"profile"}')
            Remove-Item -LiteralPath $runtimeAuth -Force
            New-Item -ItemType Directory -Path $runtimeAuth | Out-Null

            $result = Invoke-OverlayLauncher -Scratch $scratch -Arguments @('launch', 'fixture/account-a') -Probe $probe

            $result.ExitCode | Should Not Be 0
            $result.Output | Should Match 'runtime credential.*expected a regular file'
            ((Get-Content -LiteralPath $profileAuth -Raw | ConvertFrom-Json).synthetic) | Should Be 'profile'
            (Test-Path -LiteralPath $runtimeAuth -PathType Container) | Should Be $true
        } finally { Remove-Item -LiteralPath $scratch.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'shares one credential store across profiles while main auth remains profile-local' {
        $scratch = New-OverlayScratch
        try {
            Write-OverlayAdapter -Scratch $scratch
            $adapterPath = Join-Path $scratch.Tools 'fixture\adapter.json'
            $adapter = Get-Content -LiteralPath $adapterPath -Raw | ConvertFrom-Json
            $adapter | Add-Member -NotePropertyName sharedCredentialState -NotePropertyValue ([pscustomobject]@{
                root = '.shared/fixture/oauth'
                entries = @(
                    [pscustomobject]@{ path = '.credentials.json'; kind = 'jsonObjectFile' },
                    [pscustomobject]@{ path = 'oauth-locks'; kind = 'directory' }
                )
                legacyMigration = 'preserveInactive'
            })
            $adapter.normalState | Add-Member -NotePropertyName runtimePaths -NotePropertyValue @('cache', 'version.json')
            $adapter | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $adapterPath -Encoding UTF8
            $probe = Join-Path $scratch.Root 'noop.cmd'
            '@exit /b 0' | Set-Content -LiteralPath $probe -Encoding ASCII

            (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('new', 'fixture/account-a', '--no-seed')).ExitCode | Should Be 0
            (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('new', 'fixture/account-b', '--no-seed')).ExitCode | Should Be 0
            (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('launch', 'fixture/account-a') -Probe $probe).ExitCode | Should Be 0
            (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('launch', 'fixture/account-b') -Probe $probe).ExitCode | Should Be 0

            $store = Join-Path $scratch.Profiles '.shared\fixture\oauth'
            $runtimeA = Join-Path $scratch.Profiles 'fixture\account-a\.runtime'
            $runtimeB = Join-Path $scratch.Profiles 'fixture\account-b\.runtime'
            (Get-Content -LiteralPath (Join-Path $store '.credentials.json') -Raw).Trim() | Should Be '{}'
            (Test-Path -LiteralPath (Join-Path $store 'oauth-locks') -PathType Container) | Should Be $true
            (Get-Item -LiteralPath (Join-Path $runtimeA '.credentials.json')).LinkType | Should Be 'HardLink'
            (Get-Item -LiteralPath (Join-Path $runtimeB '.credentials.json')).LinkType | Should Be 'HardLink'
            (((Get-Item -LiteralPath (Join-Path $runtimeA 'oauth-locks')).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) | Should Be $true
            (((Get-Item -LiteralPath (Join-Path $runtimeB 'oauth-locks')).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) | Should Be $true

            Set-Content -LiteralPath (Join-Path $runtimeA '.credentials.json') -Value '{"synthetic":"shared"}' -Encoding ASCII
            ((Get-Content -LiteralPath (Join-Path $runtimeB '.credentials.json') -Raw | ConvertFrom-Json).synthetic) | Should Be 'shared'
            Set-Content -LiteralPath (Join-Path $runtimeA 'auth.json') -Value 'account-a' -Encoding ASCII
            [string]::IsNullOrEmpty((Get-Content -LiteralPath (Join-Path $runtimeB 'auth.json') -Raw)) | Should Be $true
            @(Get-Content -LiteralPath (Join-Path $runtimeA '.runtime-manifest')) | Should Contain '.credentials.json'
            @(Get-Content -LiteralPath (Join-Path $runtimeA '.runtime-manifest')) | Should Contain 'oauth-locks'
            New-Item -ItemType Directory -Force -Path (Join-Path $runtimeA 'cache\nested') | Out-Null
            Set-Content -LiteralPath (Join-Path $runtimeA 'cache\nested\item') -Value 'generated' -Encoding ASCII
            Set-Content -LiteralPath (Join-Path $runtimeA 'version.json') -Value 'generated' -Encoding ASCII
            $doctor = Invoke-OverlayLauncher -Scratch $scratch -Arguments @('doctor', '--deep') -Probe $probe
            $doctor.ExitCode | Should Be 0
            $doctor.Output | Should Not Match 'wrong target'
            $doctor.Output | Should Not Match 'unexpected runtime file'

            $outsideLocks = Join-Path $scratch.Root 'outside-oauth-locks'
            New-Item -ItemType Directory -Force -Path $outsideLocks | Out-Null
            Remove-Item -LiteralPath (Join-Path $store 'oauth-locks') -Force
            New-Item -ItemType Junction -Path (Join-Path $store 'oauth-locks') -Target $outsideLocks | Out-Null
            $replaced = Invoke-OverlayLauncher -Scratch $scratch -Arguments @('launch', 'fixture/account-a') -Probe $probe
            $replaced.ExitCode | Should Not Be 0
            $replaced.Output | Should Match 'shared credential store component.*is a link'
        } finally { Remove-Item -LiteralPath $scratch.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'launches a legacy file-overlay profile whole-root without migrating its credential' {
        $scratch = New-OverlayScratch
        try {
            Write-OverlayAdapter -Scratch $scratch
            $adapterPath = Join-Path $scratch.Tools 'fixture\adapter.json'
            $adapter = Get-Content -LiteralPath $adapterPath -Raw | ConvertFrom-Json
            $adapter.isolation | Add-Member -NotePropertyName args -NotePropertyValue @('-c', 'sqlite_home="{sharedStateRoot}"')
            $adapter | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $adapterPath -Encoding UTF8
            $profile = Join-Path $scratch.Profiles 'fixture\legacy'
            New-Item -ItemType Directory -Force -Path $profile | Out-Null
            $credential = Join-Path $profile 'auth.json'
            Set-Content -LiteralPath $credential -Value '{"fixtureCredential":"unchanged"}' -Encoding ASCII
            $credentialHash = (Get-FileHash -LiteralPath $credential -Algorithm SHA256).Hash

            $probeScript = Join-Path $scratch.Root 'capture-legacy.ps1'
            $capture = Join-Path $scratch.Root 'capture-legacy.json'
            @'
@{
  runtime = $env:FIXTURE_HOME
  inherited = $env:GLOBAL_FIXTURE_TOKEN
  profile = $env:MULTICLI_PROFILE_ID
  args = @($args)
} | ConvertTo-Json | Set-Content -LiteralPath $env:CAPTURE_OUTPUT -Encoding UTF8
'@ | Set-Content -LiteralPath $probeScript -Encoding UTF8
            $probe = Join-Path $scratch.Root 'capture-legacy.cmd'
            "@powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$probeScript`" %*" | Set-Content -LiteralPath $probe -Encoding ASCII

            $env:GLOBAL_FIXTURE_TOKEN = 'wrong-account-secret'
            $env:MULTICLI_PROFILE_ID = 'stale-schema-v2-id'
            $result = Invoke-OverlayLauncher -Scratch $scratch -Arguments @('launch', 'fixture/legacy') -Probe $probe -Capture $capture
            Remove-Item Env:GLOBAL_FIXTURE_TOKEN -ErrorAction SilentlyContinue
            Remove-Item Env:MULTICLI_PROFILE_ID -ErrorAction SilentlyContinue

            if ($result.ExitCode -ne 0) { Write-Host $result.Output }
            $result.ExitCode | Should Be 0
            $result.Output | Should Match 'legacy whole-root'
            $captured = Get-Content -LiteralPath $capture -Raw | ConvertFrom-Json
            $captured.runtime | Should Be $profile
            [string]::IsNullOrEmpty($captured.inherited) | Should Be $true
            [string]::IsNullOrEmpty($captured.profile) | Should Be $true
            $capturedArgs = @($captured.args)
            $capturedArgs.Count | Should Be 2
            $capturedArgs[0] | Should Be '-c'
            $capturedArgs[1] | Should Be "sqlite_home=`"$profile`""
            (Get-FileHash -LiteralPath $credential -Algorithm SHA256).Hash | Should Be $credentialHash
            (Test-Path -LiteralPath (Join-Path $profile '.profile.json')) | Should Be $false
            (Test-Path -LiteralPath (Join-Path $profile '.runtime')) | Should Be $false
            (Test-Path -LiteralPath (Join-Path $profile 'auth')) | Should Be $false
        } finally {
            Remove-Item Env:GLOBAL_FIXTURE_TOKEN -ErrorAction SilentlyContinue
            Remove-Item Env:MULTICLI_PROFILE_ID -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $scratch.Root -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'keeps legacy whole-root compatibility closed for process-secret adapters' {
        $scratch = New-OverlayScratch
        try {
            Write-OverlayAdapter -Scratch $scratch
            $adapterPath = Join-Path $scratch.Tools 'fixture\adapter.json'
            $adapter = Get-Content -LiteralPath $adapterPath -Raw | ConvertFrom-Json
            $adapter.account.mechanism = 'processSecret'
            $adapter.account.credentialFiles = @()
            $adapter.account.credentialPrecedence = @('FIXTURE_TOKEN')
            $adapter.account.logoutScope = 'process'
            $adapter.account | Add-Member -NotePropertyName secret -NotePropertyValue ([pscustomobject]@{ environmentVariable = 'FIXTURE_TOKEN' }) -Force
            $adapter | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $adapterPath -Encoding UTF8

            $profile = Join-Path $scratch.Profiles 'fixture\legacy-secret'
            New-Item -ItemType Directory -Force -Path $profile | Out-Null
            $probe = Join-Path $scratch.Root 'noop.cmd'
            '@exit /b 0' | Set-Content -LiteralPath $probe -Encoding ASCII
            $capture = Join-Path $scratch.Root 'must-not-exist.json'

            $result = Invoke-OverlayLauncher -Scratch $scratch -Arguments @('launch', 'fixture/legacy-secret') -Probe $probe -Capture $capture

            $result.ExitCode | Should Not Be 0
            $result.Output | Should Match 'missing schema-v2 metadata'
            (Test-Path -LiteralPath $capture) | Should Be $false
            (Test-Path -LiteralPath (Join-Path $profile '.profile.json')) | Should Be $false
            (Test-Path -LiteralPath (Join-Path $profile '.runtime')) | Should Be $false
            (Test-Path -LiteralPath (Join-Path $profile 'auth')) | Should Be $false
        } finally {
            Remove-Item -LiteralPath $scratch.Root -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'keeps a used traversal path closed on the lightweight launch path' {
        $scratch = New-OverlayScratch
        try {
            Write-OverlayAdapter -Scratch $scratch
            $probe = Join-Path $scratch.Root 'noop.cmd'
            '@exit /b 0' | Set-Content -LiteralPath $probe -Encoding ASCII
            (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('new', 'fixture/account-a', '--no-seed')).ExitCode | Should Be 0
            (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('launch', 'fixture/account-a') -Probe $probe).ExitCode | Should Be 0

            $adapterPath = Join-Path $scratch.Tools 'fixture\adapter.json'
            $adapter = Get-Content -LiteralPath $adapterPath -Raw | ConvertFrom-Json
            $adapter.normalState.sharedPaths = @('../outside')
            $adapter.normalState.filePaths = @()
            $adapter | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $adapterPath -Encoding UTF8

            $result = Invoke-OverlayLauncher -Scratch $scratch -Arguments @('launch', 'fixture/account-a') -Probe $probe

            $result.ExitCode | Should Not Be 0
            $result.Output | Should Match "unsafe shared state path '../outside'"
            (Test-Path -LiteralPath (Join-Path $scratch.UserHome 'outside')) | Should Be $false
        } finally { Remove-Item -LiteralPath $scratch.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }


    It 'rejects credential and shared-state overlap on the lightweight launch path' {
        $scratch = New-OverlayScratch
        try {
            Write-OverlayAdapter -Scratch $scratch
            $probe = Join-Path $scratch.Root 'noop.cmd'
            '@exit /b 0' | Set-Content -LiteralPath $probe -Encoding ASCII
            (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('new', 'fixture/account-a', '--no-seed')).ExitCode | Should Be 0

            $adapterPath = Join-Path $scratch.Tools 'fixture\adapter.json'
            $adapter = Get-Content -LiteralPath $adapterPath -Raw | ConvertFrom-Json
            $adapter.account.credentialFiles = @('collision/auth.json')
            $adapter.normalState.sharedPaths = @('collision')
            $adapter.normalState.sessionPaths = @()
            $adapter.normalState.filePaths = @()
            $adapter | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $adapterPath -Encoding UTF8

            $result = Invoke-OverlayLauncher -Scratch $scratch -Arguments @('launch', 'fixture/account-a') -Probe $probe

            $result.ExitCode | Should Not Be 0
            $result.Output | Should Match "credential path 'collision/auth.json' overlaps shared path 'collision'"
            (Test-Path -LiteralPath (Join-Path $scratch.UserHome '.fixture\collision')) | Should Be $false
        } finally { Remove-Item -LiteralPath $scratch.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }


    It 'rejects unknown placeholders in enforced arguments on the lightweight launch path' {
        $scratch = New-OverlayScratch
        try {
            Write-OverlayAdapter -Scratch $scratch
            $probe = Join-Path $scratch.Root 'noop.cmd'
            '@exit /b 0' | Set-Content -LiteralPath $probe -Encoding ASCII
            (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('new', 'fixture/account-a', '--no-seed')).ExitCode | Should Be 0

            $adapterPath = Join-Path $scratch.Tools 'fixture\adapter.json'
            $adapter = Get-Content -LiteralPath $adapterPath -Raw | ConvertFrom-Json
            $adapter.isolation | Add-Member -NotePropertyName args -NotePropertyValue @('--state={outsideRoot}')
            $adapter | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $adapterPath -Encoding UTF8

            $result = Invoke-OverlayLauncher -Scratch $scratch -Arguments @('launch', 'fixture/account-a') -Probe $probe

            $result.ExitCode | Should Not Be 0
            $result.Output | Should Match "unknown placeholder '{outsideRoot}'"
        } finally { Remove-Item -LiteralPath $scratch.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

# Exercise the public MCP entrypoint with the production Codex adapter and a
# synthetic vendor. No OS keyring or real account is read by these tests.
function New-McpOverlayFixture {
    $scratch = New-OverlayScratch
    New-Item -ItemType Directory -Force -Path (Join-Path $scratch.Tools 'codex') | Out-Null
    Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'ai-tools\codex\adapter.json') -Destination (Join-Path $scratch.Tools 'codex\adapter.json')
    $probeScript = Join-Path $scratch.Root 'mcp-probe.ps1'
    @'
$options = @{}
$command = @()
for ($i = 0; $i -lt $args.Count; $i++) {
    if ($args[$i] -eq '-c') {
        $i++
        $pair = ([string]$args[$i]) -split '=', 2
        $options[$pair[0]] = $pair[1].Trim('"')
    } else { $command += $args[$i] }
}
@{ home = $env:CODEX_HOME; options = $options; command = $command } |
    ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $env:CAPTURE_OUTPUT -Encoding UTF8
if ($options['mcp_oauth_credentials_store'] -ne 'file') { exit 91 }
if ($options['cli_auth_credentials_store'] -ne 'file') { exit 92 }
$credential = Join-Path $env:CODEX_HOME '.credentials.json'
if ($command.Count -gt 1 -and $command[1] -eq 'login') {
    Set-Content -LiteralPath $credential -Value '{"figma":{"synthetic":true}}' -Encoding ASCII
    [Console]::Out.WriteLine('login complete')
} elseif ($command.Count -gt 2 -and $command[1] -eq 'get' -and $command[2] -eq 'missing') {
    [Console]::Error.WriteLine('server not found')
    exit 23
} else {
    if (-not (Test-Path -LiteralPath $credential)) { exit 93 }
    $state = Get-Content -LiteralPath $credential -Raw | ConvertFrom-Json
    if (-not $state.figma.synthetic) { exit 93 }
    [Console]::Out.WriteLine('authorized')
}
'@ | Set-Content -LiteralPath $probeScript -Encoding ASCII
    $probe = Join-Path $scratch.Root 'mcp-probe.cmd'
    "@powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$probeScript`" %*" | Set-Content -LiteralPath $probe -Encoding ASCII
    $scratch | Add-Member -NotePropertyName Probe -NotePropertyValue $probe
    $scratch | Add-Member -NotePropertyName Capture -NotePropertyValue (Join-Path $scratch.Root 'mcp-capture.json')
    (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('new', 'codex/account-a', '--no-seed')).ExitCode | Should Be 0
    return $scratch
}

Describe 'Codex MCP commands through the profile runtime on Windows' {
    It 'retains MCP login across restarts and another account without sharing primary auth' {
        $scratch = New-McpOverlayFixture
        try {
            $primary = Join-Path $scratch.Profiles 'codex\account-a\auth\auth.json'
            Set-Content -LiteralPath $primary -Value '{"synthetic":"primary-account-a"}' -Encoding ASCII
            $primaryHash = (Get-FileHash -LiteralPath $primary -Algorithm SHA256).Hash
            $result = Invoke-OverlayLauncher -Scratch $scratch -Arguments @('mcp', 'codex/account-a', 'login', 'figma', '--scopes', 'scope-a,scope-b') -Probe $scratch.Probe -Capture $scratch.Capture
            $result.ExitCode | Should Be 0
            $result.Output.Trim() | Should Be 'login complete'
            $capture = Get-Content -LiteralPath $scratch.Capture -Raw | ConvertFrom-Json
            ($capture.command -join '|') | Should Be 'mcp|login|figma|--scopes|scope-a,scope-b'
            $capture.options.mcp_oauth_credentials_store | Should Be 'file'
            $capture.home | Should Be (Join-Path $scratch.Profiles 'codex\account-a\.runtime')
            (Get-FileHash -LiteralPath $primary -Algorithm SHA256).Hash | Should Be $primaryHash
            (Test-Path -LiteralPath (Join-Path $scratch.UserHome '.codex\.credentials.json')) | Should Be $false

            $result = Invoke-OverlayLauncher -Scratch $scratch -Arguments @('launch', 'codex/account-a') -Probe $scratch.Probe -Capture $scratch.Capture
            $result.ExitCode | Should Be 0
            $result.Output | Should Match 'authorized'
            (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('new', 'codex/account-b', '--no-seed')).ExitCode | Should Be 0
            $result = Invoke-OverlayLauncher -Scratch $scratch -Arguments @('mcp', 'codex/account-b', '--', 'list', '--json') -Probe $scratch.Probe -Capture $scratch.Capture
            $result.ExitCode | Should Be 0
            $result.Output.Trim() | Should Be 'authorized'
            $capture = Get-Content -LiteralPath $scratch.Capture -Raw | ConvertFrom-Json
            ($capture.command -join '|') | Should Be 'mcp|list|--json'
            $shared = Get-Content -LiteralPath (Join-Path $scratch.Profiles '.shared\codex\mcp\.credentials.json') -Raw | ConvertFrom-Json
            $shared.figma.synthetic | Should Be $true
            (Get-Item -LiteralPath (Join-Path $scratch.Profiles 'codex\account-b\auth\auth.json')).Length | Should Be 0
        } finally { Remove-Item -LiteralPath $scratch.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'preserves the enforced file policy against user credential overrides' {
        $scratch = New-McpOverlayFixture
        try {
            $result = Invoke-OverlayLauncher -Scratch $scratch -Arguments @('mcp', 'codex/account-a', 'login', 'figma', '-c', 'mcp_oauth_credentials_store="keyring"') -Probe $scratch.Probe -Capture $scratch.Capture
            $result.ExitCode | Should Be 0
            $capture = Get-Content -LiteralPath $scratch.Capture -Raw | ConvertFrom-Json
            $capture.options.mcp_oauth_credentials_store | Should Be 'file'
            $capture.options.sqlite_home | Should Be (Join-Path $scratch.UserHome '.codex')
        } finally { Remove-Item -LiteralPath $scratch.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'propagates MCP child errors and exit codes' {
        $scratch = New-McpOverlayFixture
        try {
            $result = Invoke-OverlayLauncher -Scratch $scratch -Arguments @('mcp', 'codex/account-a', 'get', 'missing') -Probe $scratch.Probe -Capture $scratch.Capture
            $result.ExitCode | Should Be 23
            $result.Output | Should Match 'server not found'
            $result.Output | Should Not Match 'Launching'
        } finally { Remove-Item -LiteralPath $scratch.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'rejects missing MCP arguments and unsupported tools before the child starts' {
        $scratch = New-McpOverlayFixture
        try {
            foreach ($arguments in @(@('mcp'), @('mcp', 'codex/account-a', '--'), @('mcp', 'fixture/account-a', 'list'))) {
                $result = Invoke-OverlayLauncher -Scratch $scratch -Arguments $arguments -Probe $scratch.Probe -Capture $scratch.Capture
                $result.ExitCode | Should Be 1
                $result.Output | Should Match 'Usage:|requires a Codex profile'
            }
            (Test-Path -LiteralPath $scratch.Capture) | Should Be $false
        } finally { Remove-Item -LiteralPath $scratch.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'keeps isolated MCP authorizations out of the shared account store' {
        $scratch = New-McpOverlayFixture
        try {
            (Invoke-OverlayLauncher -Scratch $scratch -Arguments @('new', 'codex/private', '--isolated', '--no-seed')).ExitCode | Should Be 0
            $result = Invoke-OverlayLauncher -Scratch $scratch -Arguments @('mcp', 'codex/private', 'login', 'figma') -Probe $scratch.Probe -Capture $scratch.Capture
            $result.ExitCode | Should Be 0
            $result = Invoke-OverlayLauncher -Scratch $scratch -Arguments @('launch', 'codex/private') -Probe $scratch.Probe -Capture $scratch.Capture
            $result.ExitCode | Should Be 0
            $result.Output | Should Match 'authorized'
            (Test-Path -LiteralPath (Join-Path $scratch.Profiles '.shared\codex\mcp\.credentials.json')) | Should Be $false
            $result = Invoke-OverlayLauncher -Scratch $scratch -Arguments @('mcp', 'codex/account-a', 'list') -Probe $scratch.Probe -Capture $scratch.Capture
            $result.ExitCode | Should Be 93
        } finally { Remove-Item -LiteralPath $scratch.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }
}
