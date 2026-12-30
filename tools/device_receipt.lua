local graph = require("tools.ci_scope")
local seam = require("tools.seam")
local sha256 = require("tools.sha256")
local json = require("dkjson")

local M = {}

local function inputs(root, opts)
  local dependencies = graph.new_graph(root)
  local paths = { ["tools/smoke.lua"] = true }
  local entries = { "client/main.lua", "server/main.lua", "server/_trigger/function_0.lua" }
  if opts.tier == "core" then
    entries[#entries + 1] = "client/test/ui/core_live_playtest.lua"
  elseif opts.tier == "matrix" then
    for _, scene in ipairs(opts.scenes) do
      entries[#entries + 1] = "client/test/ui/" .. scene .. "_playtest.lua"
    end
  elseif opts.tier == "pointer" then
    paths["tools/playtest_pointer.lua"], paths["tools/pointer_input.ps1"] = true, true
  end
  for _, entry in ipairs(entries) do
    local closure = dependencies.closure(entry)
    assert(not closure.uncertain, closure.reason)
    for path in pairs(closure.paths) do paths[path] = true end
  end
  paths["common/arena_rules/formulas.lua"] = nil
  local sorted = {}
  for path in pairs(paths) do sorted[#sorted + 1] = path end
  table.sort(sorted)
  local files = {}
  for index, path in ipairs(sorted) do
    files[index] = { path, sha256.hex(assert(seam.read_file(root .. "/" .. path))) }
  end
  return files
end

local function present(value)
  return type(value) == "string" and value:find("%S") ~= nil
end

function M.content(root, opts, environment)
  assert(present(environment.map_id) and present(environment.editor_cli), "缺少实机环境")
  assert(opts.expect_mode == "dev" or opts.expect_mode == "prod", "缺少构建模式")
  local labels = {}
  for index, viewport in ipairs(opts.viewports or {}) do labels[index] = viewport.label end
  local probe = table.concat({ opts.tier, opts.release_check and "goods" or "base",
    opts.screenshot and "shot" or "log", table.concat(opts.scenes or {}, ","), table.concat(labels, ",") }, ":")
  local files = inputs(root, opts)
  local digest = sha256.hex(json.encode({ probe, opts.expect_mode, environment.map_id, environment.editor_cli, files }))
  return { digest = digest, files = files, probe = probe, tier = opts.tier, mode = opts.expect_mode,
    map_id = environment.map_id, editor_cli = environment.editor_cli, viewports = labels }
end

return M
