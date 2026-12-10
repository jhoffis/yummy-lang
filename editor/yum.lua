-- gd and gr for Yum files in Neovim, on top of `yumc def` and `yumc refs`.
--
-- To use it, copy this file to ~/.config/nvim/ftplugin/yum.lua (and, for colours,
-- editor/syntax/yum.vim to ~/.config/nvim/syntax/yum.vim) and tell Neovim
-- that *.yum files are Yum (in init.lua):
--
--   vim.filetype.add({ extension = { yum = "yum" } })
--
-- `yumc` must be on your PATH, or set vim.g.yumc to its full path.
--
--   gd   go to the declaration of the name under the cursor
--   gr   list every use of it in the quickfix window

local function ask(command)
  local yumc = vim.g.yumc or "yumc"
  local file = vim.fn.expand("%:p")
  -- yumc reads .yumconfig from the folder it runs in: the nearest one above the file
  local found = vim.fs.find(".yumconfig", { upward = true, path = vim.fs.dirname(file) })[1]
  local dir = found and vim.fs.dirname(found) or vim.fs.dirname(file)
  local pos = vim.api.nvim_win_get_cursor(0)
  local place = string.format("%s:%d:%d", file, pos[1], pos[2] + 1)
  local result = vim.system({ yumc, command, place }, { cwd = dir, text = true, env = { NO_COLOR = "1" } }):wait()
  if result.code ~= 0 then
    local message = vim.trim((result.stderr or "") .. (result.stdout or ""))
    vim.notify(message ~= "" and message or ("yumc " .. command .. " found nothing"), vim.log.levels.WARN)
    return nil, dir
  end
  local items = {}
  for line in (result.stdout or ""):gmatch("[^\n]+") do
    local path, lnum, col, text = line:match("^(.-):(%d+):(%d+): (.*)$")
    if path then
      if not vim.startswith(path, "/") then path = dir .. "/" .. path end
      table.insert(items, { filename = path, lnum = tonumber(lnum), col = tonumber(col), text = text })
    end
  end
  return items, dir
end

vim.keymap.set("n", "gd", function()
  local items = ask("def")
  if not items or #items == 0 then return end
  if #items > 1 then
    -- a field name that several types have: let the user pick
    vim.fn.setqflist({}, " ", { title = "yumc def", items = items })
    vim.cmd("copen")
    return
  end
  vim.cmd("normal! m'") -- so that <C-o> comes back
  vim.cmd("edit " .. vim.fn.fnameescape(items[1].filename))
  vim.api.nvim_win_set_cursor(0, { items[1].lnum, items[1].col - 1 })
end, { buffer = true, desc = "Yum: go to declaration" })

vim.keymap.set("n", "gr", function()
  local items = ask("refs")
  if not items or #items == 0 then return end
  vim.fn.setqflist({}, " ", { title = "yumc refs", items = items })
  vim.cmd("copen")
end, { buffer = true, desc = "Yum: list uses" })
