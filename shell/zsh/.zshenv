# noren.nvim starts zsh with ZDOTDIR pointing here. Put the user's ZDOTDIR back first, so
# zsh reads the user's own .zprofile, .zshrc and .zlogin after this file, then load
# noren's integration, which finishes setting up once those have run.
if [[ -n $NOREN_ZDOTDIR ]]; then
  ZDOTDIR=$NOREN_ZDOTDIR
else
  unset ZDOTDIR
fi
unset NOREN_ZDOTDIR

[[ -r ${ZDOTDIR:-$HOME}/.zshenv ]] && source "${ZDOTDIR:-$HOME}/.zshenv"

if [[ -o interactive ]]; then
  source "${${(%):-%x}:A:h:h}/noren.zsh"
fi
