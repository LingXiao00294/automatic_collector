local M = {}
-- DST exposes bit globally; it has no require("bit") module.
local bit = bit

local GRID = .75
local FINE_GRID = .25
local MAX_NODES = 4096
local REFINE_INTERVAL = 8
local HEURISTIC_WEIGHT = 1.2
local CLEARANCE = .05
local GOAL_TOLERANCE = .25
local RECHECK = .25
local MAX_SNAPSHOT_AGE = .5
local STUCK_TIME = 1.5
local FRAME_BUDGET = 128
local SEARCH_SLICE = 16
local CELL_SIZE = 2
-- Charge inner-loop operations as fractions of the existing node work unit.
local DETAIL_COST = 1 / 128
-- Native path queries cannot be interrupted. Give them a larger share of
-- each slice than a single Lua operation, even when obstacles reject early.
local RAY_COST = 1 / 16
local SNAPSHOTS_PER_FRAME = 4
local scheduler
local EXCLUDE = { "INLIMBO", "FX" }
local DIRECTIONS = { { 1, 0 }, { 0, 1 }, { -1, 0 }, { 0, -1 },
    { 1, 1 }, { -1, 1 }, { -1, -1 }, { 1, -1 } }

local function DistanceSq(a, b)
    return (a.x - b.x) ^ 2 + (a.z - b.z) ^ 2
end

local function LocalPoint(platform, point)
    return platform ~= nil and Vector3(platform.entity:WorldToLocalSpace(point.x, point.y or 0, point.z)) or point
end

local function WorldPoint(platform, point)
    return platform ~= nil and Vector3(platform.entity:LocalToWorldSpace(point.x, point.y or 0, point.z)) or point
end

local function SpendBudget(cost)
    cost = cost or 1
    while cost > scheduler.slice do
        cost = cost - scheduler.slice
        scheduler.slice = 0
        coroutine.yield()
    end
    scheduler.slice = scheduler.slice - cost
end

local function Detail(context)
    if context.budgeted then SpendBudget(DETAIL_COST) end
end

local function GeometryPoint(context, point)
    return context.local_coordinates and point or LocalPoint(context.platform, point)
end

local function CellKey(x, z)
    return x .. ":" .. z
end

local function IndexBlocker(context, point)
    local position = point.localpos or point
    for x = math.floor((position.x - point.radius) / CELL_SIZE), math.floor((position.x + point.radius) / CELL_SIZE) do
        for z = math.floor((position.z - point.radius) / CELL_SIZE), math.floor((position.z + point.radius) / CELL_SIZE) do
            Detail(context)
            local key = CellKey(x, z)
            local bucket = context.cells[key]
            if bucket == nil then bucket = {} context.cells[key] = bucket end
            table.insert(bucket, point)
        end
    end
end

local function Bucket(context, x, z, found, seen, cells)
    Detail(context)
    local bucket = (cells or context.cells)[CellKey(x, z)]
    if bucket == nil then return end
    for _, point in ipairs(bucket) do
        Detail(context)
        if not seen[point] then seen[point] = true table.insert(found, point) end
    end
end

local function Nearby(context, point, radius, cells)
    local found, seen = {}, {}
    for x = math.floor((point.x - radius) / CELL_SIZE), math.floor((point.x + radius) / CELL_SIZE) do
        for z = math.floor((point.z - radius) / CELL_SIZE), math.floor((point.z + radius) / CELL_SIZE) do
            Bucket(context, x, z, found, seen, cells)
        end
    end
    return found
end

-- A circle containing the cart and every remaining waypoint also covers any
-- straight shortcut between them. Work in boat-local space across yields.
local function BoundRefresh(context, state, start)
    local minx, minz, maxx, maxz = start.x, start.z, start.x, start.z
    for i = state.step, #state.localsteps do
        Detail(context)
        local point = state.localsteps[i]
        minx, maxx = math.min(minx, point.x), math.max(maxx, point.x)
        minz, maxz = math.min(minz, point.z), math.max(maxz, point.z)
    end
    local reach = math.sqrt((maxx - minx)^2 + (maxz - minz)^2) / 2 + GOAL_TOLERANCE
    if reach < context.radius then
        context.center = Vector3((minx + maxx) / 2, 0, (minz + maxz) / 2)
        context.reach = reach
    end
end

local function Covered(context, a, b)
    return context.center == nil or (DistanceSq(context.center, a) <= context.reach^2
        and DistanceSq(context.center, b) <= context.reach^2)
end

