-- The only file that touches the game. Reads the journal and inventory, and changes only this player's own widgets.
-- Everything here must run on the game thread. Objects are looked up fresh each time, because the game can destroy
-- its widgets at any moment.
local M = {}

M.COLLAPSED, M.HIDDEN = 1, 2
local SELF_HIT_TEST_INVISIBLE = 4     -- what the game gives its recipe entries
local PREFIX = "CraftableFilter_"     -- names of every widget this mod adds

function M.valid(o)
    if o == nil then return false end
    local ok, r = pcall(function() return o:IsValid() end)
    return ok and r == true
end

local function name(o) return o:GetFName():ToString() end

local function rowName(handle)
    local s = handle.RowName:ToString()
    if s == "" or s == "None" or s == "Empty" then return nil end
    return s
end

-- The local player, only while their inventory screen is open.
function M.playerWithInventoryOpen()
    for _, p in ipairs(FindAllOf("Abiotic_PlayerCharacter_C") or {}) do
        if M.valid(p) and p.IsInventoryOpen == true and p:IsLocallyControlled() then return p end
    end
end

-- The recipe page being looked at: { kind, widget, panel, inventory, columns }, or nil. All are grids, except for the
-- distillations, which are a stack without columns.
local GRID = "SoupListGridPanel"
local PAGES = {
    { kind = "soup", field = "W_Compendium_SoupRecipes", open = "OpenSoupRecipes", recipes = "DT_SoupRecipes" },
    { kind = "brew", field = "W_Compendium_BrewRecipes", open = "OpenBrewRecipes", recipes = "DT_BrewingRecipes" },
    { kind = "concoction", field = "W_Compendium_ChemistryRecipes", open = "OpenChemistryRecipes",
        recipes = "DT_ChemistryRecipes" },
    { kind = "distillation", field = "W_Compendium_Distillations", open = "OpenDistillationRecipe", panel = "StackPanel" },
}
-- Whether a widget is on the active side of every switcher (tabs, pages) it is in.
local function onActiveTab(w)
    for _ = 1, 20 do
        local parent = w:GetParent()
        if not M.valid(parent) then return true end
        if name(parent:GetClass()) == "WidgetSwitcher" then
            local active = parent:GetActiveWidget()
            if not M.valid(active) or active:GetAddress() ~= w:GetAddress() then return false end
        end
        w = parent
    end
    return true
end

function M.openPage(player)
    local inventory = player.InventoryReference
    if not M.valid(inventory) then return end
    local journal = inventory.JournalWidget
    if not M.valid(journal) or not onActiveTab(journal) then return end
    local active = journal.JournalWidgetSwitcher:GetActiveWidget()
    if not M.valid(active) then return end
    for _, p in ipairs(PAGES) do
        local w = journal[p.field]
        if M.valid(w) and w:GetAddress() == active:GetAddress() then
            return { kind = p.kind, widget = w, panel = w[p.panel or GRID], inventory = inventory,
                columns = not p.panel and w.MaxColumn + 1 or nil }
        end
    end
end

-- Adds the items in an inventory to counts: { [item row] = count }
local function addItems(component, counts)
    if not M.valid(component) then return end
    component.CurrentInventory:ForEach(function(_, element)
        local slot = element:get()
        local row = rowName(slot.ItemDataTable)
        if row then counts[row] = (counts[row] or 0) + math.max(slot.ChangeableData.CurrentStack, 1) end
    end)
end

-- What the player carries: { [item row] = count }, from the backpack and the hotbar.
function M.carried(player)
    local out = {}
    for _, field in ipairs({ "CharacterInventory", "CharacterHotbarInventory" }) do addItems(player[field], out) end
    return out
end

