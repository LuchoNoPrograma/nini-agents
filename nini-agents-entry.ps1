<#
Entry point of the installed nini-agents.cmd wrapper. `powershell -File` reads a
bare `--` as a parameter with an empty name and fails before the launcher runs,
so this script takes the raw arguments and passes them on as plain values.
Dot-sourced: the runtime modules call functions of the launcher, which must
live in the global scope as they do when it is started directly.
#>
$ErrorActionPreference = 'Stop'
$niniLauncher = Join-Path $PSScriptRoot 'nini-agents.ps1'
$global:LASTEXITCODE = 0
if (@($args) -contains '--') {
    $niniValues = [string[]]$args
    . $niniLauncher @niniValues
    $niniSucceeded = $?
} else {
    . $niniLauncher @args
    $niniSucceeded = $?
}
# An `exit` in a dot-sourced script only leaves that script: pass its code on.
if ($niniSucceeded) { exit 0 }
if ($LASTEXITCODE) { exit $LASTEXITCODE }
exit 1
