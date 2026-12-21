--- Tree-sitter highlighting of the code inside the diff. Each hunk side (base and head) is parsed
--- as a fragment, so highlighting is best effort; files without a parser are left plain.
local M = {}

-- Files with more diff lines than this are not highlighted, to keep rendering fast.
local MAX_FILE_LINES = 3000
-- Total budget per render.
local MAX_TOTAL_LINES = 20000

---@param path string
---@return string|nil
local function lang_for(path)
  local ft = vim.filetype.match({ filename = path })
  if not ft then
    return nil
  end
  local lang = vim.treesitter.language.get_lang(ft) or ft
  local ok, added = pcall(vim.treesitter.language.add, lang)
  if not ok or added == false then
    return nil
  end
  local qok, query = pcall(vim.treesitter.query.get, lang, "highlights")
  if not qok or not query then
    return nil
  end
  return lang
end

--- Highlight one side of a hunk.
---@param buf integer
---@param ns integer
---@param lang string
---@param query vim.treesitter.Query
---@param rows integer[] 0-based buffer rows of the fragment lines
---@param texts string[] code of each line (marker removed)
local function highlight_fragment(buf, ns, lang, query, rows, texts)
  if #texts == 0 then
    return
  end
  local source = table.concat(texts, "\n")
  local ok, parser = pcall(vim.treesitter.get_string_parser, source, lang)
  if not ok or not parser then
    return
  end
  local tok, trees = pcall(parser.parse, parser)
  if not tok or not trees or not trees[1] then
    return
  end
  for id, node in query:iter_captures(trees[1]:root(), source, 0, -1) do
    local name = query.captures[id]
    if name and not name:match("^_") and name ~= "spell" and name ~= "nospell" then
      local sr, sc, er, ec = node:range()
      for r = sr, er do
        local row = rows[r + 1]
        if row then
          local line_len = #texts[r + 1]
          local start_col = r == sr and sc or 0
          local end_col = r == er and ec or line_len
          if end_col > start_col then
            -- +1: the diff marker occupies the first column of every buffer line.
            pcall(vim.api.nvim_buf_set_extmark, buf, ns, row, start_col + 1, {
              end_col = end_col + 1,
              hl_group = "@" .. name .. "." .. lang,
              priority = 90,
            })
          end
        end
      end
    end
  end
end

--- Apply highlighting to a rendered diff buffer.
---@param buf integer
---@param ns integer
---@param rendered PrwRendered
---@param files PrwFile[]
function M.apply(buf, ns, rendered, files)
  -- Buffer rows of every diff line, per file and hunk.
  local rows_of = {}
  for lnum, info in ipairs(rendered.rows) do
    if info.type == "line" then
      rows_of[info.dl] = lnum - 1
    end
  end
  local budget = MAX_TOTAL_LINES
  for _, f in ipairs(files) do
    local count = 0
    for _, h in ipairs(f.hunks) do
      count = count + #h.lines
    end
    if count > 0 and count <= MAX_FILE_LINES and count <= budget then
      budget = budget - count
      local lang = lang_for(f.path)
      local query = lang and vim.treesitter.query.get(lang, "highlights")
      if lang and query then
        for _, h in ipairs(f.hunks) do
          local new_rows, new_text, old_rows, old_text = {}, {}, {}, {}
          for _, dl in ipairs(h.lines) do
            local row = rows_of[dl]
            if row then
              local code = dl.text:sub(2)
              if dl.kind == "+" or dl.kind == " " then
                new_rows[#new_rows + 1] = row
                new_text[#new_text + 1] = code
              end
              if dl.kind == "-" then
                old_rows[#old_rows + 1] = row
                old_text[#old_text + 1] = code
              elseif dl.kind == " " then
                -- Context lines are parsed on both sides for structure but highlighted once.
                old_rows[#old_rows + 1] = false
                old_text[#old_text + 1] = code
              end
            end
          end
          highlight_fragment(buf, ns, lang, query, new_rows, new_text)
          highlight_fragment(buf, ns, lang, query, old_rows, old_text)
        end
      end
    end
  end
end

return M