local function Context(inst, radius, target, state)
    local home = inst.components.ac_worker:GetHome()
    local physics = inst.Physics
    local context = { home = home, radius = radius, platform = inst:GetCurrentPlatform(),
        clearance = physics:GetRadius() + CLEARANCE,
        pathcaps = {}, target = target, blockers = {}, cells = {}, budgeted = state ~= nil }
    context.localhome = LocalPoint(context.platform, home)
    -- Publish only the initial platform guard here. Keep the current snapshot
    -- usable while its replacement is being built in the background.
    if state ~= nil and state.context == nil then state.context = context end
    for key, value in pairs(inst.components.locomotor.pathcaps or {}) do context.pathcaps[key] = value end
    -- Native wall tiles are coarser than narrow gaps between actual bodies.
    -- Keep terrain checks, and test walls against their real collision circles.
    -- This copy is only for our queries; native movement capabilities stay intact.
    context.pathcaps.ignorewalls = true
    -- Physics masks also cover modded statues and walls. Collector-to-collector
    -- congestion is handled by native character physics and the stuck backoff,
    -- rather than rebuilding static routes around each moving/overlapping cart.
    local max_radius = MAX_PHYSICS_RADIUS or 4
    if state ~= nil then
        if state.localsteps ~= nil and not state.context.oversized then
            BoundRefresh(context, state, LocalPoint(context.platform, inst:GetPosition()))
        end
        while scheduler.snapshots == 0 do
            -- The engine query is indivisible; cap query starts as well as the
            -- incremental Lua work, including initial and completion snapshots.
            scheduler.slice = 0
            coroutine.yield()
        end
        scheduler.snapshots = scheduler.snapshots - 1
    end
    -- Project after reserving the query: a boat can move while we wait.
    local scanpoint = state == nil and inst:GetPosition()
        or WorldPoint(context.platform, context.center or context.localhome)
    local scanradius = (context.reach or radius) + max_radius + context.clearance
    context.snapshot_time = GetTime()
    for _, ent in ipairs(TheSim:FindEntities(scanpoint.x, 0, scanpoint.z, scanradius, nil, EXCLUDE)) do
        Detail(context)
        local other = ent.Physics
        if ent ~= inst and ent:IsValid() and not ent:HasTag("automatic_collector") and other ~= nil and other:IsActive()
            and bit.band(other:GetCollisionMask(), physics:GetCollisionGroup()) ~= 0
            and bit.band(physics:GetCollisionMask(), other:GetCollisionGroup()) ~= 0
            and ent:GetCurrentPlatform() == context.platform then
            local point = ent:GetPosition()
            point.physics_radius, point.entity = other:GetRadius(), ent
            point.radius = point.physics_radius + context.clearance
            if point.physics_radius > max_radius then context.oversized = true end
            -- Players and creatures do not obstruct the final interaction reach.
            point.character = other:GetCollisionGroup() == COLLISION.CHARACTERS
            if not point.character and ent ~= target then context.refine = true end
            if context.platform ~= nil then point.localpos = LocalPoint(context.platform, point) end
            table.insert(context.blockers, point)
            point.id = #context.blockers
            IndexBlocker(context, point)
        end
    end
    return context
end

local function OnGround(context, x, z)
    Detail(context)
    if context.platform ~= nil then
        if context.local_coordinates then
            local worldx, _, worldz = context.platform.entity:LocalToWorldSpace(x, 0, z)
            x, z = worldx, worldz
        end
        return TheWorld.Map:GetPlatformAtPoint(x, 0, z) == context.platform
    end
    return TheWorld.Map:IsPassableAtPoint(x, 0, z, false, true)
end

local function InRange(context, point)
    return DistanceSq(context.home, point) <= context.radius ^ 2 + .000001
end

local function NativeClear(context, a, b)
    if context.budgeted then SpendBudget(RAY_COST) end
    return TheWorld.Pathfinder:IsClear(a.x, 0, a.z, b.x, 0, b.z, context.pathcaps)
end

local function TerrainClear(context, a, b, clearance)
    local native_clear = clearance <= 0 or context.platform ~= nil or NativeClear(context, a, b)
    if not native_clear then
        -- Map explicitly marks passable visual land outside the native tiles in
        -- its second return value. A car can be pushed there or finish pickup
        -- there; a rejected ray must not prevent every route back onto land.
        local start_clear, start_overhang = OnGround(context, a.x, a.z)
        local end_clear, end_overhang = OnGround(context, b.x, b.z)
        if (start_clear and start_overhang) or (end_clear and end_overhang) then
            context.refine = true
        end
        if not start_clear or not end_clear or not (start_overhang or end_overhang) then return false end
    end
    local dx, dz = b.x - a.x, b.z - a.z
    local length = math.sqrt(dx * dx + dz * dz)
    local nx, nz = 0, 0
    if length > 0 then nx, nz = -dz / length * clearance, dx / length * clearance end
    local sample_step = clearance > 0 and native_clear and .5 or .1
    local samples = math.max(1, math.ceil(length / sample_step))
    local land_start, land_finish
    for i = 0, samples do
        local x, z = a.x + dx * i / samples, a.z + dz * i / samples
        local passable, overhang = OnGround(context, x, z)
        if not passable or (clearance > 0 and
            (not OnGround(context, x + nx, z + nz) or not OnGround(context, x - nx, z - nz))) then return false end
        if not native_clear then
            if overhang then
                -- Only the marked shoreline may bypass the native ray. Keep
                -- native rejection for every contiguous run on real land tiles.
                if land_start ~= nil and not NativeClear(context, land_start, land_finish) then return false end
                land_start, land_finish = nil, nil
            else
                land_finish = { x = x, z = z }
                land_start = land_start or land_finish
            end
        end
    end
    return land_start == nil or NativeClear(context, land_start, land_finish)
end

local function SegmentDistanceSq(a, b, point)
    local dx, dz = b.x - a.x, b.z - a.z
    local length_sq = dx * dx + dz * dz
    local t = length_sq > 0
        and math.clamp(((point.x - a.x) * dx + (point.z - a.z) * dz) / length_sq, 0, 1) or 0
    return (a.x + t * dx - point.x) ^ 2 + (a.z + t * dz - point.z) ^ 2
end

