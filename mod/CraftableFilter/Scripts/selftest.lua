-- Tests for logic.lua and crafting.lua. Run at every load; the mod does not start if one fails.
local logic = require("logic")
local crafting = require("crafting")

local function need(row, count, extra)
    local n = { row = row, count = count or 1, hidden = false }
    for k, v in pairs(extra or {}) do n[k] = v end
    return n
end
local function entry(...) return { ingredients = { ... } } end

local cases = {
    { "has the ingredient", true, entry(need("a")), { a = 1 } },
    { "lacks the ingredient", false, entry(need("a")), {} },
    { "too few", false, entry(need("a", 3)), { a = 2 } },
    { "exactly enough", true, entry(need("a", 3)), { a = 3 } },
    { "needs every ingredient", false, entry(need("a"), need("b")), { a = 9 } },
    { "same item listed twice adds up", false, entry(need("a"), need("a")), { a = 1 } },
    { "same item listed twice, enough", true, entry(need("a"), need("a")), { a = 2 } },
    { "any of these", true, entry(need(nil, 1, { options = { "x", "y" } })), { y = 1 } },
    { "any of these, none carried", false, entry(need(nil, 1, { options = { "x", "y" } })), { a = 1 } },
    { "any of these does not reuse an exact ingredient", false, entry(need("x"), need(nil, 1, { options = { "x", "y" } })), { x = 1 } },
    { "competing groups", true, entry(need(nil, 1, { options = { "x", "y" } }), need(nil, 1, { options = { "x" } })), { x = 1, y = 1 } },
    { "mixed items in one group", true, entry(need(nil, 2, { options = { "x", "y" } })), { x = 1, y = 1 } },
    -- no-spoiler cases
    { "hidden state unreadable", false, { ingredients = { { row = "a", count = 1 } } }, { a = 1 } },
    { "undiscovered \"any of these\"", false, entry(need(nil, 1, { hidden = true, options = { "x" } })), { x = 1 } },
    { "undiscovered ingredient", false, entry(need("a", 1, { hidden = true })), { a = 1 } },
    { "one of several undiscovered", false, entry(need("a"), need("b", 1, { hidden = true })), { a = 1, b = 1 } },
    { "ingredients unreadable", false, {}, { a = 1 } },
    { "no ingredients read", false, entry(), { a = 1 } },
    { "nothing at all", false, nil, { a = 1 } },
}

-- Recipes for the planning tests: { [item] = { recipe, ... } }
local function recipe(row, output, needs, bench, id)
    return { id = id or "r_" .. row, row = row, output = output, needs = needs, bench = bench ~= false }
end
local BOOK = {
    gun = { recipe("gun", 1, { need("barrel"), need("grip", 2) }) },
    barrel = { recipe("barrel", 1, { need("plate", 2) }) },
    grip = { recipe("grip", 1, { need("plate"), need("tape") }) },
    plate = { recipe("plate", 3, { need("scrap", 2) }) },
    glue = { recipe("glue", 1, { need("resin") }, false) },
    loopA = { recipe("loopA", 1, { need("loopB") }) },
    loopB = { recipe("loopB", 1, { need("loopA") }) },
    wire = { recipe("wire", 1, { need("gold") }, true, "r_wire_gold"), recipe("wire", 1, { need("copper") }, true, "r_wire_copper") },
}
local function recipesFor(row) return BOOK[row] or {} end
local function planned(r, carried) return crafting.plan(r, recipesFor, carried) end
local function steps(plan)
    local out = {}
    for i, s in ipairs(plan.steps) do out[i] = s.id:sub(3) .. s.crafts end
    return table.concat(out, " ")
end

