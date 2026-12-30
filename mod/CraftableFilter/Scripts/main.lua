-- CraftableFilter: sorts the journal's soups, brews and concoctions into groups by what you carry and have discovered.
-- Right-clicking an ingredient in the inventory offers to show the recipes that use it, as an extra group on top; also
-- its distillation, once the player has distilled it.
-- Item tooltips also say in how many brews an item is used and what it distills to.
-- The crafting screen gets a button that crafts a recipe's missing parts first, and remembers all previous recipes.
-- Client-side only: it changes this player's own widgets, and crafts only through the game's own crafting screen.
local logic = require("logic")
local crafting = require("crafting")
local game = require("game")

local DEBUG = true          -- logs counts only, never item or recipe names
local TICK_MS = 30           -- while the inventory is open, so the menu option appears at once
local SLOW_TICKS = 8        -- pages, and a closed inventory, are only looked at every 8th tick
local MAX_ERRORS = 5

local function log(msg) print("[CraftableFilter] " .. tostring(msg) .. "\n") end

local tests, failed = require("selftest")()
log(string.format("self-test: %d checks, %d failed", tests, #failed))
for _, f in ipairs(failed) do log("  FAILED: " .. f) end
if #failed > 0 then return end

local NOUN = { soup = "SOUPS", brew = "BREWS", concoction = "CONCOCTIONS", distillation = "DISTILLATIONS" }
local GROUPS = { "NEW %s YOU CAN MAKE", "KNOWN %s YOU CAN MAKE", "NEW %s, MISSING INGREDIENTS", "OTHER KNOWN %s",
    "%s WITH UNKNOWN INGREDIENTS" }     -- numbered as in logic.group
local FOCUS_GROUP, FOCUS_CAPTION = 0, "%s USING THIS INGREDIENT"
local MENU_CAPTIONS = { soup = "Show soups using this", brew = "Show brews using this", concoction = "Show concoctions using this",
    distillation = "Show distillation" }
local FOCUS_GRACE = 30      -- ticks the page gets to open

local focus = nil           -- { kind, row, ticks }: the page and ingredient chosen in the right-click menu

local reported, lastReport = {}, nil

local function apply(page, carried)
    local entries, own = game.entries(page.panel)
    local cells, shown, errors, counts = {}, 0, 0, { [FOCUS_GROUP] = 0, 0, 0, 0, 0, 0 }
    local wanted = focus and focus.kind == page.kind and focus.row
    for i, w in ipairs(entries) do
        local entry
        local ok, c = pcall(function()
            entry = game.readEntry(page.kind, w)
            return logic.classify(entry, carried)
        end)
        if not ok then
            errors = errors + 1
            c = tostring(c)
            if DEBUG and not reported[c] then reported[c] = true; log("entry unreadable: " .. c) end
            entry, c = nil, logic.classify(nil)
        end
        local visible, rank = game.visible(w), logic.group(c)
        local group = wanted and logic.uses(entry, wanted) and FOCUS_GROUP or rank
        cells[i] = { shown = visible, group = group, rank = rank }
        if visible then shown = shown + 1; counts[group] = counts[group] + 1 end
    end
    local placed, bands = logic.layout(cells, page.columns)
    local headings = { [FOCUS_GROUP] = string.format("%s (%d)", FOCUS_CAPTION:format(NOUN[page.kind]), counts[FOCUS_GROUP]) }
    for group, caption in ipairs(GROUPS) do
        headings[group] = string.format("%s (%d)", caption:format(NOUN[page.kind]), counts[group])
    end
    game.arrange(page, entries, own, placed, bands, headings, log)
    if DEBUG then
        local report = string.format("%s: %d entries, %d shown (using it %d, groups %s), %d unreadable", page.kind,
            #entries, shown, counts[FOCUS_GROUP], table.concat(counts, "/"), errors)
        if report ~= lastReport then lastReport = report; log(report) end
    end
end

-- The distillation page keeps the game's own order; only the entry chosen in the right-click menu is moved to the top.
local function applyDistillations(page, player)
    local entries, own = game.entries(page.panel)
    local wanted = focus and focus.kind == page.kind and focus.row
    if not wanted and not own.Heading0 then return end
    local distilled = wanted and game.distilled(player)
    local items, count = {}, 0
    for i, w in ipairs(entries) do
        local visible = game.visible(w)
        local first = wanted and visible and logic.uses(game.readDistillation(w, distilled), wanted) or false
        items[i] = { height = visible and game.height(w) or 0, first = first }
        if first then count = count + 1 end
    end
    local shifts, headingShift = logic.stack(items, game.HEADING_HEIGHT)
    local caption = string.format("%s (%d)", FOCUS_CAPTION:format(NOUN[page.kind]), count)
    game.restack(page, entries, own, shifts, headingShift, caption, log)
    if DEBUG then
        local report = string.format("distillation: %d entries, %d moved to the top", #entries, count)
        if report ~= lastReport then lastReport = report; log(report) end
    end
end

-- Runs one feature; switches it off after repeated errors, without affecting the other.
local failures = {}
local function guard(feature, fn)
    if (failures[feature] or 0) >= MAX_ERRORS then return end
    local ok, err = pcall(fn)
    if ok then failures[feature] = 0; return end
    failures[feature] = (failures[feature] or 0) + 1
    log(feature .. " error: " .. tostring(err))
    if failures[feature] >= MAX_ERRORS then log(feature .. " switched off after repeated errors") end
end

local tick = 0
local slowestPlan = 5

local FACTS_TICKS = 60      -- how long the facts about the hovered item are kept
local facts                 -- { row, tick, lines }
local function describeHovered(player, tick)
    local tip, row = game.hoveredTooltip(player)
    if not tip then return end
    if not facts or facts.row ~= row or tick - facts.tick > FACTS_TICKS then
        facts = { row = row, tick = tick, lines = logic.tooltipLines(game.itemFacts(player, row, logic.uses)) }
    end
    if game.updateTooltip(tip, function(current) return logic.tooltipText(current, facts.lines) end) and DEBUG then
        log(string.format("tooltip updated, %d lines added", #facts.lines))
    end
end

-- Crafting screen: the button that crafts missing parts first, and the previous recipes.
local PLAN_TICKS = 32       -- how often the plan is worked out again while the same recipe is selected
local OUTCOME_TICKS = 150   -- how long the reason for stopping stays on the screen
local BUTTON_CAPTION, CANCEL_CAPTION = "CRAFT %dx WITH PARTS", "CANCEL"
local run                   -- the parts being crafted, see crafting.lua
local plan                  -- { id, tick, most, info }: what the screen shows for the selected recipe
local wanted = { times = 1 }    -- { id, times }: how many the player wants of the selected recipe
local outcome               -- { text, tick }
local history = { stack = {} }
local place                 -- the crafting screen and character the state above belongs to

local function noRecipes() return {} end
-- Returns the plan, how often the recipe can be crafted, parts included, and how often without crafting any parts.
local function makePlan(player, area, id)
    local read, forItem = game.recipes(player, area)
    local recipe = read(id)
    if not recipe or not recipe.bench then return end
    game.applyDiscount(area, recipe)
    local stock = game.craftingStock(player, area)
    local most = crafting.most(recipe, forItem, stock)
    wanted.times = math.max(1, math.min(wanted.times, most))
    return crafting.plan(recipe, forItem, stock, wanted.times), most, crafting.most(recipe, noRecipes, stock)
end

local function continueRun(player, area)
    local controls = game.craftingControls(player, area)
    if game.craftClicked(area) == "Craft" then
        crafting.stop(run, "cancelled")
        controls.cancel()
    end
    crafting.tick(run, controls)
    if run.finished then
        local text = crafting.outcome(run)
        outcome = text and { text = text, tick = tick }
        log(string.format("crafting with parts ended at step %d of %d after %.1f s: %s", run.at, #run.steps,
            os.clock() - run.started, run.reason or "done"))
        history.current = game.selectedRecipe(area)
        run, plan, wanted = nil, nil, { times = 1 }
        return
    end
    local progress = run.at .. "/" .. run.left
    if run.shown ~= progress then
        run.shown = progress
        game.showCrafting(area, CANCEL_CAPTION, nil, nil, crafting.progress(run, game.itemName), log)
    end
end

local function updateCrafting(player, slow)
    local area = game.craftingArea(player)
    if not area then run = nil; return end
    local here = area:GetAddress() .. "/" .. player:GetAddress()
    if place ~= here then       -- another world or character
        place, run, plan, outcome, wanted, history = here, nil, nil, nil, { times = 1 }, { stack = {} }
    end
    if run then return continueRun(player, area) end
    if not game.craftingVisible(area) or not game.readBook(area, log) then return end

    local id = game.selectedRecipe(area)
    local restore = crafting.track(history, id, game.previousRecipe(area))
    if restore then game.setPreviousRecipe(area, restore) end
    if wanted.id ~= id then
        if wanted.id then outcome = nil end
        wanted = { id = id, times = 1 }
    end

    local clicked = game.craftClicked(area)
    if clicked and id and plan and plan.id == id and plan.most > 0 then
        if clicked == "Craft" then
            local fresh = makePlan(player, area, id)
            if fresh and crafting.ready(fresh) and not area.IsCrafting then
                run, outcome = crafting.start(fresh), nil
                run.started = os.clock()
                log(string.format("crafting with parts: %d steps, %d times", #fresh.steps, wanted.times))
                return
            end
        else
            local new = { Min = 1, Less = wanted.times - 1, More = wanted.times + 1, Max = crafting.MAX_TIMES }
            wanted.times = math.max(1, new[clicked])        -- makePlan applies the upper limit
        end
        plan = nil
    end
    if plan and plan.id == id and not (slow and tick - plan.tick >= PLAN_TICKS) then return end

    local started = os.clock()
    plan = { id = id, tick = tick, most = 0, info = "" }
    if id and not area.IsCrafting then
        local new, most, direct = makePlan(player, area, id)
        -- Only offered when the parts make a difference: the game's own button does the rest.
        if new and most > direct then
            plan.most, plan.info = most, crafting.describe(new, game.itemName)
        elseif new and most == 0 and crafting.useful(new) then
            plan.info = crafting.describe(new, game.itemName)
        end
    end
    if outcome and tick - outcome.tick > OUTCOME_TICKS then outcome = nil end
    local info = outcome and (outcome.text .. "\n" .. plan.info) or plan.info
    game.showCrafting(area, plan.most > 0 and BUTTON_CAPTION:format(wanted.times) or nil, wanted.times, plan.most, info, log)
    local ms = (os.clock() - started) * 1000
    if DEBUG and ms > slowestPlan * 1.5 then slowestPlan = ms; log(string.format("slow plan: %.1f ms", ms)) end
end

local open, slowest = false, 5
LoopInGameThreadWithDelay(TICK_MS, function()
    tick = tick + 1
    local slow = tick % SLOW_TICKS == 0
    if not open and not slow then return end
    local player
    guard("inventory", function() player = game.playerWithInventoryOpen() end)
    open = player ~= nil
    if not open then
        if run then log("crafting with parts ended: inventory closed") end
        focus, run, plan, outcome = nil, nil, nil, nil
        return
    end

    guard("menu", function()
        local kind, row = game.clickedOption(player, MENU_CAPTIONS, logic.uses, log)
        if not kind then return end
        focus = { kind = kind, row = row, ticks = 0 }
        game.showPage(player, kind)
        slow = true
        log(kind .. " page opened from the menu")
    end)
    guard("tooltip", function() describeHovered(player, tick) end)
    guard("crafting", function()
        local ok, err = pcall(updateCrafting, player, slow)
        if not ok then run, plan = nil, nil; error(err, 0) end
    end)
    if focus then focus.ticks = focus.ticks + 1 end
    if not slow then return end

    guard("groups", function()
        local page = game.openPage(player)
        if focus and focus.ticks > FOCUS_GRACE and not (page and page.kind == focus.kind) then focus = nil end
        if not page then return end
        local started = os.clock()
        if page.kind == "distillation" then applyDistillations(page, player) else apply(page, game.carried(player)) end
        local ms = (os.clock() - started) * 1000
        if DEBUG and ms > slowest * 1.5 then slowest = ms; log(string.format("slow update: %.1f ms", ms)) end
    end)
end)
log("ready")