local function BlocksSegment(context, blocker, a, b, interaction)
    local position = blocker.localpos or blocker
    if interaction then
        -- Players/creatures can stand over a drop. Only static bodies other
        -- than the target itself obstruct the final interaction.
        return not blocker.character and blocker.entity ~= context.target
            and SegmentDistanceSq(a, b, position) < blocker.physics_radius ^ 2
    end
    local radius_sq = blocker.radius ^ 2
    if SegmentDistanceSq(a, b, position) >= radius_sq then return false end
    -- A newly placed obstacle may overlap the car. Only an escape that moves
    -- monotonically away from that obstacle is legal.
    local start_sq = DistanceSq(a, position)
    return start_sq >= radius_sq or DistanceSq(b, position) <= start_sq
        or (a.x - position.x) * (b.x - a.x) + (a.z - position.z) * (b.z - a.z) < 0
end

local function BlockersClear(context, a, b, interaction)
    a, b = GeometryPoint(context, a), GeometryPoint(context, b)
    if not Covered(context, a, b) then return false end
    -- Traverse cells in ray order. A snapshot-local stamp deduplicates bodies
    -- spanning several cells without allocating a candidate list for every edge.
    local stamp = (context.stamp or 0) + 1
    context.stamp = stamp
    local x, z = math.floor(a.x / CELL_SIZE), math.floor(a.z / CELL_SIZE)
    local ex, ez = math.floor(b.x / CELL_SIZE), math.floor(b.z / CELL_SIZE)
    local dx, dz = b.x - a.x, b.z - a.z
    local sx, sz = dx >= 0 and 1 or -1, dz >= 0 and 1 or -1
    local tx = dx ~= 0 and ((x + (sx > 0 and 1 or 0)) * CELL_SIZE - a.x) / dx or math.huge
    local tz = dz ~= 0 and ((z + (sz > 0 and 1 or 0)) * CELL_SIZE - a.z) / dz or math.huge
    local stepx = dx ~= 0 and CELL_SIZE / math.abs(dx) or math.huge
    local stepz = dz ~= 0 and CELL_SIZE / math.abs(dz) or math.huge
    while true do
        Detail(context)
        local bucket = context.cells[CellKey(x, z)]
        if bucket ~= nil then
            for _, blocker in ipairs(bucket) do
                Detail(context)
                if blocker.stamp ~= stamp then
                    blocker.stamp = stamp
                    Detail(context)
                    if BlocksSegment(context, blocker, a, b, interaction) then return false end
                end
            end
        end
        if x == ex and z == ez then return true end
        if x ~= ex and (z == ez or tx < tz) then x, tx = x + sx, tx + stepx
        else z, tz = z + sz, tz + stepz end
    end
end

local function InteractionClear(context, point, goal)
    -- The final reach may extend onto visual shoreline outside native tiles.
    return BlockersClear(context, point, goal, true) and TerrainClear(context, point, goal, 0)
end

local function SegmentClear(context, a, b)
    return InRange(context, b) and BlockersClear(context, a, b, false)
        and TerrainClear(context, a, b, context.clearance)
end

local function Approach(context, point, goal, arrive)
    local length = math.sqrt(DistanceSq(point, goal))
    if length <= arrive then
        -- A* nodes contain search metadata and are not Vector3 instances.
        return InteractionClear(context, point, goal) and Vector3(point.x, 0, point.z) or nil
    end
    local stop = math.max(0, arrive - CLEARANCE)
    local endpoint = Vector3(goal.x + (point.x - goal.x) / length * stop, 0,
        goal.z + (point.z - goal.z) / length * stop)
    return SegmentClear(context, point, endpoint)
        and InteractionClear(context, endpoint, goal) and endpoint or nil
end

local function GapPoints(context)
    local cells, seen = {}, {}
    if not context.refine then return cells end
    for _, a in ipairs(context.blockers) do
        Detail(context)
        if not a.character then
            local pa = a.localpos or a
            for _, b in ipairs(Nearby(context, pa, a.radius + GRID)) do
                Detail(context)
                if b.id > a.id and not b.character then
                    local pb = b.localpos or b
                    local distance = math.sqrt(DistanceSq(pa, pb))
                    local gap = distance - a.radius - b.radius
                    if gap > .000001 and gap <= GRID then
                        -- Midpoint of the free interval between inflated bodies.
                        -- Its position follows obstacle geometry, not grid phase.
                        local t = (a.radius + gap / 2) / distance
                        local point = { x = pa.x + (pb.x - pa.x) * t, y = 0,
                            z = pa.z + (pb.z - pa.z) * t }
                        local key = string.format("p:%.6f:%.6f", point.x, point.z)
                        if not seen[key] and SegmentClear(context, point, point) then
                            seen[key], point.key = true, key
                            local cell = CellKey(math.floor(point.x / CELL_SIZE), math.floor(point.z / CELL_SIZE))
                            if cells[cell] == nil then cells[cell] = {} end
                            table.insert(cells[cell], point)
                        end
                    end
                end
            end
        end
    end
    return cells
end