-- A crafting screen that behaves like the game's. options: cancelAt, full, lateBy, chooseAt, disturbAt = { [tick] = true }, disturbAlways, hides = { [id] = true }
local function screen(carried, options)
    local s = { stock = {}, now = 0, log = {}, ids = {} }
    for row, count in pairs(carried) do s.stock[row] = count end
    for _, list in pairs(BOOK) do for _, r in ipairs(list) do s.ids[r.id] = r end end
    local arriving = {}
    local function possible()
        for _, x in ipairs(s.ids[s.id].needs) do if (s.stock[x.row] or 0) < x.count then return false end end
        return true
    end
    s.io = {
        select = function(id) s.id = id; s.log[#s.log + 1] = id:sub(3) end,
        selected = function() return s.id end,
        allowed = function() return s.id ~= nil and possible() end,
        start = function() if possible() then s.busy, s.stopped = 5, false end end,
        crafting = function() return s.busy ~= nil end,
        cancelled = function() return s.stopped == true end,
        byPlayer = function() return options.cancelAt ~= nil end,
        sent = function() return s.busy ~= nil and s.busy <= 2 end,
        count = function(row) return s.stock[row] or 0 end,
    }
    function s.pass()
        s.now = s.now + 1
        if s.now == options.chooseAt then s.id = "r_glue" end
        if s.busy and s.now == options.cancelAt then s.stopped = true end
        for i = #arriving, 1, -1 do
            local a = arriving[i]
            if s.now >= a.at then s.stock[a.row] = (s.stock[a.row] or 0) + a.count; table.remove(arriving, i) end
        end
        -- The game refreshes its list: cancels crafting and forgets the recipe.
        if (options.disturbAt and options.disturbAt[s.now]) or (options.disturbAlways and s.busy == 4) then
            s.stopped = s.busy ~= nil
            s.id = nil
        end
        if not s.busy then return end
        s.busy = s.busy - 1
        if s.busy == 2 and not s.stopped then       -- the timer is over: the craft happens, the screen follows a bit later
            local r = s.ids[s.id]
            for _, x in ipairs(r.needs) do s.stock[x.row] = s.stock[x.row] - x.count end
            if not options.full then arriving[#arriving + 1] = { at = s.now + (options.lateBy or 0), row = r.row, count = r.output } end
        end
        if s.busy > 0 then return end
        s.busy, s.stopped = nil, false
        if options.hides and options.hides[s.id] then s.id = nil end     -- not in the list on the screen
    end
    return s
end
local function craftAll(r, carried, options, times)
    local s, run = screen(carried, options or {}), nil
    s.id, s.ids[r.id] = r.id, r
    run = crafting.start(crafting.plan(r, recipesFor, carried, times))
    for i = 1, 3000 do
        crafting.tick(run, s.io)
        if run.finished then s.took = i; break end
        s.pass()
    end
    for _ = 1, 200 do s.pass() end
    return run, s
end

return function()
    local failed = {}
    for _, c in ipairs(cases) do
        local ok, got = pcall(logic.available, c[3], c[4])
        if not ok or got ~= c[2] then failed[#failed + 1] = c[1] .. " -> " .. tostring(got) end
    end

    local carried = { a = 2 }
    logic.available(entry(need("a")), carried)
    if carried.a ~= 2 then failed[#failed + 1] = "changes the caller's inventory" end

    local checks = #cases + 1
    local function check(label, ok) checks = checks + 1; if not ok then failed[#failed + 1] = label end end

    local hiddenOne = entry(need("a"), need("b", 1, { hidden = true }))
    local function soup(known, e) e.known = known; return e end
    local bag = { a = 1, b = 1 }
    local newCan = logic.classify(soup(false, entry(need("a"))), bag)
    local knownCan = logic.classify(soup(true, entry(need("a"))), bag)
    local known = logic.classify(soup(true, entry(need("z"))), bag)
    local theory = logic.classify(soup(false, entry(need("z"))), bag)
    local mystery = logic.classify(soup(false, hiddenOne), bag)
    local unreadable = logic.classify(nil, bag)

    local function groupIs(c, g) return logic.group(c) == g end
    check("group: new, can make", groupIs(newCan, 1))
    check("group: known, can make", groupIs(knownCan, 2))
    check("group: known", groupIs(known, 4))
    check("group: theoretical", groupIs(theory, 3))
    check("group: unknown ingredient, even when all are carried", groupIs(mystery, 5))
    check("group: unreadable counts as unknown", groupIs(unreadable, 5))

    check("uses: shown ingredient", logic.uses(entry(need("a"), need("b")), "b"))
    check("uses: other item", not logic.uses(entry(need("a")), "b"))
    check("uses: undiscovered ingredient stays secret", not logic.uses(hiddenOne, "b"))
    check("uses: discovered item, slot not refreshed yet", logic.uses(hiddenOne, "b", true))
    check("uses: any of these", logic.uses(entry(need(nil, 1, { options = { "x", "y" } })), "y"))
    check("uses: undiscovered any of these stays secret", not logic.uses(entry(need(nil, 1, { hidden = true, options = { "x" } })), "x", true))
    check("uses: unreadable", not logic.uses(nil, "a", true))

    -- game order, by group: 5, 3, 4, 3 (hidden), 1, 5
    local cells = { { shown = true, group = 5 }, { shown = true, group = 3 }, { shown = true, group = 4 },
        { shown = false, group = 3 }, { shown = true, group = 1 }, { shown = true, group = 5 } }
    local p, bands = logic.layout(cells, 2)
    local function at(i, row, col, band) return p[i] and p[i].row == row and p[i].col == col and p[i].band == band end
    check("layout: groups start on new rows", at(5, 0, 0, 1) and at(2, 1, 0, 2) and at(3, 2, 0, 3))
    check("layout: keeps the game's order inside a group", at(1, 3, 0, 4) and at(6, 3, 1, 4))
    check("layout: hidden entry gets no cell", p[4] == false)
    check("layout: bands", #bands == 4 and bands[1].group == 1 and bands[2].group == 3 and bands[3].group == 4
        and bands[4].group == 5 and bands[4].row == 3)
    local same = {}
    for i = 1, 7 do same[i] = { shown = true, group = 1 } end
    p = logic.layout(same, 3)
    check("layout: one group is the game's own layout", at(1, 0, 0, 1) and at(3, 0, 2, 1) and at(4, 1, 0, 1) and at(7, 2, 0, 1))
    check("layout: full last row leaves no blank row", (function()
        local _, b = logic.layout({ { shown = true, group = 1 }, { shown = true, group = 1 }, { shown = true, group = 2 } }, 2)
        return b[2].row == 1
    end)())

    p, bands = logic.layout({ { shown = true, group = 0, rank = 5 }, { shown = true, group = 1 }, { shown = true, group = 0, rank = 1 } }, 3)
    check("layout: rank orders a group, group 0 comes first", at(3, 0, 0, 1) and at(1, 0, 1, 1) and at(2, 1, 0, 2) and bands[1].group == 0)

    local shifts, heading = logic.stack({ { height = 10 }, { height = 20, first = true }, { height = 30 } }, 5)
    check("stack: chosen entry goes first, under the heading", shifts[2] == -5 and heading == -60)
    check("stack: the others follow in order", shifts[1] == 25 and shifts[3] == 5)
    shifts, heading = logic.stack({ { height = 10 }, { height = 20 } }, 5)
    check("stack: nothing chosen moves nothing", shifts[1] == 0 and shifts[2] == 0 and heading == nil)
    shifts = logic.stack({ { height = 10, first = true }, { height = 10 }, { height = 10, first = true } }, 5)
    check("stack: several chosen", shifts[1] == 5 and shifts[3] == -5 and shifts[2] == 15)

    local lines = logic.tooltipLines({ brews = 3, distillsTo = { "X" } })
    local soupLine = "(used in 16 soup recipes)"
    local full = soupLine .. "\n(used in 3 brew recipes)\n(distills to X)"
    check("tooltip: added below the game's line", logic.tooltipText(soupLine, lines) == full)
    check("tooltip: applying twice changes nothing", logic.tooltipText(full, lines) == full)
    check("tooltip: lines of another item are dropped", logic.tooltipText("(used in 1 brew recipe)\n(distills to Y)", {}) == "")
    check("tooltip: the game's line survives", logic.tooltipText(full, {}) == soupLine)
    check("tooltip: no facts, no lines", #logic.tooltipLines({ brews = 0, distillsTo = {} }) == 0)
    check("tooltip: one brew", logic.tooltipLines({ brews = 1, distillsTo = {} })[1] == "(used in 1 brew recipe)")

    local gun, full = BOOK.gun[1], { scrap = 4, tape = 2 }
    local p1 = planned(gun, full)
    check("plan: parts of parts first, spare output is used", steps(p1) == "plate1 barrel1 plate1 grip2 gun1" and crafting.ready(p1))
    check("plan: leaves the caller's inventory alone", full.scrap == 4)
    check("plan: uses carried parts", steps(planned(gun, { barrel = 1, grip = 2 })) == "gun1")
    check("plan: nothing to say when no part is missing", not crafting.useful(planned(gun, { barrel = 1, grip = 2 })))
    local short = planned(gun, { scrap = 2, tape = 1 })
    check("plan: lists what is missing", short.missing.tape == 1 and short.missing.scrap == 2 and not crafting.ready(short))
    local glued = planned(recipe("x", 1, { need("glue") }), { resin = 5 })
    check("plan: another bench", glued.benches.glue and glued.missing.glue == 1 and not crafting.ready(glued) and crafting.useful(glued))
    check("plan: text for another bench", crafting.describe(glued, string.upper) == "Needs another bench: 1x GLUE")
    check("plan: recipes that need each other", planned(BOOK.loopA[1], {}).missing.loopA == 1
        and #planned(BOOK.loopA[1], {}).steps == 2)
    check("plan: picks the recipe that works", steps(planned(recipe("x", 1, { need("wire") }), { copper = 1 })) == "wire_copper1 x1")
    local secret = planned(recipe("x", 1, { need("barrel", 1, { hidden = true }) }), { scrap = 9 })
    check("plan: undiscovered ingredient stays secret", secret.unknown and next(secret.missing) == nil and #secret.steps == 1
        and not crafting.ready(secret))
    check("plan: hidden state unreadable", planned(recipe("x", 1, { { row = "barrel", count = 1 } }), { barrel = 1 }).unknown)
    local any = recipe("x", 1, { need(nil, 2, { options = { "plate", "tape" } }), need("tape") })
    check("plan: any of these, after the exact ingredients", crafting.ready(planned(any, { tape = 2, plate = 1 }))
        and planned(any, { tape = 1, plate = 1 }).substitute)
    check("plan: nothing is crafted for any of these", #planned(any, { tape = 1, scrap = 9 }).steps == 1)
    check("plan: how many at most", crafting.most(gun, recipesFor, { scrap = 12, tape = 6 }) == 3
        and crafting.most(gun, recipesFor, { scrap = 999, tape = 999 }) == 10 and crafting.most(gun, recipesFor, {}) == 0)
    check("plan: several share spare output", steps(crafting.plan(gun, recipesFor, { scrap = 8, tape = 4 }, 2)) == "plate2 barrel2 plate1 grip4 gun2")
    check("plan: text puts what is missing first", crafting.describe(short, string.upper):find("^Missing: ") ~= nil)
    check("plan: text", crafting.describe(p1, string.upper) == "Parts to craft: 6x PLATE, 1x BARREL, 2x GRIP")
    check("plan: text without undiscovered names", crafting.describe(secret, string.upper) == "Needs something you haven't discovered")

    local done, s = craftAll(gun, full)
    check("run: crafts everything", done.finished and not done.reason and s.stock.gun == 1 and s.stock.scrap == 0 and s.stock.tape == 0)
    check("run: ends on the recipe it started from", s.id == "r_gun")
    done, s = craftAll(gun, full, { lateBy = 40 })
    check("run: waits for late items", s.stock.gun == 1 and not done.reason)
    done, s = craftAll(gun, full, { hides = { r_barrel = true, r_grip = true, r_plate = true, r_gun = true } })
    check("run: the game deselects parts from another category", s.stock.gun == 1 and s.id == "r_gun" and s.took < 120)
    done, s = craftAll(gun, { scrap = 12, tape = 6 }, {}, 3)
    check("run: several at once", s.stock.gun == 3 and s.stock.tape == 0 and not done.reason)
    done, s = craftAll(recipe("gun", 1, { need("barrel", 12) }, true, "r_gun"), { plate = 24 })
    check("run: more than ten of a part", #s.log == 13 and s.log[12] == "barrel" and s.stock.gun == 1
        and s.stock.barrel == 0)
    done, s = craftAll(gun, full, { cancelAt = 6 })
    check("run: cancelling stops everything", done.reason == "cancelled" and s.id == "r_gun" and not s.stock.barrel and not s.stock.gun)
    done, s = craftAll(gun, full, { full = true })
    check("run: stops when a part does not arrive", done.reason == "not received" and s.id == "r_gun")
    done, s = craftAll(gun, full, { chooseAt = 2 })
    check("run: another recipe chosen", done.reason == "interrupted" and s.id == "r_glue" and #s.log == 1)

    local steady = true
    for at = 1, 70 do
        done, s = craftAll(gun, full, { disturbAt = { [at] = true } })
        local spare = (s.stock.plate or 0) + (s.stock.barrel or 0) + (s.stock.grip or 0)
        if done.reason or s.stock.gun ~= 1 or s.stock.scrap ~= 0 or s.stock.tape ~= 0 or spare ~= 2 then steady = false end
    end
    check("run: goes on after the game refreshes its list, whenever that is", steady)
    done, s = craftAll(gun, full, { disturbAlways = true })
    check("run: gives up if the game keeps interrupting", done.reason == "disturbed" and s.stock.scrap == 4)
    done, s = craftAll(recipe("gun", 1, { need("barrel") }, true, "r_gun"), {}, {})
    check("run: gives up when it may not craft", done.reason == "not allowed" and s.took > 100)

    local h = { stack = {} }
    check("history: first recipe", crafting.track(h, "a", nil) == nil)
    crafting.track(h, "b", "a")
    check("history: the game's own step is enough for one", crafting.track(h, "b", "a") == nil)
    crafting.track(h, "c", "b")
    check("history: going back restores the one before", crafting.track(h, "b", nil) == "a")
    check("history: restored again if the game forgets", crafting.track(h, "b", nil) == "a" and crafting.track(h, "b", "a") == nil)
    check("history: all the way back", crafting.track(h, "a", nil) == nil and #h.stack == 0)
    crafting.track(h, "b", "a")
    check("history: picking from the list starts over", crafting.track(h, "z", nil) == nil and #h.stack == 0)

    return checks, failed
end
