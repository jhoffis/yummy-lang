# Kanban

<!-- The project board, kept by Neovim (:Kanban) and readable / editable by hand.
     "## Column" sections hold "### #id Title" tickets; "- key: value" lines are
     details and "> " lines notes. Code tickets match "TODO(#id)" comments. -->

## Backlog

## Todo

## Current

## Test

### #1 add gd and gr support
- type: task
- created: 2026-12-09
> Done by Claude on 2026-12-09, waiting for you to try it. New commands
> `yumc def FILE:LINE:COL` and `yumc refs FILE:LINE:COL`; `editor/yum.lua` maps
> them to gd and gr (copy it to ~/.config/nvim/ftplugin/yum.lua, not done for you).

### #2 add error line pos when the program crashes
- type: task
- created: 2026-12-09
> Done by Claude on 2026-12-09, waiting for you to try it. `yumc run` now shows
> `the program stopped: ... at file.yum:LINE (fn name)` for the zig target, and
> `target = c` programs print `file.yum line N: ...` themselves. See SPEC.md 10.1.

### #3 add debug support
- type: task
- created: 2026-12-09
> Done by Claude on 2026-12-09 for target = c, waiting for you to try it:
> `yumc debug` opens gdb/lldb and steps through the Yum source (SPEC.md 10.2).
> On the zig target the debugger still shows gen/main.zig with `// L<n>` tags.

## Done
