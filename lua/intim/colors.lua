local M = {}
local str = require("intim.strings")
local err = require("intim.errors")
local I = require("intim.state")

---@alias Query vim.treesitter.Query

local lang = "lua"

--------------------------------------------------------------------------------
--- Retrieve (root) identifiers and paths like `a.b.c`.

---@alias Paths table<string, boolean> Store as unique "a.b.c" chains. TODO: add type info.
---@alias Identifiers table<string, boolean> The `a` in the above, or just `c`.

local queries = {
  ids = [[;query
    ((identifier) @id
    (#not-has-parent? @id dot_index_expression))
  ]],
  paths = [[;query
    ((dot_index_expression) @path
      (#not-has-parent? @path dot_index_expression))
  ]],
}
for k, p in pairs(queries) do
  ---@cast queries table<string, Query>
  queries[k] = vim.treesitter.query.parse("lua", p)
end

---@return Identifiers, Paths
function M.collect()
  local tree = vim.treesitter.get_parser():parse()[1]:root()
  ---@type fun(node:TSNode):string
  local function text(node) return vim.treesitter.get_node_text(node, 0, {}) end
  local roots = {} ---@type Identifiers
  local paths = {} ---@type Paths
  for _, node, _, _ in queries.ids:iter_captures(tree, 0) do
    local name = text(node)
    roots[name] = true
  end
  for _, node, _, _ in queries.paths:iter_captures(tree, 0) do
    -- Check path for identifier-purity:
    -- chains like a.b.c.method_call().d.e are truncated.
    -- The `a.b.c` path should have been independently captured.
    local full = text(node)
    local impure = false
    local root ---@type string
    while true do
      if node:type() == "identifier" then
        root = text(node)
        break
      end
      if node:type() ~= "dot_index_expression" then
        impure = true
        break
      end
      local child = node:child(0) ---@cast child -?
      node = child
    end
    if not impure then
      roots[root] = true
      paths[full] = true
    end
  end
  return roots, paths
end

--------------------------------------------------------------------------------
-- Color using this.. weird trick?
-- https://github.com/neovim/neovim/issues/41354

-- Keep track of the generated pattern for every root identifier or path.
local intim_patterns ---@type table<string, integer>
local toggle_counter = 0 -- Always increase even if the patterns did not change.

---@type fun(_: lang):Query?
local function get_query(lg)
  local q = vim.treesitter.query.get(lg, "highlights")
  if not q then
    err.err("No query file found for " .. vim.inspect(lg) .. ".")
  end
  return q
end

--- Cleanup convenience-formatted literal queries.
---@type fun(_:string):string
local function trim(q)
  local res = q:gsub("^%s*;query%s*", ""):gsub("%s*$", "")
  return res
end

---@type fun(_:Paths)
function M.start_coloring(paths)
  -- Obtain the last current pattern index.
  local current = get_query(lang)
  if not current then return end
  local pats = current.info.patterns
  local last_pattern = 0
  for k, _ in pairs(pats) do
    last_pattern = k
  end

  -- XXX: construct with the following.
  local example_path = "a:var.b:err.c:var"
  function try_coloring()
    local nest = ((((a).b).c).x).y
    local all = a
    local all = a.b
    local all = a.b.c
    local one = a.x
    local one = a.x.y
    local one = a.x.y.a
    local two = a.b.x
    local two = a.b.x.y
    local two = a.b.x.y.a
    local thr = a.b.c.x
    local thr = a.b.c.x.y
    local thr = a.b.c.x.y.a
    local none = x.a
    local none = x.a.y
    local none = x.a.b
    local none = x.a.b.y
    local none = x.a.b.c
    local none = x.a.b.c.y
  end

  -- For a path like `a.b.c`, construct queries to highlight:
  --   (1) Free-standing `a` identifiers (excluding `x.a`).
  --   (2) Toplevel `a.*` table accesses.
  --   (3) (Sub-)Field accesses `a.b(.*)`, `a.b.c(.*)` etc.

  -- Collect generated queries of type (1) (2) or (3).
  -- Index them by the truncated path to them,
  -- so as avoid generating e.g. `a.b(.*)` query for both `a.b.c` and `a.b.d`.
  ---@type table<string, string> {path: query}
  local quers = {}

  local steps = "" -- Assemble as as we iterate on input path.
  local prev ---@type string? The query constructed on previous step.
  for _, bit in ipairs(str.split(example_path, ".")) do
    local step, type = unpack(str.split(bit, ":"))
    steps = prev and (steps .. "." .. step) or step ---@type string

    -- Replacements for placeholders in generated query.
    local pat, reps =
      "%$%a+", {
        -- Identifier for reference and type-based coloring.
        ["$ID"] = "intim." .. type .. "." .. steps,
        ["$STEP"] = step,
        ["$EX"] = "", -- Possible extension.
      }

    -- Generic query for the identifier in this step.
    local id = trim([[;query
      ((identifier) @$ID $EX (#eq? @$ID "$STEP") (#set! priority 200))
    ]])

    -- Toplevel steps are special.
    if prev == nil then
      -- Record as a plain id for the next queries to be built.
      prev = id:gsub(pat, reps)

      if quers[steps] == nil then
        -- Although generate queries (1) and (2) if required.
        local q1 = trim([[;query
          (dot_index_expression table: $ROOT)
        ]]):gsub("%$ROOT", prev)

        reps["$EX"] = trim([[;query
          (#not-has-parent? @$ID dot_index_expression)
        ]]):gsub(pat, reps)
        local q2 = id:gsub(pat, reps)

        quers[steps] = q1 .. "\n" .. q2
      end
    else
      -- All (sub)fields levels are queries (3).
      local q3 = trim([[;query
        (dot_index_expression
          table: $PREV
          field: $FIELD)
      ]]):gsub(pat, { ["$PREV"] = prev, ["$FIELD"] = id:gsub(pat, reps) })
      quers[steps] = q3
      prev = q3
    end
  end

  -- Gather all queries into a single syntax 'extension'.
  local ext = ";; extends"
  for _, q in pairs(quers) do
    ext = ext .. "\n\n" .. q:gsub(" +", " ") ---@type string (cleanup, deindent)
  end

  -- https://github.com/neovim/neovim/issues/41354
  if intim_patterns == nil then
    local n_intim_patterns =
      #vim.treesitter.query.parse(lang, ext).info.patterns
    intim_patterns = {}
    for i = 1, n_intim_patterns do
      table.insert(intim_patterns, last_pattern + i)
    end
  else
    ext = ext .. "\n;toggle-" .. toggle_counter
    toggle_counter = toggle_counter + 1
  end

  vim.treesitter.query.set(lang, "highlights", ext)
  vim.treesitter.stop(0)
  vim.treesitter.start(0, lang)
end

function M.end_coloring()
  local q = get_query(lang)
  if not q then return end
  for _, pat in ipairs(intim_patterns) do
    q.query:disable_pattern(pat)
  end
  vim.treesitter.stop(0)
  vim.treesitter.start(0, lang)
end

vim.cmd.highlight({ "link", "@intim.var", "DiffText", bang = true })
vim.cmd.highlight({ "link", "@intim.err", "Error", bang = true })

-- DEBUG.
vim.keymap.set({ "n" }, "UP", M.collect)
vim.keymap.set({ "n" }, "TT", function()
  local roots, paths = M.collect()
  M.start_coloring(paths)
end)
vim.keymap.set({ "n" }, "tt", M.end_coloring)

return M
