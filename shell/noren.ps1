# noren.nvim shell integration for PowerShell (pwsh 7 and Windows PowerShell 5.1).
#
# noren.nvim dot-sources this file through `-NoExit -Command`, after the user's
# profile, so it wins over a profile that turns on vi mode. It
#   - switches PSReadLine to Emacs mode (Neovim's own modes replace vi mode),
#   - marks the prompt with OSC 133 (A: prompt start, B: input start,
#     C: command start) so Neovim knows whether the shell is waiting for input,
#   - reports the current directory with OSC 7,
#   - Ctrl+Shift+F11 consumes the oldest query-*.json and answers
#     OSC 1337;noren-state;<base64 of UTF-8 JSON { id, line, cursor }>;
#     Ctrl+Shift+F12 consumes the oldest apply-*.json { line, cursor, execute }
#     in $env:NOREN_IO (line null: cursor only, cursor -1: end of line).
#     Cursors are UTF-16 indexes; execute accepts the successfully replaced line.

if (-not (Get-Module PSReadLine)) {
  return
}

Set-PSReadLineOption -EditMode Emacs

Set-PSReadLineKeyHandler -Chord Ctrl+Shift+F11 -Description 'noren: report the command line' -ScriptBlock {
  $file = [IO.Directory]::GetFiles($env:NOREN_IO, 'query-*.json') | Sort-Object | Select-Object -First 1
  if (-not $file) {
    return
  }
  $id = [IO.Path]::GetFileNameWithoutExtension($file).Substring(6)
  # A timed-out query may have been cancelled since GetFiles.
  try {
    [IO.File]::Move($file, "$file.claimed")
  } catch [IO.FileNotFoundException] {
    return
  }
  [IO.File]::Delete("$file.claimed")
  $line = $null
  $cursor = $null
  [Microsoft.PowerShell.PSConsoleReadLine]::GetBufferState([ref]$line, [ref]$cursor)
  $json = ConvertTo-Json -Compress -InputObject @{ id = $id; line = $line; cursor = $cursor }
  $payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
  [Console]::Write("$([char]27)]1337;noren-state;$payload$([char]7)")
}

Set-PSReadLineKeyHandler -Chord Ctrl+Shift+F12 -Description 'noren: replace the command line' -ScriptBlock {
  # Oldest first: names are zero-padded counters. Each press takes exactly one file.
  $ErrorActionPreference = 'Stop'
  $file = [IO.Directory]::GetFiles($env:NOREN_IO, 'apply-*.json') | Sort-Object | Select-Object -First 1
  if (-not $file) {
    return
  }
  # Claim atomically against Neovim cancelling a timed-out request.
  $claimed = "$file.claimed"
  try {
    [IO.File]::Move($file, $claimed)
  } catch [IO.FileNotFoundException] {
    return
  }
  # The claim stays until the line is replaced: Neovim sends its next key only after it is
  # gone, since pwsh on Unix garbles an escape sequence that arrives while a handler runs.
  try {
    $state = [IO.File]::ReadAllText($claimed, [Text.Encoding]::UTF8) | ConvertFrom-Json
    $line = $null
    $cursor = $null
    [Microsoft.PowerShell.PSConsoleReadLine]::GetBufferState([ref]$line, [ref]$cursor)
    if ($null -ne $state.line) {
      [Microsoft.PowerShell.PSConsoleReadLine]::Replace(0, $line.Length, $state.line)
      $line = $state.line
    }
    $target = if ($state.cursor -lt 0) { $line.Length } else { [Math]::Min($state.cursor, $line.Length) }
    [Microsoft.PowerShell.PSConsoleReadLine]::SetCursorPosition($target)
    if ($state.execute) {
      [Microsoft.PowerShell.PSConsoleReadLine]::AcceptLine()
    }
  } finally {
    [IO.File]::Delete($claimed)
  }
}

$global:__NorenPrompt = $function:prompt
# PSReadLine 2.0 (bundled with Windows PowerShell 5.1) has no lastRunStatus parameter.
$global:__NorenReadLineTakesStatus = $null -ne [Microsoft.PowerShell.PSConsoleReadLine].GetMethod(
  'ReadLine',
  [type[]]@([System.Management.Automation.Runspaces.Runspace], [System.Management.Automation.EngineIntrinsics], [System.Nullable[bool]])
)

function global:prompt {
  # Read the status of the user's last command before any statement here
  # resets it, then hand it to the user's prompt unchanged.
  $norenLastOk = $global:?
  # [PSConsoleReadLine]::InvokePrompt() repaints the prompt while a line is being
  # edited; that is not a new prompt.
  if (-not $global:__NorenReading) {
    [Console]::Write("$([char]27)]133;A$([char]7)")
  }
  if (-not $norenLastOk) {
    Write-Error -Message '' -ErrorAction Ignore
  }
  & $global:__NorenPrompt
}

function global:PSConsoleHostReadLine {
  $norenLastOk = $?
  $location = $ExecutionContext.SessionState.Path.CurrentLocation
  if ($location.Provider.Name -eq 'FileSystem') {
    # [uri]'/home/me' would be a relative URI; the constructor makes Unix paths file URIs.
    [Console]::Write("$([char]27)]7;$([uri]::new($location.ProviderPath).AbsoluteUri)$([char]7)")
  }
  [Console]::Write("$([char]27)]133;B$([char]7)")
  $global:__NorenReading = $true
  try {
    $line = if ($global:__NorenReadLineTakesStatus) {
      [Microsoft.PowerShell.PSConsoleReadLine]::ReadLine($Host.Runspace, $ExecutionContext, $norenLastOk)
    } else {
      [Microsoft.PowerShell.PSConsoleReadLine]::ReadLine($Host.Runspace, $ExecutionContext)
    }
  } finally {
    $global:__NorenReading = $false
  }
  [Console]::Write("$([char]27)]133;C$([char]7)")
  $line
}

[Console]::Write("$([char]27)]1337;noren-ready$([char]7)")
