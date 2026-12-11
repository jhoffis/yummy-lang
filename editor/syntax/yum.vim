" Syntax colours for Yum (.yum) in Vim and Neovim.
" Copy to ~/.config/nvim/syntax/yum.vim (see editor/yum.lua for the filetype).
if exists("b:current_syntax")
  finish
endif

syn keyword yumKeyword if else unless while for in match return break continue import extern law given explicit main
syn keyword yumKeyword and or not orelse xor
syn keyword yumStructure struct enum union type
syn keyword yumType int float bool str void never i8 i16 i32 i64 u8 u16 u32 u64
syn keyword yumConstant true false null
syn keyword yumBuiltin print assert len min max abs sqrt sin cos tan ln exp floor ceil round rand factorial pi tau append insert remove pop clear reverse sort
syn match yumBuiltin "\<contains\>"
syn keyword yumBuiltin starts_with ends_with find slice split join trim upper lower replace repeat to_int to_float
syn keyword yumBuiltin read_file write_file append_file delete_file file_exists list_folder make_folder delete_folder open_file open_folder

syn match yumNumber "\<\d[0-9_]*\(\.\d\+\)\?\>"
syn match yumNumber "\<0x\x\+\>"
syn region yumString start=+"+ skip=+\\.+ end=+"+ oneline
syn match yumTypeName "\<\u\w*\>"
syn match yumFunction "\<\h\w*\ze\s*("
syn match yumOperator ":=\|::\|=>\|\.\."

" prose for the AI: a `| text` line, or `| text` after code on the same line
syn match yumProse "^\s*|.*$" contains=yumTick
syn match yumProse "\s\zs|\s.*$" contains=yumTick
syn match yumTick "`[^`]*`" contained
" a hint and a mood
syn match yumHint "^\s*§.*$"
syn match yumMood "^\s*\~\s*\h\w*\s*:.*$"

syn match yumComment "\(^\|\s\)\zs//.*$" contains=@Spell
syn region yumComment start="/\*" end="\*/" contains=@Spell

hi def link yumKeyword Keyword
hi def link yumStructure Structure
hi def link yumType Type
hi def link yumTypeName Type
hi def link yumConstant Constant
hi def link yumBuiltin Function
hi def link yumFunction Function
hi def link yumNumber Number
hi def link yumString String
hi def link yumOperator Operator
hi def link yumProse Special
hi def link yumTick Identifier
hi def link yumHint SpecialComment
hi def link yumMood PreProc
hi def link yumComment Comment

let b:current_syntax = "yum"
