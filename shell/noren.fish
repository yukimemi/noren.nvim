# noren.nvim shell integration for fish (4.3 or newer).
# Loaded after config.fish via --init-command. Fish already emits OSC 133 A/B/C.
set -l release (string split . -- $version)
if test $release[1] -lt 4; or begin; test $release[1] -eq 4; and test $release[2] -lt 3; end
    return
end

# Shadow any universal vi-mode setting in this process only.
set -g fish_key_bindings fish_default_key_bindings
set -g fish_bind_mode default

function __noren_prompt --on-event fish_prompt
    printf '\e]7;file://%s\a' (string escape --style=url -- "$PWD")
end

# Claim the oldest request by renaming it, as in the other shell integrations.
function __noren_claim --argument-names kind
    set -l files "$NOREN_IO/$kind-"*.req
    set -q files[1]; or return 1
    set -l claimed "$files[1].claimed"
    command mv -- "$files[1]" "$claimed" 2>/dev/null; or return 1
    printf '%s\n' "$claimed"
end

function __noren_query
    set -l claimed (__noren_claim query); or return
    command rm -f -- "$claimed"
    set -l id (string replace -r '^.*/query-([0-9]+)\.req\.claimed$' '$1' -- "$claimed")
    # Remove exactly the newline commandline prints, not newlines in the buffer.
    set -l buffer (commandline --current-buffer | string collect -N)
    set -l parts (string split -r -m 1 \n -- "$buffer")
    printf '\e]1337;noren-state;%s\a' (printf '%s\n%s\n%s' "$id" (commandline --cursor) "$parts[1]" | base64 | tr -d '\n')
end

function __noren_apply
    set -l claimed (__noren_claim apply); or return
    set -l request (string collect -N < "$claimed")
    or begin
        command rm -f -- "$claimed"
        return 1
    end
    set -l parts (string split -m 2 \n -- "$request")
    set -l cursor "$parts[1]"
    if test "$parts[2]" = 1
        commandline --replace -- "$parts[3]"
        or begin
            command rm -f -- "$claimed"
            return 1
        end
    end
    if test "$cursor" -lt 0
        set -l buffer (commandline --current-buffer | string collect -N)
        set cursor (math (string length -- "$buffer") - 1)
    end
    # Fish clamps positive positions to the command line length.
    commandline --cursor -- "$cursor"
    or begin
        command rm -f -- "$claimed"
        return 1
    end
    command mv -- "$claimed" "$claimed.applied"
end

bind \e\[23\;6~ __noren_query
bind \e\[24\;6~ __noren_apply
printf '\e]1337;noren-ready;utf-32\a'
