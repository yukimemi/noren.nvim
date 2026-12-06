# noren.nvim shell integration for bash (4.4 or newer).
#
# noren.nvim starts bash with `--rcfile` pointing here, in place of the system and user
# rc files, so this sources them first and then
#   - switches readline to Emacs mode (Neovim's own modes replace vi mode),
#   - marks the prompt with OSC 133 (A: prompt start, B: input start, at the end of PS1,
#     C: command start, in PS0) so Neovim knows whether bash is waiting for input,
#   - reports the current directory with OSC 7,
#   - lets Neovim read and replace the command line (the protocol shell/noren.ps1
#     describes): Ctrl+Shift+F11 reports it, Ctrl+Shift+F12 applies a queued request.
#     Cursor positions are READLINE_POINT's: characters since bash 5.0, bytes before.

[ -r /etc/bash.bashrc ] && . /etc/bash.bashrc
[ -r ~/.bashrc ] && . ~/.bashrc

if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  return 0
fi

if ((BASH_VERSINFO[0] >= 5)); then
  __noren_unit=utf-32
else
  __noren_unit=utf-8
fi

set -o emacs

__noren_urlencode() {
  local LC_ALL=C s=$1 out= c i
  for ((i = 0; i < ${#s}; i++)); do
    c=${s:i:1}
    case $c in
      [A-Za-z0-9/._~-]) out+=$c ;;
      *) printf -v c '%%%02X' "'$c"; out+=$c ;;
    esac
  done
  printf '%s' "$out"
}

__noren_prompt() {
  local status=$?
  printf '\e]133;A\a\e]7;file://%s%s\a' "${HOSTNAME:-}" "$(__noren_urlencode "$PWD")"
  # A prompt framework may rebuild PS1 on every prompt, after the user's rc ran.
  [[ $PS1 == *'133;B'* ]] || PS1+='\[\e]133;B\a\]'
  return "$status"
}

# Last, so a framework's PROMPT_COMMAND has built PS1 before B is added to it.
if [[ $(declare -p PROMPT_COMMAND 2>/dev/null) == "declare -a"* ]]; then
  PROMPT_COMMAND+=(__noren_prompt)
else
  PROMPT_COMMAND="${PROMPT_COMMAND:+$PROMPT_COMMAND$'\n'}__noren_prompt"
fi
PS0+='\e]133;C\a'

# Claims the oldest request of kind $1 (names are zero-padded counters) by renaming it, so
# a request Neovim cancels after a timeout is never taken. Sets REPLY to the claimed path.
__noren_claim() {
  local files=("$NOREN_IO/$1-"*.req)
  [[ -e ${files[0]} ]] || return 1
  REPLY="${files[0]}.claimed"
  command mv -- "${files[0]}" "$REPLY" 2>/dev/null
}

# Length of $1 in __noren_unit.
__noren_len() {
  if [[ $__noren_unit == utf-8 ]]; then
    local LC_ALL=C
  fi
  REPLY=${#1}
}

__noren_query() {
  __noren_claim query || return 0
  command rm -f -- "$REPLY"
  local id=${REPLY##*/query-}
  id=${id%%.*}
  printf '\e]1337;noren-state;%s\a' \
    "$(printf '%s\n%s\n%s' "$id" "$READLINE_POINT" "$READLINE_LINE" | base64 | tr -d '\n')"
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
  if [[ ${request%%$'\n'*} == 1 ]]; then
    READLINE_LINE=${request#*$'\n'}
  fi
  __noren_len "$READLINE_LINE"
  if ((cursor < 0 || cursor > REPLY)); then
    cursor=$REPLY
  fi
  READLINE_POINT=$cursor
  command mv -- "$claimed" "$claimed.applied"
}

bind -x '"\e[23;6~": __noren_query'
bind -x '"\e[24;6~": __noren_apply'

printf '\e]1337;noren-ready;%s\a' "$__noren_unit"
