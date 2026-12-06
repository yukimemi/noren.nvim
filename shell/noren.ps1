# noren.nvim shell integration for PowerShell (pwsh 7 and Windows PowerShell 5.1).
#
# noren.nvim dot-sources this file through `-NoExit -Command`, after the user's
# profile, so it wins over a profile that turns on vi mode. It
#   - switches PSReadLine to Emacs mode (Neovim's own modes replace vi mode),
#   - marks the prompt with OSC 133 (A: prompt start, B: input start,
#     C: command start) so Neovim knows whether the shell is waiting for input,
#   - reports the current directory with OSC 7.

if (-not (Get-Module PSReadLine)) {
  return
}

Set-PSReadLineOption -EditMode Emacs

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