local function substituteOptions(handle)
    local row = rowName(handle)
    local tables = FindObjects(1, "DataTable", "ItemTable_RecipeSubstitutes", 0, 0, false) or {}
    if not row or not M.valid(tables[1]) then return {} end
    local data, options = tables[1]:FindRow(row), {}
    if data then
        data.ItemsOfType:ForEach(function(_, element) options[#options + 1] = rowName(element:get()) end)
    end
    return options
end

-- Listed with every soup, but equipment rather than an ingredient: it is usually standing on a stove.
local IGNORED = { FULLWATERPOT = true }

-- One item slot of an entry as logic.lua wants it; nil when the slot is unused or ignored.
local function ingredient(slot)
    if not M.valid(slot) then return nil end
    if slot.IsRecipeSubstitute == true then
        return { count = slot.ItemInSlot.ChangeableData.CurrentStack, hidden = slot.HiddenItem,
            options = substituteOptions(slot.RecipeSubstituteRow) }
    end
    local row = rowName(slot.ItemInSlot.ItemDataTable)
    if not row or IGNORED[row] then return nil end
    return { row = row, count = slot.ItemInSlot.ChangeableData.CurrentStack, hidden = slot.HiddenItem }
end

local SLOTS = { soup = { "Item1", "Item2", "Item3", "Item4" }, brew = { "Item1" },
    concoction = { "Item2", "Item3", "Item4" } }
function M.readEntry(kind, widget)
    local entry = { known = widget.Unlocked, ingredients = {} }
    for _, field in ipairs(SLOTS[kind]) do
        entry.ingredients[#entry.ingredients + 1] = ingredient(widget[field])
    end
    return entry
end

-- A distillation and the items it can be made from. Each counts as hidden until the player has distilled it.
function M.readDistillation(widget, distilled)
    local entry = { ingredients = {} }
    widget.ItemRows:ForEach(function(key)
        local row = key:get():ToString()
        entry.ingredients[#entry.ingredients + 1] = { row = row, count = 1, hidden = not distilled[row] }
    end)
    return entry
end

-- One of the player's own progress lists as a set: { [item row] = true }.
local function progress(player, list)
    local out = {}
    for _, c in ipairs(FindAllOf("Abiotic_CharacterProgressionComponent_C") or {}) do
        if M.valid(c) and M.valid(c:GetOwner()) and c:GetOwner():GetAddress() == player:GetAddress() then
            for i = 1, #c[list] do out[c[list][i]:ToString()] = true end
        end
    end
    return out
end
function M.distilled(player) return progress(player, "ItemsDistilled") end

local function children(panel)
    local out = {}
    for i = 0, panel:GetChildrenCount() - 1 do
        local w = panel:GetChildAt(i)
        if M.valid(w) then out[#out + 1] = w end
    end
    return out
end

-- The game's recipe entries in the page's list, in its order, and this mod's own widgets by name.
function M.entries(panel)
    local entries, own = {}, {}
    for _, w in ipairs(children(panel)) do
        local n = name(w)
        if n:sub(1, #PREFIX) == PREFIX then own[n:match("^" .. PREFIX .. "(%a+%d*)")] = w else entries[#entries + 1] = w end
    end
    return entries, own
end

-- Whether the game shows this entry. The mod never hides one itself.
function M.visible(w)
    local v = w:GetVisibility()
    return v ~= M.COLLAPSED and v ~= M.HIDDEN
end

local function shiftTo(w, x, y)
    local now = w.RenderTransform.Translation
    if now.X ~= x or now.Y ~= y then w:SetRenderTranslation({ X = x, Y = y }) end
end

local function moveTo(w, row, col, x, y)
    if w.Slot.Row ~= row then w.Slot:SetRow(row) end
    if w.Slot.Column ~= col then w.Slot:SetColumn(col) end
    shiftTo(w, x, y)
end

-- Copies a font, one plain value at a time.
local function copyFont(text, from, extraSize)
    text.Font.FontObject = from.FontObject
    text.Font.TypefaceFontName = from.TypefaceFontName
    text.Font.Size = from.Size + extraSize
end

-- A new widget. Names get a unique ending: constructing a second widget under a name that is still in memory would
-- overwrite the first.
local made = 0
local function newWidget(class, owner, label)
    made = made + 1
    local w = StaticConstructObject(StaticFindObject("/Script/UMG." .. class), owner.WidgetTree,
        FName(string.format("%s%s_%d_%d", PREFIX, label, os.time(), made)))
    if not M.valid(w) then error("could not create " .. label) end
    return w
end
local function newText(page, label) return newWidget("TextBlock", page.widget, label) end
local function newHeading(page, label, log)
    local text = newText(page, label)
    local ok, err = pcall(function() copyFont(text, page.inventory.W_Inventory_CraftingArea.FilterByAvailableText.Font, 3) end)
    if not ok then log("default font used: " .. tostring(err)) end
    local c = page.widget.CompendiumTitleText.ColorAndOpacity.SpecifiedColor
    text:SetColorAndOpacity({ SpecifiedColor = { R = c.R, G = c.G, B = c.B, A = c.A }, ColorUseRule = 0 })
    return text
end

-- Puts entries in their cells and writes the group headings. Headings are drawn in the space gained by moving each
-- group down a little, because the cells of this kind of grid all have the same height.
local HEADING_HEIGHT, HEADING_INDENT = 40, 13     -- the indent lines headings up with the entries
function M.arrange(page, entries, own, cells, bands, captions, log)
    local step = HEADING_HEIGHT
    for i, w in ipairs(entries) do
        local c = cells[i]
        if c then moveTo(w, c.row, c.col, 0, step * c.band) end
    end

    -- Keeps the grid at its full width when few entries are left; otherwise they would be stretched.
    if not own.Spacer then
        local spacer = newText(page, "Spacer")
        page.panel:AddChildToUniformGrid(spacer, 0, page.columns - 1)
        spacer:SetVisibility(M.HIDDEN)
    end

    local used = {}
    for n, band in ipairs(bands) do
        local key = "Heading" .. band.group
        local text = own[key]
        if not text then
            text = newHeading(page, key, log)
            page.panel:AddChildToUniformGrid(text, band.row, 0)
            text.Slot:SetHorizontalAlignment(1)
            text.Slot:SetVerticalAlignment(1)
        end
        -- The caption holds the number of entries, so it changes.
        if text:GetText():ToString() ~= captions[band.group] then text:SetText(FText(captions[band.group])) end
        moveTo(text, band.row, 0, HEADING_INDENT, step * (n - 1) + 8)
        if text:GetVisibility() ~= SELF_HIT_TEST_INVISIBLE then text:SetVisibility(SELF_HIT_TEST_INVISIBLE) end
        used[key] = true
    end
    for key, w in pairs(own) do
        if key:find("^Heading") and not used[key] and w:GetVisibility() ~= M.COLLAPSED then w:SetVisibility(M.COLLAPSED) end
    end
    if page.panel.Slot.Padding.Bottom ~= step * #bands then
        page.panel.Slot:SetPadding({ Left = 0, Top = 0, Right = 0, Bottom = step * #bands })
    end
end

-- The height an entry takes up in a stack.
function M.height(w)
    local pad = w.Slot.Padding
    return w:GetDesiredSize().Y + pad.Top + pad.Bottom
end

-- Shifts the entries of a stack and shows or hides its heading, which is the last widget of the stack.
M.HEADING_HEIGHT = HEADING_HEIGHT
function M.restack(page, entries, own, shifts, headingShift, caption, log)
    for i, w in ipairs(entries) do shiftTo(w, 0, shifts[i]) end
    local text = own.Heading0
    if not headingShift then
        if text and text:GetVisibility() ~= M.COLLAPSED then text:SetVisibility(M.COLLAPSED) end
        return
    end
    if not text then
        text = newHeading(page, "Heading0", log)
        page.panel:AddChild(text)
    end
    if text:GetText():ToString() ~= caption then text:SetText(FText(caption)) end
    shiftTo(text, HEADING_INDENT, headingShift + 8)
    if text:GetVisibility() ~= SELF_HIT_TEST_INVISIBLE then text:SetVisibility(SELF_HIT_TEST_INVISIBLE) end
end

-- Right-click menu ------------------------------------------------------------------------------------------------

-- In how many recipes of a page an item is used, from the game's recipe tables: the game only fills the soup, brew and
-- concoction pages when they are first opened. The tables also list what the player has not discovered, so only ask about
-- an item they have found, and only show the number. "Any of these" ingredients are not counted.
-- The game leaves recipes with a wildcard off its pages, so they are skipped: they would hint at something it hides.
local WILDCARD = "distillation_wildcard"
local recipeCounts = {}     -- { [page kind] = { [item row] = number of recipes } }; the tables never change
local function recipesUsing(page, row)
    local counts = recipeCounts[page.kind]
    if not counts then
        local recipes = StaticFindObject(string.format("/Game/Blueprints/DataTables/%s.%s", page.recipes, page.recipes))
        if not M.valid(recipes) then error("the " .. page.kind .. " recipes are not loaded") end
        counts = {}
        for _, key in ipairs(recipes:GetRowNames()) do
            local items, used = recipes:FindRow(type(key) == "string" and key or key:ToString()).RecipeItems, {}
            for i = 1, #items do
                local item = items[i].Item
                local needed = item.Table == 0 and rowName(item)     -- 0: an item, 1: any of these
                if needed and not IGNORED[needed] then used[needed] = true end
            end
            if not used[WILDCARD] then
                for needed in pairs(used) do counts[needed] = (counts[needed] or 0) + 1 end
            end
        end
        if next(counts) == nil then error("the " .. page.kind .. " recipes are empty") end
        recipeCounts[page.kind] = counts
    end
    return counts[row] or 0
end

-- The pages that use this item, in menu order. Recipes only count once the player has found the item, distillations only
-- once they have distilled it.
local function pagesUsing(player, row, uses)
    local out = {}
    local found, distilled = progress(player, "ItemsPickedUpArray")[row], M.distilled(player)
    for _, p in ipairs(PAGES) do
        if p.recipes then
            if found and recipesUsing(p, row) > 0 then out[#out + 1] = p.kind end
        elseif distilled[row] then
            for _, w in ipairs((M.entries(player.InventoryReference.JournalWidget[p.field][p.panel]))) do
                if uses(M.readDistillation(w, distilled), row) then out[#out + 1] = p.kind; break end
            end
        end
    end
    return out
end

-- An option looks like the menu's own buttons but is a checkbox, because a checkbox remembers a click until it is read.
local CHECKBOX_STATES = { UncheckedImage = "Normal", UncheckedHoveredImage = "Hovered", UncheckedPressedImage = "Pressed",
    CheckedImage = "Pressed", CheckedHoveredImage = "Pressed", CheckedPressedImage = "Pressed" }
local OPTION = PREFIX .. "Option"
-- style: a button style of the game; back: the color the game gives that button
local function newBox(owner, label, style, back, log)
    local box = newWidget("CheckBox", owner, "Option" .. label)
    local ok, err = pcall(function()
        box.WidgetStyle.CheckBoxType = 1        -- a toggle button: the look fills the whole row
        for to, from in pairs(CHECKBOX_STATES) do
            local source, brush = style[from], box.WidgetStyle[to]
            brush.DrawAs = source.DrawAs
            brush.ResourceObject = source.ResourceObject
            brush.ResourceName = source.ResourceName
            local line, newLine = source.OutlineSettings, brush.OutlineSettings
            newLine.Width = line.Width
            newLine.RoundingType = line.RoundingType
            newLine.bUseBrushTransparency = line.bUseBrushTransparency
            for _, corner in ipairs({ "X", "Y", "Z", "W" }) do newLine.CornerRadii[corner] = line.CornerRadii[corner] end
            local lineColor, newLineColor = line.Color.SpecifiedColor, newLine.Color.SpecifiedColor
            newLineColor.R, newLineColor.G, newLineColor.B, newLineColor.A = lineColor.R, lineColor.G, lineColor.B, lineColor.A
            newLine.Color.ColorUseRule = line.Color.ColorUseRule
            local tint = source.TintColor.SpecifiedColor
            local color = brush.TintColor.SpecifiedColor
            color.R, color.G, color.B, color.A = tint.R * back.R, tint.G * back.G, tint.B * back.B, tint.A * back.A
        end
    end)
    if not ok then log("default button look used: " .. tostring(err)) end
    return box
end
local function newLabel(owner, label, font, extraSize, color, log)
    local text = newWidget("TextBlock", owner, "Text" .. label)
    local ok, err = pcall(function()
        copyFont(text, font, extraSize)
        text:SetColorAndOpacity({ SpecifiedColor = { R = color.R, G = color.G, B = color.B, A = color.A }, ColorUseRule = 0 })
    end)
    if not ok then log("default font used: " .. tostring(err)) end
    return text
end
-- A part of the game's own look, or nil if a game update removed it: the default look is used then.
local function look(read)
    local ok, value = pcall(read)
    return ok and value or nil
end
local function addOption(menu, kind, caption, log)
    local text = newLabel(menu, kind, look(function() return menu.TakeText.Font end), 0,
        look(function() return menu.TakeText.ColorAndOpacity.SpecifiedColor end), log)
    local box = newBox(menu, kind, look(function() return menu.Button_Take.WidgetStyle end),
        look(function() return menu.Button_Take.BackgroundColor end), log)
    local pad = box.WidgetStyle.Padding
    pad.Left, pad.Top, pad.Right, pad.Bottom = 16, 3.5, 16, 3.5
    text:SetText(FText(caption))
    box:SetContent(text)
    menu.VerticalBox_126:AddChildToVerticalBox(box)
end

-- Adds the options to a newly opened menu. Once one has been clicked, returns the page kind and the item row.
-- captions: { [kind] = text }
local decided = {}      -- menus already looked at, by their unique name
function M.clickedOption(player, captions, uses, log)
    for _, menu in ipairs(FindAllOf("W_Inventory_ItemContextMenu_C") or {}) do
        if M.valid(menu) and M.valid(menu.OriginSlot) and M.valid(menu.VerticalBox_126) and menu.Removed ~= true then
            local row, hasOptions = rowName(menu.OriginSlot.ItemInSlot.ItemDataTable), false
            for _, w in ipairs(children(menu.VerticalBox_126)) do
                local kind = name(w):match("^" .. OPTION .. "(%a+)_")
                if kind then
                    hasOptions = true
                    if row and w:IsChecked() then
                        w:SetIsChecked(false)
                        return kind, row
                    end
                end
            end
            if row and not hasOptions and not decided[name(menu)] then
                decided[name(menu)] = true
                local kinds = pagesUsing(player, row, uses)
                for _, kind in ipairs(kinds) do addOption(menu, kind, captions[kind], log) end
                log("menu opened, options added: " .. (#kinds > 0 and table.concat(kinds, ", ") or "none"))
            end
        end
    end
end

-- Closes the menu and opens a recipe page of the journal at the top of its list.
function M.showPage(player, kind)
    local inventory = player.InventoryReference
    local journal = inventory.JournalWidget
    for _, p in ipairs(PAGES) do
        if p.kind == kind then
            inventory:CloseItemContextMenu()
            inventory:Tab_Journal(true)
            journal[p.open](journal)
            for _, w in ipairs(children(journal[p.field].WidgetTree.RootWidget)) do
                if name(w) == "ScrollBox_0" then w:ScrollToStart() end
            end
        end
    end
end

-- Tooltip ---------------------------------------------------------------------------------------------------------

-- The full tooltip of the slot under the mouse and its item row. None for an item the game shows as "?" or by title only.
function M.hoveredTooltip(player)
    local slot = player.InventoryReference.HoveredSlotWidget
    if not M.valid(slot) or not M.valid(slot.HoverTooltip) then return end
    local tip = slot.HoverTooltip
    local row = tip.ItemRowName:ToString()
    if tip.HiddenItem ~= false or tip.TooltipState ~= 0 or row == "None" then return end
    return tip, row
end

-- In how many brews an item is used, if the player has found it, and what it distills to, if they have distilled it.
function M.itemFacts(player, row, uses)
    local facts = { brews = 0, distillsTo = {} }
    local journal = player.InventoryReference.JournalWidget
    if progress(player, "ItemsPickedUpArray")[row] then
        for _, p in ipairs(PAGES) do if p.kind == "brew" then facts.brews = recipesUsing(p, row) end end
    end
    local distilled = M.distilled(player)
    if distilled[row] then
        local items = StaticFindObject("/Game/Blueprints/Items/ItemTable_Global.ItemTable_Global")
        for _, w in ipairs(M.entries(journal.W_Compendium_Distillations.StackPanel)) do
            if uses(M.readDistillation(w, distilled), row) then
                local result = rowName(w.PrimaryDistillationItem.ItemInSlot.ItemDataTable)
                local data = result and items:FindRow(result)
                if data then facts.distillsTo[#facts.distillsTo + 1] = data.ItemName:ToString() end
            end
        end
    end
    return facts
end

-- Rewrites the tooltip's soup line, which the game hides for items without soups. wantedText: function(current text)
function M.updateTooltip(tip, wantedText)
    local text = tip.SoupIngredientText
    local hidden = text:GetVisibility() == M.COLLAPSED
    local current = hidden and "" or text:GetText():ToString()
    local wanted = wantedText(current)
    if wanted == current then return false end
    if wanted ~= "" then text:SetText(FText(wanted)) end
    text:SetVisibility(wanted == "" and M.COLLAPSED or SELF_HIT_TEST_INVISIBLE)
    return true
end

-- Crafting screen -------------------------------------------------------------------------------------------------

-- The crafting screen, or nil.
function M.craftingArea(player)
    local inventory = player.InventoryReference
    local area = M.valid(inventory) and inventory.W_Inventory_CraftingArea
    if M.valid(area) and M.valid(area.Screen_Crafting) then return area end
end

function M.craftingVisible(area) return onActiveTab(area) and onActiveTab(area.Screen_Crafting) end

-- What the game would craft with: the player's own items and, at a bench, those in the containers near it.
function M.craftingStock(player, area)
    local out = M.carried(player)
    if M.valid(area.BenchRef) then
        local others = area.BenchRef.AdditionalInventories
        for i = 1, #others do addItems(others[i], out) end
    end
    return out
end

-- The game hides ingredients the player has not found yet in recipes with one of these tags.
local function hidesUnknown(entry)
    local tags = entry.RecipeTags.GameplayTags
    for i = 1, #tags do
        local tag = tags[i].TagName:ToString() .. "."
        if tag:find("^Recipe%.Skill%.") or tag:find("^Recipe%.HideUnknownItems%.") then return true end
    end
    return false
end

-- The book lists what never changes about the game's recipe entries. It is read in small portions, because there are
-- many. The entries themselves are not kept, only their position; whether one is unlocked is looked up when asked.
local BOOK_PORTION = 60
local book
local function readRecipe(entry, index)
    if entry.RecipeRow.Table ~= 0 then return end        -- 0: a crafting recipe
    local id, row = rowName(entry.RecipeRow), rowName(entry.ItemToCreate)
    if not id or not row then return end
    local recipe = { id = id, row = row, index = index, output = math.max(entry.CountToCreate, 1), needs = {}, benches = {},
        hides = hidesUnknown(entry) }
    for i = 1, #entry.RecipeItems do
        local input = entry.RecipeItems[i]
        local need = { count = input.Count }
        if input.Item.Table == 0 then need.row = rowName(input.Item) else need.options = substituteOptions(input.Item) end
        recipe.needs[i] = need
    end
    for i = 1, #entry.BenchesRequired do recipe.benches[i] = rowName(entry.BenchesRequired[i]) end
    return recipe
end
-- Returns true once the book is complete. log is called once per book.
function M.readBook(area, log)
    local entries = area.CraftingEntries
    local address, size = area:GetAddress(), #entries
    if not book or book.address ~= address or book.size ~= size then
        book = { address = address, size = size, read = 0, byId = {}, byItem = {}, unreadable = 0 }
    end
    if size == 0 then return false end
    if book.read == size then return true end
    for index = book.read + 1, math.min(book.read + BOOK_PORTION, size) do
        book.read = index
        local ok, recipe = pcall(readRecipe, entries[index], index)
        if not ok then
            book.unreadable = book.unreadable + 1
            if book.unreadable == 1 then log("recipe unreadable: " .. tostring(recipe)) end
        elseif recipe then
            book.byId[recipe.id] = recipe
            book.byItem[recipe.row] = book.byItem[recipe.row] or {}
            table.insert(book.byItem[recipe.row], recipe)
        end
    end
    if book.read < size then return false end
    log(string.format("recipe book read: %d entries, %d unreadable", size, book.unreadable))
    return true
end

-- The game's entry of a recipe in the book. The game can rebuild its list, so the position is checked.
local function entryOf(area, id)
    local recipe = book and book.byId[id]
    local entry = recipe and recipe.index <= #area.CraftingEntries and area.CraftingEntries[recipe.index]
    if not M.valid(entry) then return nil end
    if rowName(entry.RecipeRow) ~= id then book = nil; return nil end
    return entry, recipe
end

function M.selectedRecipe(area)
    local entry = area.LastSelectedRecipe
    return M.valid(entry) and rowName(entry.RecipeRow) or nil
end

-- Returns a function that gives a recipe as crafting.lua wants it, for the situation right now, and one that gives those
-- for an item. Recipes the player cannot use yet are left out.
function M.recipes(player, area)
    local found, benches, extra = progress(player, "ItemsPickedUpArray"), {}, {}
    local available = area["Benches Available"]
    for i = 1, #available do benches[rowName(available[i]) or ""] = true end
    if area.PlayerCraftingOnly then
        -- Without a bench, the game asks one more of some items.
        local instance = StaticFindObject("/Script/Engine.Default__GameplayStatics"):GetGameInstance(player)
        local items = instance.PlayerCraftingExtraCostItems
        for i = 1, #items do extra[items[i]:ToString()] = 1 end
    end

    local cache = {}
    local function read(id)
        if cache[id] ~= nil then return cache[id] or nil end
        cache[id] = false
        local entry, recipe = entryOf(area, id)
        if not entry or entry.bUnlocked ~= true or entry.bResearched ~= true then return nil end
        local out = { id = id, row = recipe.row, output = recipe.output, needs = {}, bench = recipe.benches[1] == nil }
        for _, bench in pairs(recipe.benches) do if benches[bench] then out.bench = true end end
        for i, need in ipairs(recipe.needs) do
            local hidden = false
            if recipe.hides then
                hidden = true
                for _, row in ipairs(need.options or { need.row }) do if found[row] then hidden = false end end
            end
            local more = extra[need.row] or 0
            out.needs[i] = { row = need.row, options = need.options, count = need.count + more, extra = more, hidden = hidden }
        end
        cache[id] = out
        return out
    end
    local function forItem(row)
        local out = {}
        for _, recipe in ipairs(book and book.byItem[row] or {}) do out[#out + 1] = read(recipe.id) end
        return out
    end
    return read, forItem
end

-- A perk makes buildings cheaper. The selected recipe's slots show the real amounts, so those are used if they are lower.
function M.applyDiscount(area, recipe)
    if M.selectedRecipe(area) ~= recipe.id then return end
    local times = math.max(area.CraftQueueCount, 1)     -- the slots show the amounts for the game's own count
    for i, need in ipairs(recipe.needs) do
        local slot = i <= 4 and area["RequiredItem_" .. i]
        local shown = M.valid(slot) and slot.ItemInSlot.ChangeableData.CurrentStack or 0
        local normal = need.count - need.extra      -- the slots leave out the extra cost, which is also made cheaper
        if normal > 1 and shown == math.ceil(normal / 2) * times then need.count = math.ceil(need.count / 2) end
    end
end

function M.itemName(row)
    local items = StaticFindObject("/Game/Blueprints/Items/ItemTable_Global.ItemTable_Global")
    local data = M.valid(items) and items:FindRow(row)
    return data and data.ItemName:ToString() or "?"
end

-- The crafting screen as crafting.lua's runner wants it. These are the calls the game makes for the player's own clicks.
function M.craftingControls(player, area)
    return {
        select = function(id)
            local entry = entryOf(area, id)
            if entry then area:OnRecipeClicked(entry, false) end
        end,
        selected = function() return M.selectedRecipe(area) end,
        start = function() area:ContinueCrafting() end,
        allowed = function() return area["Allowed to Craft"] == true end,
        crafting = function() return area.IsCrafting == true end,
        cancelled = function() return area.CraftingCancelled == true end,
        byPlayer = function() return area.Button_CraftItem:IsHovered() end,
        sent = function() return area.ShowCraftingProgressBar == false end,
        count = function(row) return M.craftingStock(player, area)[row] or 0 end,
        cancel = function() if area.IsCrafting == true and area.CraftingCancelled ~= true then area:CancelCraft() end end,
    }
end

-- The mod's buttons and the text under them, to the right of the game's own craft button.
local CRAFT_TOP, CRAFT_HEIGHT, CRAFT_LEFT, CRAFT_WIDTH = 876, 44, 850, 600
local YELLOW, BLUE = { R = 0.979, G = 0.948, B = 0.235, A = 1 }, { R = 0.076, G = 0.181, B = 1, A = 1 }     -- the game's
local WHITE = { R = 1, G = 1, B = 1, A = 1 }
local CRAFT_BUTTONS = {
    { key = "Min", caption = "MIN", x = 0, width = 58, color = BLUE },
    { key = "Less", caption = "<", x = 62, width = 44, color = BLUE },
    { key = "Craft", x = 110, width = 290, color = YELLOW },
    { key = "More", caption = ">", x = 404, width = 44, color = BLUE },
    { key = "Max", caption = "MAX", x = 452, width = 58, color = BLUE },
}
local function craftWidgets(area)
    local own = {}
    for _, w in ipairs(children(area.Screen_Crafting)) do
        local kind = name(w):match("^" .. PREFIX .. "(%a+)_")
        if kind then own[kind] = w end
    end
    return own
end
local function setText(text, wanted) if text:GetText():ToString() ~= wanted then text:SetText(FText(wanted)) end end
local function show(w, visibility) if w:GetVisibility() ~= visibility then w:SetVisibility(visibility) end end

local function addCraftWidgets(area, log)
    local font = look(function() return area.FilterByAvailableText.Font end)
    local style = look(function() return area.CraftButton_Style_Allowed end)
    local info = newLabel(area, "Info", font, -2, WHITE, log)
    info:SetAutoWrapText(true)
    local slot = area.Screen_Crafting:AddChildToCanvas(info)
    local top = CRAFT_TOP + CRAFT_HEIGHT + 6
    slot:SetPosition({ X = CRAFT_LEFT, Y = top })
    slot:SetSize({ X = CRAFT_WIDTH, Y = 1068 - top })
    slot:SetZOrder(20)
    for _, button in ipairs(CRAFT_BUTTONS) do
        local box = newBox(area, button.key, style, button.color, log)
        slot = area.Screen_Crafting:AddChildToCanvas(box)
        slot:SetPosition({ X = CRAFT_LEFT + button.x, Y = CRAFT_TOP })
        slot:SetSize({ X = button.width, Y = CRAFT_HEIGHT })
        slot:SetZOrder(20)
        -- The caption lies on top of the button instead of in it: a checkbox cannot center its content vertically.
        local text = newLabel(area, button.key, font, 0, WHITE, log)
        text:SetText(FText(button.caption or ""))
        slot = area.Screen_Crafting:AddChildToCanvas(text)
        slot:SetAutoSize(true)
        slot:SetAlignment({ X = 0.5, Y = 0.5 })
        slot:SetPosition({ X = CRAFT_LEFT + button.x + button.width / 2, Y = CRAFT_TOP + CRAFT_HEIGHT / 2 })
        slot:SetZOrder(21)
    end
end

-- caption: the main button's text, or nil for no buttons; times, most: the chosen count and its limit, or nil to leave
-- out the buttons that change it; info: the text under the buttons, or "".
function M.showCrafting(area, caption, times, most, info, log)
    local own = craftWidgets(area)
    if not own.TextInfo then
        if not caption and info == "" then return end
        addCraftWidgets(area, log)
        own = craftWidgets(area)
    end
    for _, button in ipairs(CRAFT_BUTTONS) do
        local main = button.key == "Craft"
        local visible = caption ~= nil and (main or times ~= nil)
        local box, text = own["Option" .. button.key], own["Text" .. button.key]
        show(box, visible and 0 or M.COLLAPSED)
        show(text, visible and SELF_HIT_TEST_INVISIBLE or M.COLLAPSED)
        if visible and main then setText(text, caption) end
        if visible and not main then
            local usable = times < most
            if button.key == "Min" or button.key == "Less" then usable = times > 1 end
            if box:GetIsEnabled() ~= usable then box:SetIsEnabled(usable); text:SetIsEnabled(usable) end
        end
    end
    setText(own.TextInfo, info)
    show(own.TextInfo, info ~= "" and SELF_HIT_TEST_INVISIBLE or M.COLLAPSED)
end

-- Which of the mod's buttons was clicked since the last call: "Craft", "Min", "Less", "More", "Max" or nil.
function M.craftClicked(area)
    local own, clicked = craftWidgets(area), nil
    for _, button in ipairs(CRAFT_BUTTONS) do
        local box = own["Option" .. button.key]
        if box and box:IsChecked() then
            box:SetIsChecked(false)
            clicked = clicked or button.key
        end
    end
    return clicked
end

-- The recipe the game's "previous recipe" button goes to.
function M.previousRecipe(area)
    local entry = area.ItemRowShortcutFrom
    return M.valid(entry) and rowName(entry.RecipeRow) or nil
end
function M.setPreviousRecipe(area, id)
    local entry = entryOf(area, id)
    if not entry or entry.bUnlocked ~= true then return end
    area.ItemRowShortcutFrom = entry
    area.Button_ReturnToPrevRecipe:SetVisibility(0)
end

return M
