-- "Craft with parts": works out which parts of a recipe have to be crafted first, and crafts them one after another.
-- Also keeps the list behind the crafting screen's "previous recipe" button.
-- Pure Lua: no game access, so selftest.lua can cover it.
--
-- No-spoiler rule: only recipes the player has unlocked are planned with, and an ingredient the game shows as "?" is
-- never named, looked up or crafted.
local M = {}

-- Planning --------------------------------------------------------------------------------------------------------

local MAX_LOOKUPS = 3000    -- gives up on absurdly large trees instead of stalling the game

-- recipe: { id = string, row = item row, output = int, bench = bool (the needed bench is in range), needs = { need } }
-- need: { row = string, count = int, hidden = bool, options = { row, ... } | nil }     as in logic.lua
-- recipesFor: function(row) -> the unlocked recipes that make an item, in the order to try them
-- carried: { [row] = count }
-- times: how often to craft the recipe itself
-- Returns { steps = { { id, row, output, crafts } }, missing = { [row] = count }, benches = { [row] = true },
--   unknown = bool, substitute = bool }. The recipe itself is the last step. The plan works if M.ready(plan).
function M.plan(recipe, recipesFor, carried, times)
    local lookups = 0
    local state = { stock = {}, surplus = {}, steps = {}, missing = {}, benches = {}, flexible = {}, bad = 0 }
    for row, count in pairs(carried) do state.stock[row] = count end

    local function copy(s)
        local c = { bad = s.bad }
        for _, key in ipairs({ "stock", "surplus", "steps", "missing", "benches", "flexible" }) do
            c[key] = {}
            for k, v in pairs(s[key]) do c[key][k] = v end
        end
        c.unknown = s.unknown
        return c
    end
    local function take(from, row, count)
        local n = math.min(from[row] or 0, count)
        if n > 0 then from[row] = from[row] - n end
        return count - n
    end

    local craft
    -- path: the items being made further up, so that recipes that need each other do not go round in circles.
    local function obtain(s, need, times, path)
        local count = math.max(need.count or 1, 1) * times
        if need.hidden ~= false or not (need.row or need.options) then
            s.unknown, s.bad = true, s.bad + 1
            return s
        end
        if need.options then
            s.flexible[#s.flexible + 1] = { options = need.options, count = count }
            return s
        end
        local short = take(s.surplus, need.row, take(s.stock, need.row, count))
        if short == 0 then return s end

        local best, benchMissing
        lookups = lookups + 1
        if not path[need.row] and lookups < MAX_LOOKUPS then
            for _, r in ipairs(recipesFor(need.row)) do
                if r.bench then
                    local try = craft(copy(s), r, math.ceil(short / r.output), path)
                    if not best or try.bad < best.bad then best = try end
                    if best.bad == s.bad then break end
                else
                    benchMissing = true
                end
            end
        end
        if best then
            best.surplus[need.row] = best.surplus[need.row] - short
            return best
        end
        s.missing[need.row] = (s.missing[need.row] or 0) + short
        s.bad = s.bad + 1
        if benchMissing then s.benches[need.row] = true end
        return s
    end
    function craft(s, r, crafts, path)
        local below = { [r.row] = true }
        for row in pairs(path) do below[row] = true end
        for _, need in ipairs(r.needs) do s = obtain(s, need, crafts, below) end
        s.steps[#s.steps + 1] = { id = r.id, row = r.row, output = r.output, crafts = crafts }
        s.surplus[r.row] = (s.surplus[r.row] or 0) + crafts * r.output
        return s
    end
    state = craft(state, recipe, times or 1, {})

    -- "Any of these" comes last, from what is left of the carried items: nothing is crafted for it.
    table.sort(state.flexible, function(a, b) return #a.options < #b.options end)
    local substitute = false
    for _, f in ipairs(state.flexible) do
        local short = f.count
        for _, row in ipairs(f.options) do short = take(state.stock, row, short) end
        if short > 0 then substitute = true end
    end
    return { steps = state.steps, missing = state.missing, benches = state.benches, unknown = state.unknown == true,
        substitute = substitute }
end

function M.ready(plan)
    return next(plan.missing) == nil and not plan.unknown and not plan.substitute
end

-- How often the recipe can be crafted, parts included: 0 to M.MAX_TIMES, which is the game's own limit.
M.MAX_TIMES = 10
function M.most(recipe, recipesFor, carried)
    local low, high = 0, M.MAX_TIMES
    while low < high do
        local middle = math.ceil((low + high) / 2)
        if M.ready(M.plan(recipe, recipesFor, carried, middle)) then low = middle else high = middle - 1 end
    end
    return low
end

-- Whether there is anything to say: the game itself already shows it when no part has to be crafted.
function M.useful(plan) return #plan.steps > 1 or next(plan.benches) ~= nil end

local MAX_NAMES = 4
local function list(counts, order, nameOf)
    local out = {}
    for i, row in ipairs(order) do
        if i > MAX_NAMES then out[#out + 1] = string.format("%d more", #order - MAX_NAMES); break end
        out[#out + 1] = string.format("%dx %s", counts[row], nameOf(row))
    end
    return table.concat(out, ", ")
end

-- The lines under the button. nameOf: function(row) -> the item's name
function M.describe(plan, nameOf)
    local lines, counts, order = {}, {}, {}
    for i = 1, #plan.steps - 1 do
        local step = plan.steps[i]
        if not counts[step.row] then counts[step.row] = 0; order[#order + 1] = step.row end
        counts[step.row] = counts[step.row] + step.crafts * step.output
    end
    local missing, elsewhere = {}, {}
    for row in pairs(plan.missing) do
        local to = plan.benches[row] and elsewhere or missing
        to[#to + 1] = row
    end
    table.sort(missing); table.sort(elsewhere)
    if #missing > 0 then lines[#lines + 1] = "Missing: " .. list(plan.missing, missing, nameOf) end
    if #elsewhere > 0 then lines[#lines + 1] = "Needs another bench: " .. list(plan.missing, elsewhere, nameOf) end
    if plan.substitute then lines[#lines + 1] = "Missing an \"any of these\" ingredient" end
    if plan.unknown then lines[#lines + 1] = "Needs something you haven't discovered" end
    if #order > 0 then lines[#lines + 1] = "Parts to craft: " .. list(counts, order, nameOf) end
    return table.concat(lines, "\n")
end

-- Crafting --------------------------------------------------------------------------------------------------------

-- Works like a player: select a recipe, press craft, wait. The game keeps its own timer and checks.
-- Everything is crafted one at a time. The game's own count is no use here: after each craft the game deselects a recipe
-- that is not in the list on the screen, such as a part from another category, and then stops.
-- M.tick is called every tick with io, the crafting screen:
--   select(id), selected() -> id or nil, start(), allowed(), crafting(), count(row)
--   cancelled()    the current craft was cancelled, by the player or by the game
--   byPlayer()     the player is on the game's own craft button, so a cancel was theirs
--   sent()         the current craft's timer is over and the craft has been requested
-- The game cancels crafting and deselects the recipe by itself when it refreshes its list, for example when a crafted
-- part unlocks a recipe to research. The step is then tried again.
local SETTLE = 3            -- ticks; the game's list reacts to a new selection a little later
local LAST_WAIT = 10        -- ticks to wait for the item itself, which may end up somewhere other than the backpack
local RETRIES = 5           -- per craft
local PATIENCE = 120        -- ticks to wait for the game, for example for a crafted item to arrive from the host

function M.start(plan)
    return { steps = plan.steps, at = 1, left = plan.steps[1].crafts, phase = "select", waited = 0, retries = 0 }
end

-- Ends the run. The player gets the recipe they started from back, unless they chose another one.
function M.stop(run, reason, keepSelection)
    if run.phase == "return" or run.finished then return end
    run.reason = reason
    run.phase = "return"
    if keepSelection then run.finished = true end
end

function M.tick(run, io)
    if run.finished then return end
    local step = run.steps[run.at]
    local function to(phase) run.phase, run.waited = phase, 0 end
    local function again()
        run.retries = run.retries + 1
        if run.retries > RETRIES then return M.stop(run, "disturbed") end
        to("select")
    end
    run.waited = run.waited + 1

    if run.phase == "select" then
        if io.crafting() then
            if run.waited > PATIENCE then M.stop(run, "busy", true) end
            return
        end
        io.select(step.id)
        to("settle")
    elseif run.phase == "settle" then
        if run.waited < SETTLE then return end
        local now = io.selected()
        if now == nil and not io.crafting() then return again() end
        if now ~= step.id or io.crafting() then return M.stop(run, "interrupted", true) end
        if not io.allowed() then
            if run.waited > PATIENCE then M.stop(run, "not allowed") end
            return
        end
        run.before, run.sent, run.lost = io.count(step.row), false, false
        io.start()
        if not io.crafting() then return M.stop(run, "not allowed") end
        to("craft")
    elseif run.phase == "craft" then
        if io.cancelled() then
            if not run.lost and io.byPlayer() then return M.stop(run, "cancelled") end
            run.lost = true
        elseif io.crafting() and io.sent() then
            run.sent = true
        end
        if not io.crafting() then to("arrive") end
    elseif run.phase == "arrive" then
        local last = run.at == #run.steps
        if io.count(step.row) < run.before + step.output then
            local lost = run.lost and not run.sent
            if run.waited <= ((lost or last and run.sent) and LAST_WAIT or PATIENCE) then return end
            -- A craft that was neither seen cancelled nor sent was most likely cancelled at the last moment.
            if lost or not run.sent and not last then return again() end
            if not last or not run.sent then return M.stop(run, "not received") end
        end
        run.left, run.retries = run.left - 1, 0
        if run.left <= 0 then
            if last then return to("return") end
            run.at = run.at + 1
            run.left = run.steps[run.at].crafts
        end
        to("select")
    elseif run.phase == "return" then
        if io.crafting() then return end        -- a cancelled craft ends when its timer does
        local target, now = run.steps[#run.steps].id, io.selected()
        local ours = now == nil
        for _, s in ipairs(run.steps) do if s.id == now then ours = true end end
        if ours and now ~= target then io.select(target) end
        run.finished = true
    end
end

local REASONS = { cancelled = "Cancelled", busy = "Stopped: already crafting",
    disturbed = "Stopped: the game kept interrupting", interrupted = "Stopped: another recipe was chosen",
    ["not allowed"] = "Stopped: an ingredient or the bench is gone",
    ["not received"] = "Stopped: a crafted part did not reach your inventory" }
function M.outcome(run) return run.reason and REASONS[run.reason] end

function M.progress(run, nameOf)
    local step = run.steps[run.at]
    local count = step.crafts > 1 and string.format(" (%d of %d)", step.crafts - run.left + 1, step.crafts) or ""
    return string.format("Step %d of %d: %s%s", run.at, #run.steps, nameOf(step.row), count)
end

-- Previous recipes ------------------------------------------------------------------------------------------------

-- The game remembers one previous recipe, and forgets it when going back. This keeps the rest.
-- history: { stack = { id, ... }, current = id }; current: the selected recipe; previous: the one the game remembers.
-- Returns the id the game should remember instead, if any.
local MAX_HISTORY = 50
function M.track(history, current, previous)
    local stack, last = history.stack, history.current
    if not current then return end
    if current ~= last then
        if previous then
            if stack[#stack] ~= previous then stack[#stack + 1] = previous end
            if #stack > MAX_HISTORY then table.remove(stack, 1) end
        elseif stack[#stack] == current then
            stack[#stack] = nil                 -- went back
        else
            for i = #stack, 1, -1 do stack[i] = nil end     -- picked from the list: a new start
        end
        history.current = current
    end
    if #stack > 0 and previous ~= stack[#stack] then return stack[#stack] end
end

return M