local function Smooth(context, steps)
    local result, index = { steps[1] }, 1
    while index < #steps - 1 do
        local next_index = index + 1
        -- Stop at the first obstructed shortcut. Testing from the destination
        -- backwards at every bend is quadratic on long switchbacks.
        for i = index + 2, #steps - 1 do
            SpendBudget()
            if not SegmentClear(context, steps[index], steps[i]) then break end
            next_index = i
        end
        table.insert(result, steps[next_index])
        index = next_index
    end
    table.insert(result, steps[#steps])
    return result
end

local function Push(heap, node, score)
    local entry = { node = node, cost = node.cost, score = score }
    local index = #heap + 1
    while index > 1 do
        local parent = math.floor(index / 2)
        if heap[parent].score <= entry.score then break end
        heap[index], index = heap[parent], parent
    end
    heap[index] = entry
end

local function Pop(heap)
    local first, last = heap[1], table.remove(heap)
    if #heap > 0 then
        local index = 1
        while index * 2 <= #heap do
            local child = index * 2
            if child < #heap and heap[child + 1].score < heap[child].score then child = child + 1 end
            if last.score <= heap[child].score then break end
            heap[index], index = heap[child], child
        end
        heap[index] = last
    end
    return first
end

local function CoarseBounds(index)
    local stride = GRID / FINE_GRID
    local low, high = math.floor(index / stride) * stride, math.ceil(index / stride) * stride
    if low == high then low, high = low - stride, high + stride end
    return low, high, stride
end

local function Search(context, start, goal, arrive)
    local first = { x = start.x, y = 0, z = start.z, i = 0, j = 0, cost = 0 }
    local nodes, heap, refinements = { ["0:0"] = first }, {}, {}
    local gaps = GapPoints(context)
    local has_gaps = next(gaps) ~= nil
    local remaining, since_refine = MAX_NODES, 0
    local function Connect(node, nextnode, check_clearance)
        -- A circular work boundary alone needs no dense ring of fine nodes.
        -- Obstacle/terrain rejection inside it still triggers local refinement.
        if not InRange(context, nextnode) then return true end
        local cost = node.cost + math.sqrt(DistanceSq(node, nextnode))
        local improves = not nextnode.closed and cost < nextnode.cost
        if check_clearance or improves then
            if not SegmentClear(context, node, nextnode) then return false end
            if improves then
                nextnode.cost, nextnode.parent = cost, node
                local distance = math.max(0, math.sqrt(DistanceSq(nextnode, goal)) - arrive)
                Push(heap, nextnode, cost + HEURISTIC_WEIGHT * distance)
            end
        end
        return true
    end
    local function Visit(node, i, j, check_clearance)
        local key = i .. ":" .. j
        if nodes[key] == nil then
            nodes[key] = { x = start.x + i * FINE_GRID, y = 0, z = start.z + j * FINE_GRID,
                i = i, j = j, cost = math.huge }
        end
        return Connect(node, nodes[key], check_clearance)
    end
    local function Refine(node)
        SpendBudget()
        if node.gap then
            -- Join the existing lattice; never spawn shifted fine grids.
            for i = math.floor(node.i), math.ceil(node.i) do
                for j = math.floor(node.j), math.ceil(node.j) do Visit(node, i, j, false) end
            end
        else
            for _, direction in ipairs(DIRECTIONS) do
                Visit(node, node.i + direction[1], node.j + direction[2], false)
            end
        end
    end
    Push(heap, first, 0)
    while #heap > 0 or #refinements > 0 do
        -- Prefer coarse edges and gap centres. Give narrow entrances regular
        -- turns even if open land still offers a much longer way around.
        if #refinements > 0 and (#heap == 0 or since_refine >= REFINE_INTERVAL) then
            Refine(Pop(refinements).node)
            since_refine = 0
        end
        local entry = #heap > 0 and Pop(heap) or nil
        local node = entry and entry.node
        if node ~= nil and not node.closed and node.cost == entry.cost then
            if remaining == 0 then return nil, "search_limit" end
            SpendBudget()
            node.closed = true
            remaining = remaining - 1
            since_refine = since_refine + 1
            local endpoint = Approach(context, node, goal, arrive)
            if endpoint ~= nil then
                local reverse = { endpoint }
                while node ~= nil do
                    table.insert(reverse, Vector3(node.x, 0, node.z))
                    node = node.parent
                end
                local steps = {}
                for i = #reverse, 1, -1 do table.insert(steps, reverse[i]) end
                table.insert(steps, goal)
                return Smooth(context, steps)
            end
            local imin, imax, stride = CoarseBounds(node.i)
            local jmin, jmax = CoarseBounds(node.j)
            local blocked = false
            for i = imin, imax, stride do
                for j = jmin, jmax, stride do
                    -- Once refinement is scheduled, only improving edges need testing.
                    if (i ~= node.i or j ~= node.j) and not Visit(node, i, j, context.refine and not blocked) then
                        blocked = true
                    end
                end
            end
            if blocked then
                -- Schedule each closed node only once. Ordering by proximity
                -- avoids refining the entire approach to a distant bottleneck.
                Push(refinements, node, DistanceSq(node, goal))
            end
            if has_gaps and blocked then
                for _, point in ipairs(Nearby(context, node, GRID * 2, gaps)) do
                    Detail(context)
                    if DistanceSq(node, point) <= (GRID * 2) ^ 2 then
                        local nextnode = nodes[point.key]
                        if nextnode == nil then
                            nextnode = { x = point.x, y = 0, z = point.z, cost = math.huge, gap = true,
                                i = (point.x - start.x) / FINE_GRID, j = (point.z - start.z) / FINE_GRID }
                            nodes[point.key] = nextnode
                        end
                        Connect(node, nextnode, false)
                    end
                end
            end
        elseif entry ~= nil then
            Detail(context) -- stale heap entry superseded by a cheaper edge
        end
    end
    return nil, "unreachable"
end

local function Plan(context, start, goal, arrive)
    local endpoint = Approach(context, start, goal, arrive)
    if endpoint ~= nil then return { start, endpoint, goal } end
    return Search(context, start, goal, arrive)
end

local function PauseMovement(locomotor)
    locomotor:StopMoving()
    local state = locomotor._ac_navigation
    if state ~= nil and state.refreshing and state.refresh_paused == nil then
        state.refresh_paused = GetTime()
    end
    if not locomotor._ac_navigation_paused then
        locomotor._ac_navigation_paused = true
        locomotor.inst:PushEvent("locomote")
    end
end

local function CancelSearch(state)
    if state ~= nil then
        state.search, state.locomotor, state.context, state.dest, state.target, state.action = nil, nil, nil, nil, nil, nil
        state.refresh_search = nil
        state.searching, state.refreshing = false, false
    end
end

local function CompleteSearch(state, context, steps, goal)
    local locomotor = state.locomotor
    state.search, state.searching = nil, false
    state.context, state.failed = context, steps == nil
    state.validate = true
    state.progress = steps ~= nil and LocalPoint(context.platform, locomotor.inst:GetPosition()) or locomotor.inst:GetPosition()
    state.progress_time, state.nextcheck = GetTime(), GetTime() + RECHECK
    state.snapshot_time = context.snapshot_time
    state.goal = goal
    if steps ~= nil then
        state.localsteps = steps
        local worldsteps = {}
        for i, step in ipairs(steps) do worldsteps[i] = WorldPoint(context.platform, step) end
        locomotor.path = { steps = worldsteps, currentstep = 2 }
    end
    locomotor.inst.components.ac_worker:Trace(steps ~= nil and "path_found" or "path_failed", state.target,
        steps ~= nil and "waypoints=" .. tostring(#steps) or state.failure_reason)
end

local function PumpRefreshes()
    -- A snapshot can span slices/frames. Reserve at most half a frame for FIFO
    -- refreshes, leaving searches a turn even in unusually dense scenes.
    while scheduler.remaining > 0 and scheduler.refresh_remaining > 0
        and scheduler.refresh_head <= scheduler.refresh_tail do
        local state = scheduler.refresh_queue[scheduler.refresh_head]
        local locomotor = state.locomotor
        local finished = true
        if locomotor ~= nil and locomotor._ac_navigation == state and locomotor.dest == state.dest
            and locomotor.inst:IsValid() and locomotor.inst.components.ac_worker:IsWorking()
            and locomotor.dest:IsValid() then
            local platform = state.context.platform
            if locomotor.inst:GetCurrentPlatform() ~= platform
                or (platform ~= nil and not platform:IsValid()) then
                state.failed, state.failure_reason = true, "platform_changed"
            else
                if state.refresh_search == nil then
                    if scheduler.refreshes == 0 then break end
                    scheduler.refreshes = scheduler.refreshes - 1
                    state.refresh_search = coroutine.create(function()
                        SpendBudget()
                        return Context(locomotor.inst, state.radius, state.target, state)
                    end)
                end
                local quota = math.min(SEARCH_SLICE, scheduler.remaining, scheduler.refresh_remaining)
                scheduler.slice = quota
                local ok, context = coroutine.resume(state.refresh_search)
                assert(ok, context)
                local spent = quota - scheduler.slice
                scheduler.remaining = scheduler.remaining - spent
                scheduler.refresh_remaining = scheduler.refresh_remaining - spent
                if spent > 0 and state.refresh_paused ~= nil then
                    locomotor.inst.components.ac_worker:RecordActionProgress(state.action)
                end
                finished = coroutine.status(state.refresh_search) == "dead"
                if finished then
                    context.budgeted = false
                    state.refresh_search, state.refreshing = nil, false
                    state.context, state.snapshot_time = context, context.snapshot_time
                    -- Only actual stopped time is exempt from stuck detection.
                    if state.refresh_paused ~= nil then
                        state.progress_time = state.progress_time + GetTime() - state.refresh_paused
                        state.refresh_paused = nil
                    end
                    state.validate = true
                end
            end
        else
            CancelSearch(state)
        end
        if finished then
            scheduler.refresh_queue[scheduler.refresh_head] = nil
            scheduler.refresh_head = scheduler.refresh_head + 1
        end
    end
    if scheduler.refresh_head > scheduler.refresh_tail then
        scheduler.refresh_queue, scheduler.refresh_head, scheduler.refresh_tail = {}, 1, 0
    end
end

local function PumpSearches()
    local tick = math.floor(GetTime() / FRAMES + .5)
    if scheduler == nil or scheduler.world ~= TheWorld then
        scheduler = { world = TheWorld, queue = {}, head = 1, tail = 0,
            refresh_queue = {}, refresh_head = 1, refresh_tail = 0 }
    end
    if scheduler.tick ~= tick then
        scheduler.tick, scheduler.remaining, scheduler.refreshes = tick, FRAME_BUDGET, 1
        scheduler.refresh_remaining, scheduler.snapshots = FRAME_BUDGET / 2, SNAPSHOTS_PER_FRAME
    end
    -- Reserve a turn for waiting rechecks before searches spend the frame budget.
    PumpRefreshes()
    while scheduler.remaining > 0 and scheduler.head <= scheduler.tail do
        local state = scheduler.queue[scheduler.head]
        scheduler.queue[scheduler.head] = nil
        scheduler.head = scheduler.head + 1
        local locomotor = state.locomotor
        if locomotor ~= nil and locomotor._ac_navigation == state and locomotor.dest == state.dest
            and locomotor.inst:IsValid() and locomotor.inst.components.ac_worker:IsWorking()
            and locomotor.dest:IsValid() then
            local context = state.context
            if context ~= nil and (locomotor.inst:GetCurrentPlatform() ~= context.platform
                or (context.platform ~= nil and not context.platform:IsValid())) then
                state.search, state.searching, state.failed = nil, false, true
                state.failure_reason = "platform_changed"
            else
                local quota = math.min(SEARCH_SLICE, scheduler.remaining)
                scheduler.slice = quota
                local ok, result, steps, goal = coroutine.resume(state.search)
                assert(ok, result)
                local spent = quota - scheduler.slice
                scheduler.remaining = scheduler.remaining - spent
                if spent > 0 then
                    -- Search work, not total queue age, keeps this action alive.
                    -- The shared frame budget and per-search node cap still apply.
                    locomotor.inst.components.ac_worker:RecordActionProgress(state.action)
                end
                if coroutine.status(state.search) == "dead" then
                    CompleteSearch(state, result, steps, goal)
                else
                    scheduler.tail = scheduler.tail + 1
                    scheduler.queue[scheduler.tail] = state
                end
            end
        else
            CancelSearch(state)
        end
    end
    if scheduler.head > scheduler.tail then scheduler.queue, scheduler.head, scheduler.tail = {}, 1, 0 end
end

local function FindPath(locomotor)
    local inst, worker = locomotor.inst, locomotor.inst.components.ac_worker
    if locomotor.dest == nil or not locomotor.dest:IsValid() then return end
    local previous = locomotor._ac_navigation
    if previous ~= nil and previous.dest == locomotor.dest and previous.searching then
        PumpSearches()
        return
    end
    if previous ~= nil and previous.dest ~= locomotor.dest then previous = nil end
    local kind = worker.pending ~= nil and worker.pending.kind or nil
    local radius = worker.radius + ((kind == "pickup" or kind == "hammer") and 2 or 0)
    local start = inst:GetPosition()
    -- A car restored outside its range or returning from drop tolerance may move
    -- inward without expanding its allowed distance beyond the starting point.
    radius = math.max(radius, previous ~= nil and previous.radius or
        math.sqrt(DistanceSq(start, worker:GetHome())))
    local target = worker.pending ~= nil and worker.pending.action.target or locomotor.dest.inst
    CancelSearch(locomotor._ac_navigation)
    locomotor:ResetPath()
    local state = { dest = locomotor.dest, locomotor = locomotor, target = target, radius = radius,
        action = locomotor.bufferedaction,
        searching = true, step = 2, dt = previous ~= nil and previous.dt or FRAMES,
        nextplan = GetTime() + RECHECK,
        retries = previous ~= nil and previous.retries or 0 }
    locomotor._ac_navigation = state
    -- Snapshot/query work starts only after obtaining the shared frame budget.
    -- Round-robin slices prevent a crowd of unreachable targets blocking one tick.
    state.search = coroutine.create(function()
        SpendBudget()
        local context = Context(inst, radius, target, state)
        local platform = context.platform
        if inst:GetCurrentPlatform() ~= platform or (platform ~= nil and not platform:IsValid()) then
            state.failure_reason, context.budgeted = "platform_changed", false
            return context, nil, start
        end
        -- Keep the entire in-progress search in the boat's coordinate system.
        -- Map queries project into its current pose, even after a yielded frame.
        if platform ~= nil then
            context.local_coordinates = true
            context.home = context.localhome
        end
        local goal = LocalPoint(platform, Vector3(state.dest:GetPoint()))
        local steps, reason = Plan(context, LocalPoint(platform, inst:GetPosition()), goal, locomotor.arrive_dist)
        if steps == nil then
            -- No movement to validate. The next retry takes a new snapshot.
            state.failure_reason, context.budgeted = reason, false
            return context, nil, goal
        end
        SpendBudget()
        -- Obstacles may change while queued; validate against a fresh snapshot
        -- before resuming movement, not after the next periodic recheck.
        local fresh = Context(inst, radius, target, state)
        fresh.budgeted = false
        if fresh.platform ~= platform or (platform ~= nil and not platform:IsValid()) then
            state.failure_reason, steps = "platform_changed", nil
        end
        return fresh, steps, goal
    end)
    PumpSearches()
    scheduler.tail = scheduler.tail + 1
    scheduler.queue[scheduler.tail] = state
    PumpSearches()
    if state.searching then PauseMovement(locomotor) end
end

local function Reject(locomotor, reason)
    local worker = locomotor.inst.components.ac_worker
    local had_job = worker.pending ~= nil
    worker:Cancel(false, reason or "unreachable")
    -- Home failures throttle only return retries. New work may still start at once.
    -- Clear also notifies a home WALKTO's native failure listeners.
    worker.nextscan = 0
    if not had_job then worker:BackoffHome() end
end

local function NextPoint(locomotor)
    local path = locomotor.path
    local state = locomotor._ac_navigation
    local goal = Vector3(locomotor.dest:GetPoint())
    if path ~= nil and path.steps ~= nil and state.step < #path.steps
        and (state.step < #path.steps - 1
            or DistanceSq(LocalPoint(state.context.platform, goal), state.goal) < .00000001) then
        return path.steps[state.step]
    end
    -- Only replace the final approach when the target moves. A static endpoint
    -- may approach a shoreline tangentially rather than along the current ray.
    return Approach(state.context, locomotor.inst:GetPosition(), goal, locomotor.arrive_dist)
end

local function AtGoal(locomotor)
    local state, start = locomotor._ac_navigation, locomotor.inst:GetPosition()
    local goal = Vector3(locomotor.dest:GetPoint())
    return DistanceSq(start, goal) <= locomotor.arrive_dist ^ 2
        and InteractionClear(state.context, start, goal)
end

local function RouteClear(locomotor)
    local state, start = locomotor._ac_navigation, locomotor.inst:GetPosition()
    if not InRange(state.context, start) then return false end
    if AtGoal(locomotor) then return true end
    local nextpoint = NextPoint(locomotor)
    if not InRange(state.context, start) or nextpoint == nil then return false end
    local platform = state.context.platform
    local localstart, localnext = LocalPoint(platform, start), LocalPoint(platform, nextpoint)
    local segment = state.segment
    if segment ~= nil and segment.context == state.context and DistanceSq(segment.finish, localnext) < .00000001 then
        local dx, dz = segment.finish.x - segment.start.x, segment.finish.z - segment.start.z
        local length_sq = dx * dx + dz * dz
        local t = length_sq > 0
            and ((localstart.x - segment.start.x) * dx + (localstart.z - segment.start.z) * dz) / length_sq or 0
        local nearest = { x = segment.start.x + t * dx, z = segment.start.z + t * dz }
        -- Reuse a validated segment only while physics follows that exact line.
        -- A new waypoint, obstacle snapshot or sideways displacement rechecks it.
        if t >= 0 and t <= 1 and DistanceSq(nearest, localstart) < .00000001 then return true end
    end
    local clear = SegmentClear(state.context, start, nextpoint)
    state.segment = clear and { context = state.context, start = localstart, finish = localnext } or nil
    return clear
end

local function Advance(locomotor, dt)
    local state, path = locomotor._ac_navigation, locomotor.path
    if path == nil or path.steps == nil or AtGoal(locomotor) then return end
    local start = locomotor.inst:GetPosition()
    local speed = locomotor.wantstorun and locomotor:GetRunSpeed() or locomotor:GetWalkSpeed()
    local tolerance = math.max(.15, speed * (dt or 0))
    while state.step < #path.steps - 1
        and DistanceSq(start, path.steps[state.step]) <= tolerance ^ 2
        and SegmentClear(state.context, start, path.steps[state.step + 1]) do
        state.step = state.step + 1
    end
    path.currentstep = state.step
end

function M.Attach(inst)
    local locomotor = inst.components.locomotor
    if locomotor._ac_navigation_attached then return end
    locomotor._ac_navigation_attached = true
    local onupdate, stop = locomotor.OnUpdate, locomotor.Stop
    local clear, wants_to_move_forward = locomotor.Clear, locomotor.WantsToMoveForward
    local set_move_dir, set_motor_speed = locomotor.SetMoveDir, locomotor.SetMotorSpeed
    locomotor.ac_can_interact = function(self, target)
        local point, goal = inst:GetPosition(), target:GetPosition()
        -- Arrival clears the route before the work animation. Rebuild a small
        -- contact snapshot; the former route snapshot cannot validate new walls.
        local context = Context(inst, math.sqrt(DistanceSq(point, goal)), target)
        return InteractionClear(context, point, goal)
    end
    locomotor.FindPath = FindPath
    locomotor.Stop = function(self, ...)
        CancelSearch(self._ac_navigation)
        self._ac_navigation = nil
        self._ac_steer_point = nil
        self._ac_navigation_paused = nil
        return stop(self, ...)
    end
    locomotor.Clear = function(self, ...)
        CancelSearch(self._ac_navigation)
        self._ac_navigation, self._ac_navigation_paused = nil, nil
        return clear(self, ...)
    end
    if wants_to_move_forward ~= nil then
        locomotor.WantsToMoveForward = function(self, ...)
            return not self._ac_navigation_paused and wants_to_move_forward(self, ...)
        end
    end
    locomotor.SetMoveDir = function(self, direction, ...)
        if self._ac_steer_point ~= nil then
            local point = self._ac_steer_point
            -- Native path steps are coordinate tables without Vector3 methods.
            direction = inst:GetAngleToPoint(point.x, point.y or 0, point.z)
        end
        return set_move_dir(self, direction, ...)
    end
    locomotor.SetMotorSpeed = function(self, speed)
        local state = self._ac_navigation
        if self._ac_navigation_paused or (state ~= nil and state.searching) then speed = 0 end
        if speed > 0 and state ~= nil and self.dest ~= nil and not AtGoal(self) then
            local point = NextPoint(self)
            if point ~= nil then
                local distance = math.sqrt(DistanceSq(inst:GetPosition(), point))
                speed = math.min(speed, distance / math.max(state.dt or FRAMES, FRAMES))
            end
        end
        -- WalkForward on animation-cycle re-entry uses this same cap, so it
        -- cannot undo the near-corner speed limit after locomotor's update.
        return set_motor_speed(self, speed)
    end
    locomotor.OnUpdate = function(self, dt, arrive_check_only)
        PumpSearches()
        local state = self._ac_navigation
        if state ~= nil and self.dest ~= nil then
            if not self.dest:IsValid() then inst.components.ac_worker:Cancel(true, "target_changed") return end
            if state.searching then PauseMovement(self) return end
            if state.context == nil then self:Clear() return end
            if state.failed then Reject(self, state.failure_reason) return end
            state.dt = math.max(dt or 0, FRAMES)
            local platform = state.context.platform
            if inst:GetCurrentPlatform() ~= platform
                or (platform ~= nil and not platform:IsValid()) then Reject(self, "platform_changed") return end
            if platform ~= nil and self.path ~= nil then
                state.context.home = inst.components.ac_worker:GetHome()
                for i, point in ipairs(state.localsteps) do
                    self.path.steps[i] = WorldPoint(platform, point)
                end
            end
            local time = GetTime()
            -- A native arrival-only update may skip routine work, but must not
            -- dispatch an action using an expired obstacle snapshot.
            local expired = time - state.snapshot_time >= MAX_SNAPSHOT_AGE
            if not state.refreshing and (expired or (not arrive_check_only
                and not state.validate and time >= state.nextcheck)) then
                state.refreshing = true
                scheduler.refresh_tail = scheduler.refresh_tail + 1
                scheduler.refresh_queue[scheduler.refresh_tail] = state
                PumpSearches()
                if state.failed then Reject(self, state.failure_reason) return end
            end
            if state.refreshing then
                local goal = Vector3(self.dest:GetPoint())
                local arrive = math.max(self.arrive_dist or 0, self:GetRunSpeed() * (dt or 0) * .5)
                -- Continue the validated route during a short background queue.
                -- Expired snapshots, changed goals and interaction arrival need
                -- a fresh check before movement or native action dispatch.
                if time - state.snapshot_time >= MAX_SNAPSHOT_AGE
                    or DistanceSq(LocalPoint(platform, goal), state.goal) > GOAL_TOLERANCE ^ 2
                    or DistanceSq(inst:GetPosition(), goal) <= arrive ^ 2 then
                    PauseMovement(self)
                    return
                end
            end
            if state.validate then
                state.validate = nil
                state.nextcheck = time + RECHECK
                local point = LocalPoint(platform, inst:GetPosition())
                local moved = DistanceSq(point, state.progress) >= .1 ^ 2
                local stuck = not moved and time - state.progress_time >= STUCK_TIME
                if moved then
                    state.progress, state.progress_time = point, time
                    inst.components.ac_worker:RecordActionProgress(state.action)
                end
                local goal = LocalPoint(platform, Vector3(self.dest:GetPoint()))
                if stuck or DistanceSq(goal, state.goal) > GOAL_TOLERANCE ^ 2 or not RouteClear(self) then
                    if stuck then
                        state.retries = state.retries + 1
                        state.progress_time = time
                    end
                    if state.retries > 2 then Reject(self, "stuck") return end
                    FindPath(self)
                    if self._ac_navigation.searching then PauseMovement(self) return end
                    if self._ac_navigation.failed then Reject(self, self._ac_navigation.failure_reason) return end
                    state = self._ac_navigation
                end
            end
            Advance(self, dt)
            if not RouteClear(self) then
                if time < state.nextplan then PauseMovement(self) return end
                FindPath(self)
                if self._ac_navigation.searching then PauseMovement(self) return end
                if self._ac_navigation.failed then Reject(self, self._ac_navigation.failure_reason) return end
            end
            if self._ac_navigation_paused then
                self._ac_navigation_paused = nil
                inst:PushEvent("locomote")
            end
            if not AtGoal(self) then self._ac_steer_point = NextPoint(self) end
        end
        local arrive_dist = self.arrive_dist
        -- Do not let distance alone interact through water or a nearby obstacle.
        local goal = self.dest ~= nil and Vector3(self.dest:GetPoint()) or nil
        local native_arrive = math.max(arrive_dist or 0, self:GetRunSpeed() * (dt or 0) * .5)
        local defer_arrival = self._ac_navigation ~= nil and goal ~= nil
            and DistanceSq(inst:GetPosition(), goal) <= native_arrive ^ 2
            and not InteractionClear(self._ac_navigation.context, inst:GetPosition(), goal)
        if defer_arrival then self.arrive_dist = 0 end
        onupdate(self, defer_arrival and 0 or dt, arrive_check_only)
        self.arrive_dist = arrive_dist
        local steer = self._ac_steer_point
        self._ac_steer_point = nil
        state = self._ac_navigation
        if state ~= nil and self.dest ~= nil and self.path ~= nil then
            -- Native .7-unit corner skipping must not replace our safe waypoint.
            self.path.currentstep = state.step
            if steer ~= nil and not arrive_check_only and inst.sg:HasStateTag("moving") then
                local speed = self.wantstorun and self:GetRunSpeed() or self:GetWalkSpeed()
                local distance = math.sqrt(DistanceSq(inst:GetPosition(), steer))
                self:SetMotorSpeed(math.min(speed, distance / math.max(dt or 0, FRAMES)))
            end
        end
    end
end

return M
