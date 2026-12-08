-- rift-indent: `>>` and `<<` like Neovim, plus `>` and `<` in Visual mode
-- (which keep the selection, like `vnoremap > >gv`).
local M = {
  name = "rift-indent",
  version = "0.2.0",
  api_level = 1,
  options = {
    shiftwidth = { type = "integer", default = 0, desc = "Columns per shift; 0 follows the buffer's tab width" },
    mappings = { type = "boolean", default = true, desc = "Map >> / << and Visual > / <" },
    reselect = { type = "boolean", default = true, desc = "Keep the selection after Visual > / <, like >gv" },
  },
}

local opts = { shiftwidth = 0, reselect = true }

local function is_white(c)
  return c == " " or c == "\t"
end

-- How many screen columns `c` takes up when it starts at column `vcol`.
-- Only tabs are more than one.
local function width(c, vcol, ts)
  if c == "\t" then return ts - vcol % ts end
  return 1
end

-- The line split into characters, since rift's columns count characters.
local function chars_of(line)
  local out = {}
  local ok = pcall(function()
    for _, cp in utf8.codes(line) do out[#out + 1] = utf8.char(cp) end
  end)
  if not ok then
    out = {}
    for c in line:gmatch(".") do out[#out + 1] = c end
  end
  return out
end

-- The screen column character `col` (0-indexed) starts at, and its width.
local function vcol_at(chars, col, ts)
  local v = 0
  for i = 1, math.min(col, #chars) do v = v + width(chars[i], v, ts) end
  if col >= #chars then return v + col - #chars, 1 end
  return v, width(chars[col + 1], v, ts)
end

-- The screen column Vim remembers for a cursor on character `col`. On a
-- tab that's the tab's last column, unless `tab_start` is set.
local function cursor_vcol(line, col, ts, tab_start)
  local chars = chars_of(line)
  local v, w = vcol_at(chars, col, ts)
  if chars[col + 1] == "\t" and not tab_start then return v + w - 1 end
  return v
end

-- Vim's coladvance() in Normal mode: the character at screen column
-- `want`, or the last character if the line is shorter than that.
local function coladvance(line, want, ts)
  local chars = chars_of(line)
  local v = 0
  for i, c in ipairs(chars) do
    local w = width(c, v, ts)
    if v + w > want then return i - 1 end
    v = v + w
  end
  return math.max(0, #chars - 1)
end

-- Whitespace `total` columns wide, starting at screen column `vcol`. Tabs
-- unless the buffer uses spaces (expandtab).
local function make_ws(vcol, total, ts, expand)
  if expand then return string.rep(" ", total) end
  local tabs = ((vcol % ts) + total) // ts
  if tabs == 0 then return string.rep(" ", total) end
  return string.rep("\t", tabs) .. string.rep(" ", ((vcol % ts) + total) % ts)
end

-- Shift one line right (dir = 1) or left (dir = -1) by a shiftwidth,
-- rebuilding its whole indent. Empty lines stay empty, like in Vim.
local function shift_line(line, dir, sw, ts, expand)
  if line == "" then return line end
  local ws, body = line:match("^([ \t]*)(.*)$")
  local w = 0
  for c in ws:gmatch(".") do w = w + width(c, w, ts) end
  return make_ws(0, math.max(0, w + dir * sw), ts, expand) .. body
end

-- Vim's shift_block() for one line of a block selection (<C-v>) whose left
-- edge is screen column `left`. Lines that end before the block don't
-- change.
local function shift_block_line(line, dir, left, sw, ts, expand)
  local ch = chars_of(line)
  local n = #ch

  -- Walk to the block's edge, keeping track of any whitespace right before
  -- it.
  local v, i, last_w = 0, 1, 0
  local pre_ws, pre_ws_c = 0, 0
  while v < left and i <= n do
    local w = width(ch[i], v, ts)
    if is_white(ch[i]) then
      pre_ws, pre_ws_c = pre_ws + w, pre_ws_c + 1
    else
      pre_ws, pre_ws_c = 0, 0
    end
    v, last_w, i = v + w, w, i + 1
  end
  -- Like Neovim, leave empty lines and lines that end before the block
  -- alone. If a line ends right at the block's edge, `>` adds the shift to
  -- the end of it (along with any whitespace it already ends in).
  if n == 0 or v < left then return line end
  if i > n and v == left then
    if dir < 0 then return line end
    return table.concat(ch, "", 1, n - pre_ws_c) .. make_ws(v - pre_ws, sw + pre_ws, ts, expand)
  end
  -- If a tab crosses the edge, `v` is past it now, and ch[i - 1] is that
  -- tab.
  local split = v > left

  -- The first non-whitespace character from the edge on.
  local j, jv = i, v
  while j <= n and is_white(ch[j]) do
    jv = jv + width(ch[j], jv, ts)
    j = j + 1
  end
  local tail = table.concat(ch, "", j, n)

  if dir > 0 then
    -- Rebuild the whitespace around the edge one shiftwidth wider.
    local ws_vcol = v - pre_ws
    local total = sw + pre_ws + (jv - v)
    return table.concat(ch, "", 1, i - 1 - pre_ws_c) .. make_ws(ws_vcol, total, ts, expand) .. tail
  end

  -- Take out up to a shiftwidth of the whitespace starting at the edge.
  local dest = jv - math.min(jv - left, sw)
  local k, kv = i, v
  if split then k, kv = i - 1, v - last_w end
  while kv < dest do
    local w = width(ch[k], kv, ts)
    if kv + w > dest then break end
    kv, k = kv + w, k + 1
  end
  return table.concat(ch, "", 1, k - 1) .. string.rep(" ", dest - kv) .. tail
end

local function shift_lines(lines, dir, sw, ts, expand)
  local out = {}
  for i, line in ipairs(lines) do out[i] = shift_line(line, dir, sw, ts, expand) end
  return out
end

-- Byte column <-> character index. Positions from rift are byte columns,
-- the helpers above count characters.
local function char_index(line, col)
  return utf8.len(line:sub(1, col)) or col
end

local function byte_col(line, index)
  local off = utf8.offset(line, index + 1)
  return off and off - 1 or #line
end

local function settings(buf)
  local ts = buf:opt("tabwidth")
  local sw = opts.shiftwidth > 0 and opts.shiftwidth or ts
  return sw, ts, buf:opt("expandtabs")
end

local function editable(buf)
  local info = buf:info()
  if info.kind ~= "file" then
    rift.notify("Indent: not a file buffer", "warn")
    return false
  end
  if info.read_only then
    rift.notify("Indent: buffer is read-only", "warn")
    return false
  end
  return true
end

-- Shift lines s to e. Like Neovim (with nostartofline), the cursor moves
-- to line `s` and stays in the same screen column. A plugin's edits are one
-- undo step, and undo puts the cursor back where it was before the edit,
-- so it's moved there first.
function M.shift_range(dir, s, e)
  local buf, win = rift.buf(), rift.win()
  if not editable(buf) then return end
  local sw, ts, expand = settings(buf)
  local cur = win:cursor()
  local line = buf:line(cur.row)
  local want = cursor_vcol(line, char_index(line, cur.col), ts)
  local total = buf:info().line_count
  s, e = math.max(1, math.min(s, e)), math.min(total, math.max(s, e))
  local new = shift_lines(buf:lines(s, e), dir, sw, ts, expand)
  local target = { row = s, col = byte_col(new[1], coladvance(new[1], want, ts)) }
  win:set_cursor({ row = s, col = 0 })
  buf:set_lines(s, e, new)
  win:set_cursor(target)
end

function M.shift_current(dir, count)
  local row = rift.win():cursor().row
  M.shift_range(dir, row, row + math.max(1, count or 1) - 1)
end

local function first_pos(r)
  if r.anchor.row < r.head.row or (r.anchor.row == r.head.row and r.anchor.col <= r.head.col) then
    return r.anchor, r.head
  end
  return r.head, r.anchor
end

-- Shift the Visual selection, and any earlier selections rift is still
-- showing. v and V selections shift whole lines, each line once. Block
-- selections shift the text from the block's left edge, like Neovim. With
-- `reselect`, the same selection comes back afterwards (Neovim's `>gv`).
function M.shift_selection(dir)
  local buf, win = rift.buf(), rift.win()
  if not editable(buf) then return end
  local regions = buf:selection()
  if #regions == 0 then
    rift.notify("Indent: nothing selected", "warn")
    return
  end
  local sw, ts, expand = settings(buf)
  local cur = win:cursor()

  -- The selection the cursor is on.
  local main = regions[#regions]
  for _, r in ipairs(regions) do
    if r.head.row == cur.row and r.head.col == cur.col then main = r break end
  end

  local function line_at(row) return buf:line(row) end
  local function vcol(pos)
    local l = line_at(pos.row)
    return (vcol_at(chars_of(l), char_index(l, pos.col), ts))
  end

  -- Work out all the new lines before editing anything.
  local new, block_left, selected = {}, {}, {}
  for _, r in ipairs(regions) do
    local first, last = first_pos(r)
    if r.kind == "block" then
      local left = math.min(vcol(r.anchor), vcol(r.head))
      block_left[r] = left
      for row = first.row, last.row do
        new[row] = shift_block_line(new[row] or line_at(row), dir, left, sw, ts, expand)
      end
    else
      for row = first.row, last.row do selected[row] = true end
    end
  end
  for row in pairs(selected) do
    new[row] = shift_line(new[row] or line_at(row), dir, sw, ts, expand)
  end

  -- Where Neovim puts the cursor: a block's top-left corner, or else the
  -- first line, in the cursor's screen column.
  local first = first_pos(main)
  local target_row, target_idx = first.row, nil
  if main.kind == "block" then
    target_idx = coladvance(new[target_row] or line_at(target_row), block_left[main], ts)
  else
    local l = line_at(cur.row)
    local at_start = cur.row == first.row and cur.col == first.col
    local want = cursor_vcol(l, char_index(l, cur.col), ts, at_start)
    target_idx = coladvance(new[target_row] or line_at(target_row), want, ts)
  end
  local final = new[target_row] or line_at(target_row)
  local target = { row = target_row, col = byte_col(final, target_idx) }

  -- Undo puts the cursor back where it was before the edit, so move it
  -- first. Then `u` lands on the first shifted line, like in Neovim.
  win:set_cursor(target)

  -- One edit for each run of changed lines. The number of lines doesn't
  -- change, so the order doesn't matter.
  local rows = {}
  for row in pairs(new) do rows[#rows + 1] = row end
  table.sort(rows)
  local i = 1
  while i <= #rows do
    local s, e = rows[i], rows[i]
    while rows[i + 1] == e + 1 do
      i = i + 1
      e = rows[i]
    end
    local run = {}
    for row = s, e do run[#run + 1] = new[row] end
    buf:set_lines(s, e, run)
    i = i + 1
  end

  if not opts.reselect then
    rift.mode.set("normal")
    win:set_cursor(target)
    return
  end

  -- Select the same lines and columns again. If a line got shorter, a
  -- column past its end goes to the very end, which Visual mode (unlike
  -- Normal) can select.
  local function clamped(pos)
    local l = new[pos.row] or line_at(pos.row)
    return { row = pos.row, col = math.min(pos.col, #l) }
  end
  buf:set_selection({ { anchor = clamped(main.anchor), head = clamped(main.head), kind = main.kind } })
end

local function count_arg(ctx)
  return tonumber(ctx.args[1] or "") or 1
end

function M.setup(o)
  opts = o
  rift.cmd.register("Indent", function(ctx) M.shift_current(1, count_arg(ctx)) end,
    { desc = "Shift [count] lines one shiftwidth right" })
  rift.cmd.register("Dedent", function(ctx) M.shift_current(-1, count_arg(ctx)) end,
    { desc = "Shift [count] lines one shiftwidth left" })
  rift.cmd.register("IndentSelection", function() M.shift_selection(1) end,
    { desc = "Shift the selection one shiftwidth right" })
  rift.cmd.register("DedentSelection", function() M.shift_selection(-1) end,
    { desc = "Shift the selection one shiftwidth left" })

  if not opts.mappings then return end
  -- rift reads a "<" as the start of a key name like <C-a>, so `<` has to
  -- be written <lt>.
  rift.map.set("n", ">>", function() M.shift_current(1) end, { desc = "Shift the line right" })
  rift.map.set("n", "<lt><lt>", function() M.shift_current(-1) end, { desc = "Shift the line left" })
  rift.map.set("v", ">", function() M.shift_selection(1) end, { desc = "Shift the selection right" })
  rift.map.set("v", "<lt>", function() M.shift_selection(-1) end, { desc = "Shift the selection left" })
end

M._shift_line = shift_line
M._shift_block_line = shift_block_line

return M
