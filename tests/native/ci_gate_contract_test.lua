-- CI gate 聚合脚本行为契约：从工作流提取真实 PowerShell gate 脚本并校验全部路由组合。
local json = require("dkjson")
local fs = require("tests.support.fs_fixture")
local seam = require("tools.seam")

local function read_text(path)
  local f, err = io.open(path, "rb")
  assert(f, "无法读取文件 " .. path .. ": " .. tostring(err))
  local content = f:read("*a")
  f:close()
  return content
end

describe("CI gate 脚本行为契约", function()
  it("CI gate 脚本行为：单次 pwsh 循环校验 6 档完整矩阵与所有错配/意外跳过/上游失败组合", function()
    local wf = read_text(".github/workflows/test.yml")
    local gate_start = assert(wf:find("\n  gate:\n", 1, true))
    local gate_block = wf:sub(gate_start + 1)
    local _, run_end = assert(gate_block:find("run: |\n", 1, true))
    local lines = {}
    for line in gate_block:sub(run_end + 1):gmatch("([^\n]*)\n") do
      if line:sub(1, 8) == "        " then
        lines[#lines + 1] = line:sub(9)
      else
        break
      end
    end
    assert.is_true(#lines > 20, "gate run 脚本提取失败")

    local proc_tag = tostring({}):gsub("[^%w]", "")
      .. "-" .. tostring(os.getenv("SE_TEST_PROCESS") or "solo"):gsub("[^%w%-]", "_")
    local dir = fs.repo_root() .. "/tmp/ci-gate-contract-" .. proc_tag
    fs.rmrf(dir)
    fs.mkdirp(dir)
    local gate_ps1 = dir .. "/gate.ps1"
    fs.write_file(gate_ps1, table.concat(lines, "\n") .. "\n")

    local valid = {
      T0  = { tier = "T0",  scope = "docs",   nm = "docs-contract",    ru = "false", r2 = "skipped" },
      T1  = { tier = "T1",  scope = "tools",  nm = "native-with-slow", ru = "false", r2 = "skipped" },
      T2a = { tier = "T2a", scope = "client", nm = "native-only",      ru = "true",  r2 = "success" },
      T2b = { tier = "T2b", scope = "gate",   nm = "native-only",      ru = "true",  r2 = "success" },
      T2c = { tier = "T2c", scope = "arena",  nm = "native-only",      ru = "true",  r2 = "success" },
      T3  = { tier = "T3",  scope = "full",   nm = "native-with-slow", ru = "true",  r2 = "success" },
    }
    local function mk(base_tier, overrides, expected, label)
      local b = valid[base_tier] or valid.T3
      local c = {
        label = label, sr = "success", r1 = "success",
        tier = b.tier, scope = b.scope, nm = b.nm, ru = b.ru, r2 = b.r2, expected = expected,
      }
      for k, v in pairs(overrides or {}) do c[k] = v end
      return c
    end
    local cases = {
      -- 全部 6 档合法元组必须退出 0
      mk("T0",  nil, 0, "valid_T0"),
      mk("T1",  nil, 0, "valid_T1"),
      mk("T2a", nil, 0, "valid_T2a"),
      mk("T2b", nil, 0, "valid_T2b"),
      mk("T2c", nil, 0, "valid_T2c"),
      mk("T3",  nil, 0, "valid_T3"),
      -- 上游 scope / static-and-native 异常必须退出 1
      mk("T3",  { sr = "failure", r1 = "skipped", r2 = "skipped" }, 1, "scope_fail"),
      mk("T3",  { sr = "cancelled" }, 1, "scope_cancel"),
      mk("T0",  { sr = "skipped" }, 1, "scope_skip"),
      mk("T0",  { r1 = "failure" }, 1, "native_fail_T0"),
      mk("T1",  { r1 = "cancelled" }, 1, "native_cancel_T1"),
      mk("T2b", { r1 = "failure" }, 1, "native_fail_T2b"),
      mk("T3",  { r1 = "skipped" }, 1, "native_skip_T3"),
      -- 独立变换 TIER 非法/空/大小写错
      mk("T3",  { tier = "" }, 1, "tier_empty"),
      mk("T3",  { tier = "T4" }, 1, "tier_unknown"),
      mk("T0",  { tier = "t0" }, 1, "tier_case"),
      -- 独立变换 ROUTE_SCOPE 错配（防止硬编码 test 蒙混）
      mk("T0",  { scope = "test" }, 1, "scope_bogus_T0"),
      mk("T1",  { scope = "docs" }, 1, "scope_mismatch_T1"),
      mk("T2a", { scope = "gate" }, 1, "scope_mismatch_T2a"),
      mk("T3",  { scope = "" }, 1, "scope_empty_T3"),
      -- 独立变换 NATIVE_MODE 错配（防止越权使用 docs-contract 或空值跳过原生测试）
      mk("T0",  { nm = "native-only" }, 1, "nm_mismatch_T0"),
      mk("T1",  { nm = "docs-contract" }, 1, "nm_downgrade_T1"),
      mk("T2b", { nm = "docs-contract" }, 1, "nm_downgrade_T2b"),
      mk("T3",  { nm = "native-only" }, 1, "nm_downgrade_T3"),
      mk("T3",  { nm = "" }, 1, "nm_empty_T3"),
      mk("T2c", { nm = "test" }, 1, "nm_bogus_T2c"),
      -- 独立变换 RUN_UNIT 错配与大小写
      mk("T0",  { ru = "true", r2 = "success" }, 1, "ru_mismatch_T0"),
      mk("T3",  { ru = "false", r2 = "skipped" }, 1, "ru_mismatch_T3"),
      mk("T3",  { ru = "True" }, 1, "ru_case_T3"),
      mk("T3",  { ru = "" }, 1, "ru_empty_T3"),
      -- 独立变换 UNIT_RESULT 意外跳过/意外运行/失败/取消/空
      mk("T0",  { r2 = "success" }, 1, "unit_ran_T0"),
      mk("T1",  { r2 = "failure" }, 1, "unit_fail_T1"),
      mk("T0",  { r2 = "cancelled" }, 1, "unit_cancel_T0"),
      mk("T1",  { r2 = "" }, 1, "unit_empty_T1"),
      mk("T2a", { r2 = "skipped" }, 1, "unit_skip_T2a"),
      mk("T3",  { r2 = "skipped" }, 1, "unit_skip_T3"),
      mk("T2b", { r2 = "failure" }, 1, "unit_fail_T2b"),
      mk("T3",  { r2 = "cancelled" }, 1, "unit_cancel_T3"),
      mk("T2c", { r2 = "" }, 1, "unit_empty_T2c"),
    }

    -- 在单个 pwsh 进程内直接循环调用 & $gate_ps1（捕获 Information 流与真实 $LASTEXITCODE），将 39 次进程启动缩为 1 次。
    local manifest_path = dir .. "/gate-cases.json"
    local result_path = dir .. "/gate-results.json"
    fs.write_file(manifest_path, json.encode({ script = gate_ps1, cases = cases }))
    local driver_ps1 = dir .. "/gate-driver.ps1"
    fs.write_file(driver_ps1, table.concat({
      "param([string]$ManifestPath, [string]$ResultPath)",
      "$ErrorActionPreference = 'Stop'",
      "$cfg = Get-Content -LiteralPath $ManifestPath -Raw -Encoding utf8 | ConvertFrom-Json",
      "$outList = @()",
      "foreach ($c in $cfg.cases) {",
      "  $env:SCOPE_RESULT = [string]$c.sr",
      "  $env:STATIC_AND_NATIVE_RESULT = [string]$c.r1",
      "  $env:UNIT_RESULT = [string]$c.r2",
      "  $env:RUN_UNIT = [string]$c.ru",
      "  $env:TIER = [string]$c.tier",
      "  $env:ROUTE_SCOPE = [string]$c.scope",
      "  $env:NATIVE_MODE = [string]$c.nm",
      "  $global:LASTEXITCODE = 0",
      "  $captured = & $cfg.script 6>&1 2>&1 | Out-String",
      "  $code = [int]$LASTEXITCODE",
      "  $outList += [pscustomobject]@{ label = $c.label; code = $code; out = $captured }",
      "}",
      "$outList | ConvertTo-Json -Depth 4 -Compress | Set-Content -LiteralPath $ResultPath -Encoding utf8 -NoNewline",
    }, "\n") .. "\n")

    local dcode, dout = seam.capture({
      argv = { "pwsh", "-NoProfile", "-NonInteractive", "-File", driver_ps1, manifest_path, result_path },
      cwd = dir, tmp_dir = dir,
    })
    assert.are.equal(0, dcode, "gate driver 执行失败: " .. tostring(dout))
    local results = assert(json.decode(assert(fs.slurp(result_path))))
    assert.are.equal(#cases, #results)
    for i, c in ipairs(cases) do
      local r = results[i]
      assert.are.equal(c.expected, r.code, string.format(
        "case=%s tier=%s scope=%s nm=%s sr=%s r1=%s ru=%s r2=%s 期望退出 %d，实际 %s:\n%s",
        c.label, c.tier, c.scope, c.nm, c.sr, c.r1, c.ru, c.r2, c.expected, tostring(r.code), tostring(r.out)))
      assert.is_not_nil(r.out:find(c.tier, 1, true), c.label .. ": " .. r.out)
      assert.is_not_nil(r.out:find(c.r2, 1, true), c.label .. ": " .. r.out)
    end
    fs.rmrf(dir)
  end)
end)
