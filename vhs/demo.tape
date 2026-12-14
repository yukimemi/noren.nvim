Output demo.gif
Require nvim
Set Shell "bash"
Set FontFamily "DejaVu Sans Mono"
Set FontSize 20
Set Width 760
Set Height 340
Set Padding 14
Set Framerate 20
Set CursorBlink false
Set TypingSpeed 85ms

Hide
Type 'nvim -u "$NOREN_DEMO_REPO/vhs/init.lua" -i NONE'
Enter
Wait+Screen /Ready: open a terminal/
Show
Sleep 500ms

Type ":Noren"
Sleep 600ms
Enter
Wait+Screen /Terminal: Bash ready/
Sleep 900ms
Type "echo hello world"
Wait+Screen /Terminal: command typed/
Sleep 900ms

Escape
Wait+Screen /Esc: Normal mode/
Sleep 900ms
Type "Fh"
Wait+Screen /Fh: cursor on hello/
Sleep 1100ms
Type "dw"
Wait+Screen /dw: edit in overlay/
Sleep 1600ms

Enter
Wait+Screen /Enter: command ran/
Sleep 2200ms
