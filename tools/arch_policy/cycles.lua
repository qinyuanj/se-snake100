-- 强连通分量与最小反馈边集环路径求解：小图用精确 MFAS，大图用 Eades 启发式，并在剩余 DAG 上求 BFS 最短闭合路径。
local M = {}

local function sorted_keys(set)
  local out = {}
  for k in pairs(set) do out[#out + 1] = k end
  table.sort(out)
  return out
end

-- Tarjan 算法求全部基数 > 1 或含自环的强连通分量，按字典序稳定输出。
function M.tarjan_sccs(nodes, adj)
  local index, lowlink, on_stack, stack, counter = {}, {}, {}, {}, 0
  local sccs = {}
  local sorted_nodes = {}
  for i = 1, #nodes do sorted_nodes[i] = nodes[i] end
  table.sort(sorted_nodes)

  local function connect(v)
    counter = counter + 1
    index[v], lowlink[v] = counter, counter
    stack[#stack + 1] = v
    on_stack[v] = true

    local neighbors = adj[v] or {}
    for i = 1, #neighbors do
      local w = neighbors[i]
      if index[w] == nil then
        connect(w)
        if lowlink[w] < lowlink[v] then lowlink[v] = lowlink[w] end
      elseif on_stack[w] then
        if index[w] < lowlink[v] then lowlink[v] = index[w] end
      end
    end

    if lowlink[v] == index[v] then
      local comp = {}
      while true do
        local w = stack[#stack]
        stack[#stack] = nil
        on_stack[w] = false
        comp[#comp + 1] = w
        if w == v then break end
      end
      table.sort(comp)
      if #comp > 1 then
        sccs[#sccs + 1] = comp
      else
        local only = comp[1]
        for _, w in ipairs(adj[only] or {}) do
          if w == only then
            sccs[#sccs + 1] = comp
            break
          end
        end
      end
    end
  end

  for i = 1, #sorted_nodes do
    if index[sorted_nodes[i]] == nil then connect(sorted_nodes[i]) end
  end
  table.sort(sccs, function(a, b) return a[1] < b[1] end)
  return sccs
end

local function is_dag(nodes, edges, removed)
  local indeg, out = {}, {}
  for i = 1, #nodes do
    indeg[nodes[i]] = 0
    out[nodes[i]] = {}
  end
  for i = 1, #edges do
    if not removed[i] then
      local e = edges[i]
      out[e.from][#out[e.from] + 1] = e.to
      indeg[e.to] = indeg[e.to] + 1
    end
  end
  local queue, head = {}, 1
  for i = 1, #nodes do
    if indeg[nodes[i]] == 0 then queue[#queue + 1] = nodes[i] end
  end
  local visited = 0
  while head <= #queue do
    local u = queue[head]
    head = head + 1
    visited = visited + 1
    for _, v in ipairs(out[u]) do
      indeg[v] = indeg[v] - 1
      if indeg[v] == 0 then queue[#queue + 1] = v end
    end
  end
  return visited == #nodes
end

local function exact_mfas(nodes, edges)
  local removed = {}
  local function choose(start_idx, left)
    if left == 0 then return is_dag(nodes, edges, removed) end
    for i = start_idx, #edges - left + 1 do
      removed[i] = true
      if choose(i + 1, left - 1) then return true end
      removed[i] = nil
    end
    return false
  end
  for count = 1, #edges do
    if choose(1, count) then
      local feedback = {}
      for i = 1, #edges do
        if removed[i] then feedback[#feedback + 1] = edges[i] end
      end
      return feedback, removed
    end
  end
  return {}, {}
end

local function greedy_eades(nodes, edges)
  local alive, out_adj, in_adj = {}, {}, {}
  for i = 1, #nodes do
    local n = nodes[i]
    alive[n], out_adj[n], in_adj[n] = true, {}, {}
  end
  for i = 1, #edges do
    local e = edges[i]
    out_adj[e.from][e.to] = true
    in_adj[e.to][e.from] = true
  end

  local left_seq, right_seq = {}, {}
  local remaining = #nodes

  local function degree(map)
    local c = 0
    for k in pairs(map) do if alive[k] then c = c + 1 end end
    return c
  end

  while remaining > 0 do
    local picked_sink, picked_source
    local keys = sorted_keys(alive)
    for i = 1, #keys do
      local n = keys[i]
      if degree(out_adj[n]) == 0 then
        picked_sink = n
        break
      end
    end
    if picked_sink then
      alive[picked_sink] = nil
      right_seq[#right_seq + 1] = picked_sink
      remaining = remaining - 1
    else
      for i = 1, #keys do
        local n = keys[i]
        if degree(in_adj[n]) == 0 then
          picked_source = n
          break
        end
      end
      if picked_source then
        alive[picked_source] = nil
        left_seq[#left_seq + 1] = picked_source
        remaining = remaining - 1
      else
        local best, best_score = keys[1], -math.huge
        for i = 1, #keys do
          local n = keys[i]
          local score = degree(out_adj[n]) - degree(in_adj[n])
          if score > best_score then
            best, best_score = n, score
          end
        end
        alive[best] = nil
        left_seq[#left_seq + 1] = best
        remaining = remaining - 1
      end
    end
  end

  local pos, idx = {}, 0
  for i = 1, #left_seq do idx = idx + 1; pos[left_seq[i]] = idx end
  for i = #right_seq, 1, -1 do idx = idx + 1; pos[right_seq[i]] = idx end

  local feedback, removed = {}, {}
  for i = 1, #edges do
    local e = edges[i]
    if pos[e.from] >= pos[e.to] then
      feedback[#feedback + 1] = e
      removed[i] = true
    end
  end
  return feedback, removed
end

local function shortest_path(outgoing, start_node, target_node)
  local queue, head, prev = { start_node }, 1, { [start_node] = false }
  while head <= #queue do
    local u = queue[head]
    head = head + 1
    if u == target_node then
      local rev = {}
      local cur = target_node
      while cur do
        rev[#rev + 1] = cur
        cur = prev[cur]
      end
      local path = {}
      for i = #rev, 1, -1 do path[#path + 1] = rev[i] end
      return path
    end
    for _, v in ipairs(outgoing[u] or {}) do
      if prev[v] == nil then
        prev[v] = u
        queue[#queue + 1] = v
      end
    end
  end
  return nil
end

-- 为单个强连通分量生成去重后的闭合环路径数组（每条路径首尾节点相同）。
function M.paths(component, adj)
  local in_comp = {}
  for i = 1, #component do in_comp[component[i]] = true end

  local internal = {}
  for i = 1, #component do
    local u = component[i]
    local list = {}
    for _, v in ipairs(adj[u] or {}) do
      if in_comp[v] then list[#list + 1] = v end
    end
    table.sort(list)
    for j = 1, #list do
      internal[#internal + 1] = { from = u, to = list[j] }
    end
  end

  local feedback, removed
  if #component <= 8 and #internal <= 12 then
    feedback, removed = exact_mfas(component, internal)
  else
    feedback, removed = greedy_eades(component, internal)
  end

  local outgoing = {}
  for i = 1, #component do outgoing[component[i]] = {} end
  for i = 1, #internal do
    if not removed[i] then
      local e = internal[i]
      outgoing[e.from][#outgoing[e.from] + 1] = e.to
    end
  end

  local cycles, seen = {}, {}
  for i = 1, #feedback do
    local e = feedback[i]
    local back = shortest_path(outgoing, e.to, e.from)
    if back then
      local cycle = {}
      for j = 1, #back do cycle[#cycle + 1] = back[j] end
      cycle[#cycle + 1] = e.to
      local sig = table.concat(cycle, " -> ")
      if not seen[sig] then
        seen[sig] = true
        cycles[#cycles + 1] = cycle
      end
    end
  end
  return cycles
end

return M
