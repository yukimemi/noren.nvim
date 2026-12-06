# noren.nvim shell integration for zsh (5.3 or newer).
#
# Loaded from shell/zsh/.zshenv (noren.nvim's ZDOTDIR) before the user's .zshrc, so the
# setup that .zshrc could undo (vi mode, key bindings) waits for the first prompt. Then it
#   - switches ZLE to Emacs mode (Neovim's own modes replace vi mode),
#   - marks the prompt with OSC 133 (A: prompt start, in precmd; B: input start, when
#     ZLE starts a line; C: command start, in preexec) so Neovim knows whether zsh is
#     waiting for input,
#   - reports the current directory with OSC 7,
#   - lets Neovim read and replace the command line (the protocol shell/noren.ps1
#     describes): Ctrl+Shift+F11 reports it, Ctrl+Shift+F12 applies a queued request.
#     Cursor positions are $CURSOR's: characters.

autoload -Uz add-zsh-hook add-zle-hook-widget

__noren_urlencode() {
  emulate -L zsh
  # Byte by byte: in the C locale $s[i] is a byte, not a character.
  local LC_ALL=C s=$1 out= c
  local -i i
  for (( i = 1; i <= $#s; i++ )); do
    c=$s[i]
    if [[ $c == [A-Za-z0-9/._~-] ]]; then
      out+=$c
    else
      printf -v c '%%%02X' "'$c"
      out+=$c
    fi
  done
  print -rn -- $out
}

__noren_precmd() {
  print -n "\e]133;A\a\e]7;file://${HOST}$(__noren_urlencode $PWD)\a"
}

__noren_preexec() {
  print -n '\e]133;C\a'
}

__noren_line_init() {
  print -n '\e]133;B\a'
}

# Claims the oldest request of kind $1 (names are zero-padded counters) by renaming it, so
# a request Neovim cancels after a timeout is never taken. Sets REPLY to the claimed path.
__noren_claim() {
  local -a files=($NOREN_IO/$1-*.req(N))
  (( $#files )) || return 1
  REPLY=$files[1].claimed
  command mv -- $files[1] $REPLY 2>/dev/null
}

__noren_query() {
  __noren_claim query || return 0
  command rm -f -- $REPLY
  local id=${${REPLY:t}#query-}
  id=${id%%.*}
  print -n "\e]1337;noren-state;$(print -rn -- "$id"$'\n'"$CURSOR"$'\n'"$BUFFER" | base64 | tr -d '\n')\a"
}

__noren_apply() {
  __noren_claim apply || return 0
  local claimed=$REPLY request cursor
  # Preserve trailing newlines while checking whether reading the request succeeded.
  if ! request=$(command cat -- "$claimed" && printf '.'); then
    command rm -f -- "$claimed"
    return 1
  fi
  request=${request%.}
  cursor=${request%%$'\n'*}
  request=${request#*$'\n'}
  [[ ${request%%$'\n'*} == 1 ]] && BUFFER=${request#*$'\n'}
  (( cursor < 0 || cursor > $#BUFFER )) && cursor=$#BUFFER
  CURSOR=$cursor
  command mv -- "$claimed" "$claimed.applied"
}

# After the user's .zshrc: runs once, at the first prompt.
__noren_init() {
  add-zsh-hook -d precmd __noren_init
  bindkey -e
  zle -N __noren_query
  zle -N __noren_apply
  bindkey -M emacs '\e[23;6~' __noren_query
  bindkey -M emacs '\e[24;6~' __noren_apply
  add-zle-hook-widget line-init __noren_line_init
  add-zsh-hook preexec __noren_preexec
  add-zsh-hook precmd __noren_precmd
  print -n '\e]1337;noren-ready;utf-32\a'
  __noren_precmd
}

add-zsh-hook precmd __noren_init
