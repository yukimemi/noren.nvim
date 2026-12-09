# noren.nvim shell integration for PowerShell (pwsh 7 and Windows PowerShell 5.1).
#
# noren.nvim dot-sources this file through `-NoExit -Command`, after the user's
# profile, so it wins over a profile that turns on vi mode. It
#   - switches PSReadLine to Emacs mode (Neovim's own modes replace vi mode),
#   - marks the prompt with OSC 133 (A: prompt start, B: input start,
#     C: command start) so Neovim knows whether the shell is waiting for input,
#   - reports the current directory with OSC 7,
#   - lets Neovim read and replace the command line through request files in
#     $env:NOREN_IO, each claimed by renaming it:
#       Ctrl+Shift+F11 takes the oldest query-<id>.req and answers
#         OSC 1337;noren-state;<base64 of UTF-8 "<id>\n<cursor>\n<line>">;
#       Ctrl+Shift+F12 takes the oldest apply-<id>.req, UTF-8
#         "<cursor>\n<has line 0|1>\n<line>", replaces the line (when given) and moves
#         the cursor (-1: end of line).
#         On success, renames the claim to apply-<id>.req.claimed.applied.
#     Cursors are UTF-16 indexes, as PSReadLine counts; OSC 1337;noren-ready;utf-16 says
#     so. No JSON cmdlets: their first use can take over a second on a cold machine.
#     The same protocol is spoken by noren.bash, noren.zsh and noren.fish.

if (-not (Get-Module PSReadLine)) {
  return
}

Set-PSReadLineOption -EditMode Emacs

# Claims the oldest request of `kind` (names are zero-padded counters) by renaming it, so a
# request Neovim cancels after a timeout is never taken. Returns the claimed path or $null.
function global:__NorenClaim([string]$kind) {
  $files = [IO.Directory]::GetFiles($env:NOREN_IO, "$kind-*.req")
  if ($files.Length -eq 0) {
    return $null
  }
  [Array]::Sort($files)
  $claimed = "$($files[0]).claimed"
  try {
    [IO.File]::Move($files[0], $claimed)
  } catch [IO.FileNotFoundException] {
    return $null
  }
  $claimed
}

Set-PSReadLineKeyHandler -Chord Ctrl+Shift+F11 -Description 'noren: report the command line' -ScriptBlock {
  $claimed = __NorenClaim query
  if (-not $claimed) {
    return
  }
  [IO.File]::Delete($claimed)
  $id = [IO.Path]::GetFileName($claimed).Split('-.'.ToCharArray())[1]
  $line = $null
  $cursor = $null
  [Microsoft.PowerShell.PSConsoleReadLine]::GetBufferState([ref]$line, [ref]$cursor)
  $payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("$id`n$cursor`n$line"))
  [Console]::Write("$([char]27)]1337;noren-state;$payload$([char]7)")
}

Set-PSReadLineKeyHandler -Chord Ctrl+Shift+F12 -Description 'noren: replace the command line' -ScriptBlock {
  $claimed = __NorenClaim apply
  if (-not $claimed) {
    return
  }
  # A successful rename confirms the edit and releases the claim in one operation.
  # pwsh on Unix garbles an escape sequence that arrives while a handler runs.
  try {
    $request = [IO.File]::ReadAllText($claimed, [Text.Encoding]::UTF8).Split([char[]]@([char]10), 3)
    $line = $null
    $cursor = $null
    [Microsoft.PowerShell.PSConsoleReadLine]::GetBufferState([ref]$line, [ref]$cursor)
    if ($request[1] -eq '1') {
      [Microsoft.PowerShell.PSConsoleReadLine]::Replace(0, $line.Length, $request[2])
      $line = $request[2]
    }
    $target = [int]$request[0]
    $target = if ($target -lt 0) { $line.Length } else { [Math]::Min($target, $line.Length) }
    [Microsoft.PowerShell.PSConsoleReadLine]::SetCursorPosition($target)
    [IO.File]::Move($claimed, "$claimed.applied")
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
  if ($PSVersionTable.PSEdition -eq 'Core' -and -not $IsWindows) {
    # On Unix, PSReadLine reads the terminal's cursor report from stdin before
    # reading keys. A key sent after B can otherwise be mistaken for that report.
    # Prime .NET's cursor cache before B, and restore it after the OSC write.
    $left = [Console]::CursorLeft
    $top = [Console]::CursorTop
    [Console]::Write("$([char]27)]133;B$([char]7)")
    [Console]::SetCursorPosition($left, $top)
  } else {
    [Console]::Write("$([char]27)]133;B$([char]7)")
  }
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

[Console]::Write("$([char]27)]1337;noren-ready;utf-16$([char]7)")
