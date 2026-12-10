-- Sell by Quality store glue: LuaCs type/member registration, Harmony patches, store UI quality
-- lines, owned-text split display, and sale steering (SP, MP inventory, MP submarine).
-- Loaded by Lua/Autorun/init.lua via dofile; attaches to the SellByQuality table.

local SBQ = SellByQuality
local core = SBQ.core

local M = {}

-- Constants ---------------------------------------------------------------------------------------

local QUALITY_GROUP_TAG = "sbq_quality_group"
local TAB_SELL = "sell"
local TAB_SELL_SUB = "sell_sub"

local STORE_CLASS = "Barotrauma.Store"
local STORE_TAB_CLASS = "Barotrauma.Store+StoreTab"
local ITEM_QUANTITY_CLASS = "Barotrauma.Store+ItemQuantity"
local CARGO_MANAGER_CLASS = "Barotrauma.CargoManager"
local SOLD_ENTITY_CLASS = "Barotrauma.CargoManager+SoldEntity"
local SELL_STATUS_CLASS = "Barotrauma.CargoManager+SoldEntity+SellStatus"
local SOLD_ITEM_CLASS = "Barotrauma.SoldItem"
local SELL_ORIGIN_CLASS = "Barotrauma.SoldItem+SellOrigin"
local PURCHASED_ITEM_CLASS = "Barotrauma.PurchasedItem"
local STORE_INFO_CLASS = "Barotrauma.Location+StoreInfo"
local CAMPAIGN_UI_CLASS = "Barotrauma.CampaignUI"
local CAMPAIGN_MODE_CLASS = "Barotrauma.CampaignMode"
local CREW_MANAGER_CLASS = "Barotrauma.CrewManager"
local HOLDABLE_CLASS = "Barotrauma.Items.Components.Holdable"
local WIRE_CLASS = "Barotrauma.Items.Components.Wire"
local CHARACTER_CLASS = "Barotrauma.Character"
local LAYOUT_GROUP_CLASS = "Barotrauma.GUILayoutGroup"

-- Module state (reset on install / cl_reloadlua / roundEnd) ---------------------------------------

local state = core.new_state()
local active = false
local registered_patches = {} -- array of { id, class_name, method, param_types, hook_type }
local logged_errors = {}
local active_sale = nil -- set only for the duration of CargoManager.SellItems
local owned_totals = {} -- prefab_id -> vanilla OwnedItems[prefab].Total
local owned_high = {} -- prefab_id -> { [q] = count } for q >= 1
local owned_scan_valid = false -- true once owned_high matches owned_totals (F9)
local base_owned_text = {} -- prefab_id -> vanilla owned label string (idempotent re-fit)
local quality_labels_cache = nil -- { rich = { [q] = str }, plain = { [q] = str }, short = { [q] = str } }
local StoreTab = nil
local SellOrigin = nil

-- Helpers -----------------------------------------------------------------------------------------

local function get_time()
    local timer = _G["Timer"]
    if timer ~= nil and timer.GetTime ~= nil then
        local ok, t = pcall(function() return timer.GetTime() end)
        if ok and type(t) == "number" then
            return t
        end
    end
    return os.clock()
end

local function log_error_once(context, err)
    local msg = context .. ": " .. (tostring(err):match("^[^\r\n]*") or "")
    if logged_errors[msg] then return end
    logged_errors[msg] = true
    SBQ.log("error (logged once) in " .. msg)
end

local function try(context, fn)
    local ok, value = pcall(fn)
    if ok then return value end
    log_error_once(context, value)
    return nil
end

-- Iterates either a MoonSharp IEnumerable function/userdata iterator or a Lua array table
-- (MoonSharp converts CLR IList to a Lua table, while IEnumerable becomes a callable iterator).
local function iter_clr(coll)
    if coll == nil then
        return function() return nil end
    end
    if type(coll) == "table" then
        local i = 0
        return function()
            i = i + 1
            return coll[i]
        end
    end
    return coll
end

-- Iterates a CLR Dictionary (Lua table in MoonSharp, or iterator of { Key, Value } in stubs).
local function iter_dict(dict)
    if dict == nil then
        return function() return nil end
    end
    if type(dict) == "table" then
        local k, v = nil, nil
        return function()
            k, v = next(dict, k)
            if k == nil then return nil end
            return k, v
        end
    end
    return function()
        local entry = dict()
        if entry == nil then return nil end
        return entry.Key, entry.Value
    end
end

local function to_list(coll)
    local out = {}
    for item in iter_clr(coll) do
        out[#out + 1] = item
    end
    return out
end

local function prefab_id_of(prefab)
    if prefab == nil then return nil end
    local id = prefab.Identifier
    if id == nil then return nil end
    return tostring(id)
end

local function tab_to_key(tab)
    if StoreTab == nil or tab == nil then return nil end
    if tab == StoreTab.Sell then return TAB_SELL end
    if tab == StoreTab.SellSub then return TAB_SELL_SUB end
    return nil
end

local function make_raw_lstring(s)
    if RawLString ~= nil then
        return RawLString(s)
    end
    return s
end

local function make_rich_string(s, is_rich)
    if RichString ~= nil then
        local loc = make_raw_lstring(s)
        if is_rich then
            return RichString.Rich(loc)
        end
        return RichString.Plain(loc)
    end
    return s
end

local function localized_value(loc)
    if loc == nil then return "" end
    if type(loc) == "string" then return loc end
    local ok, val = pcall(function() return loc.Value end)
    if ok and type(val) == "string" then return val end
    return tostring(loc)
end

local function rich_sanitized_value(rs)
    if rs == nil then return "" end
    if type(rs) == "string" then return rs end
    local ok, val = pcall(function() return rs.SanitizedValue end)
    if ok and type(val) == "string" then return val end
    return tostring(rs)
end

-- Quality labels from the game's localized text (itemname.quality0..3, B2) ------------------------

local function load_quality_labels()
    local rich_map = {}
    local plain_map = {}
    for q = 0, 3 do
        local raw = try("TextManager.Get", function()
            local tag = "itemname.quality" .. tostring(q)
            local loc = TextManager.Get(tag)
            local val = localized_value(loc)
            if val == "" or val == tag then
                local empty_loc = LocalizedString ~= nil and LocalizedString.EmptyString or make_raw_lstring("")
                loc = TextManager.GetWithVariable(tag, "[itemname]", empty_loc)
                val = localized_value(loc)
            end
            return val
        end) or ""
        local parsed = core.parse_quality_label(raw, q)
        rich_map[q] = parsed.rich
        plain_map[q] = parsed.plain
    end
    local short_map = core.shorten_quality_labels(plain_map)
    return {
        rich = rich_map,
        plain = plain_map,
        short = short_map,
    }
end

local function get_quality_labels()
    if quality_labels_cache == nil then
        quality_labels_cache = load_quality_labels()
    end
    return quality_labels_cache
end

local function get_quality_label(q)
    local labels = get_quality_labels()
    if labels.rich[q] ~= nil then
        return labels.rich[q], labels.short[q] or labels.plain[q]
    end
    -- Fallback for qualities > 3, matching vanilla Inventory.cs:159 (falls back to quality3).
    if q > 3 and labels.rich[3] ~= nil then
        return labels.rich[3], labels.short[3] or labels.plain[3]
    end
    local fallback = "Q" .. tostring(q)
    return fallback, fallback
end

-- Item extraction helpers -------------------------------------------------------------------------

local function extract_item_records(coll, keep_all)
    local records = {}
    for item in iter_clr(coll) do
        if item ~= nil then
            local rec = try("extract_item", function()
                if not keep_all and item.Removed == true then return nil end
                local pid = prefab_id_of(item.Prefab)
                if not keep_all and pid == nil then return nil end
                local q = item.Quality
                if type(q) ~= "number" then q = 0 end
                local cond_pct = item.ConditionPercentage
                if type(cond_pct) ~= "number" then cond_pct = 100 end
                local cond = item.Condition
                if type(cond) ~= "number" then cond = cond_pct end
                return {
                    item = item,
                    id = item.ID or 0,
                    prefab_id = pid,
                    quality = q,
                    condition_pct = cond_pct,
                    condition = cond,
                    removed = item.Removed == true,
                }
            end)
            if rec ~= nil then
                records[#records + 1] = rec
            elseif keep_all then
                records[#records + 1] = {
                    item = item,
                    id = 0,
                    prefab_id = nil,
                    quality = 0,
                    condition_pct = 100,
                    condition = 100,
                    removed = false,
                }
            end
        end
    end
    return records
end

local function get_crate_quantities(cm, tab_key, active_store)
    local map = {}
    if cm == nil or active_store == nil then return map end
    local items = nil
    if tab_key == TAB_SELL then
        items = cm.GetSellCrateItems(active_store)
    elseif tab_key == TAB_SELL_SUB then
        items = cm.GetSubCrateItems(active_store)
    end
    for pi in iter_clr(items) do
        if pi ~= nil then
            local pid = prefab_id_of(pi.ItemPrefab)
            if pid ~= nil and (pi.Quantity or 0) > 0 then
                map[pid] = pi.Quantity
            end
        end
    end
    return map
end

local function get_crate_quantity(cm, tab_key, active_store, prefab)
    if cm == nil or active_store == nil or prefab == nil then return 0 end
    local pi = nil
    if tab_key == TAB_SELL then
        pi = cm.GetSellCrateItem(active_store, prefab)
    elseif tab_key == TAB_SELL_SUB then
        pi = cm.GetSubCrateItem(active_store, prefab)
    end
    if pi == nil then return 0 end
    return pi.Quantity or 0
end

local function get_tab_permissions(store, tab_key)
    if tab_key == TAB_SELL then
        return store.HasSellInventoryPermissions == true
    elseif tab_key == TAB_SELL_SUB then
        return store.HasSellSubPermissions == true
    end
    return false
end

local function get_sellable_items_for_tab(cm, tab_key)
    if cm == nil then return {} end
    if tab_key == TAB_SELL then
        local controlled = Character ~= nil and Character.Controlled or nil
        if controlled == nil then return {} end
        return extract_item_records(cm.GetSellableItems(controlled))
    elseif tab_key == TAB_SELL_SUB then
        return extract_item_records(cm.GetSellableItemsFromSub())
    end
    return {}
end

-- Owned items quality scan & owned-text split (B6) ------------------------------------------------

local function is_item_and_containers_interactable(item)
    local cur = item
    while cur ~= nil do
        if cur.IsPlayerTeamInteractable ~= true then
            return false
        end
        cur = cur.Container
    end
    return true
end

local function is_sub_owned_candidate(item)
    if item == nil or item.Removed == true then return false end
    if (item.Quality or 0) <= 0 then return false end
    for comp in iter_clr(item.Components) do
        if comp ~= nil then
            if LuaUserData.IsTargetType(comp, HOLDABLE_CLASS) then
                if comp.Attachable == true and comp.Attached == true then
                    return false
                end
            elseif LuaUserData.IsTargetType(comp, WIRE_CLASS) then
                for conn in iter_clr(comp.Connections) do
                    if conn ~= nil then
                        return false
                    end
                end
            end
        end
    end
    if not is_item_and_containers_interactable(item) then
        return false
    end
    local root_owner = item.GetRootInventoryOwner()
    if root_owner ~= nil and LuaUserData.IsTargetType(root_owner, CHARACTER_CLASS) then
        return false
    end
    return true
end

local function read_owned_totals(store)
    local totals = {}
    try("OwnedItems", function()
        for prefab, qty in iter_dict(store.OwnedItems) do
            local pid = prefab_id_of(prefab)
            if pid ~= nil and qty ~= nil and (qty.Total or 0) > 0 then
                totals[pid] = qty.Total
            end
        end
    end)
    return totals
end

local function totals_equal(a, b)
    for k, v in pairs(a) do
        if b[k] ~= v then return false end
    end
    for k in pairs(b) do
        if a[k] == nil then return false end
    end
    return true
end

local function refresh_owned_quality_counts(store, force)
    local active_store = store.ActiveStore
    if active_store == nil then
        owned_totals = {}
        owned_high = {}
        owned_scan_valid = false
        return
    end

    local new_totals = read_owned_totals(store)
    if not force and owned_scan_valid and totals_equal(owned_totals, new_totals) then
        return
    end

    owned_totals = new_totals
    owned_high = {}
    owned_scan_valid = true

    if next(owned_totals) == nil then
        return
    end

    local seen_ids = {}
    local function count_high_item(item)
        if item == nil or item.Removed == true then return end
        local q = item.Quality or 0
        if q <= 0 then return end
        local id = item.ID
        if id ~= nil and id ~= 0 then
            if seen_ids[id] then return end
            seen_ids[id] = true
        end
        local prefab = item.Prefab
        if prefab == nil then return end
        local pid = prefab_id_of(prefab)
        if pid == nil or owned_totals[pid] == nil then return end
        local by_q = owned_high[pid]
        if by_q == nil then
            by_q = {}
            owned_high[pid] = by_q
        end
        by_q[q] = (by_q[q] or 0) + 1
    end

    -- Submarine items (same filter as Store.UpdateOwnedItems, Store.cs:2026-2040).
    try("Submarine.MainSub.GetItems", function()
        local main_sub = Submarine ~= nil and Submarine.MainSub or nil
        if main_sub == nil then return end
        for item in iter_clr(main_sub.GetItems(true)) do
            if is_sub_owned_candidate(item) then
                count_high_item(item)
            end
        end
    end)

    -- Crew character inventories (same set as Store.UpdateOwnedItems, Store.cs:2041-2051).
    try("CrewManager.GetCharacters", function()
        local campaign_ui = store.campaignUI
        local crew_manager = nil
        if campaign_ui ~= nil and campaign_ui.Campaign ~= nil then
            crew_manager = campaign_ui.Campaign.CrewManager
        end
        if crew_manager == nil and Game ~= nil and Game.GameSession ~= nil then
            crew_manager = Game.GameSession.CrewManager
        end
        if crew_manager == nil then return end
        for character in iter_clr(crew_manager.GetCharacters()) do
            if character ~= nil and character.Inventory ~= nil then
                for item in iter_clr(character.Inventory.FindAllItems(nil, true)) do
                    count_high_item(item)
                end
            end
        end
    end)
end

local function is_sell_tab_component(store, item_component)
    if store == nil or item_component == nil then return false end
    local parent = item_component.Parent
    if parent == nil then return false end
    if store.storeSellList ~= nil and parent == store.storeSellList.Content then return true end
    if store.storeRequestedGoodGroup ~= nil and parent == store.storeRequestedGoodGroup then return true end
    if store.storeSellFromSubList ~= nil and parent == store.storeSellFromSubList.Content then return true end
    if store.storeRequestedSubGoodGroup ~= nil and parent == store.storeRequestedSubGoodGroup then return true end
    if store.shoppingCrateSellList ~= nil and parent == store.shoppingCrateSellList.Content then return true end
    if store.shoppingCrateSellFromSubList ~= nil and parent == store.shoppingCrateSellFromSubList.Content then return true end
    return false
end

local function apply_owned_split_to_row(store, item_component, owned_label, update_tooltip)
    if not is_sell_tab_component(store, item_component) then return end
    local pi = item_component.UserData
    if pi == nil or pi.ItemPrefab == nil then return end
    local pid = prefab_id_of(pi.ItemPrefab)
    if pid == nil then return end

    if owned_label == nil then
        owned_label = item_component.FindChild("owned", true)
    end
    if owned_label == nil then return end

    if update_tooltip then
        local raw_text = rich_sanitized_value(owned_label.Text)
        base_owned_text[pid] = (raw_text ~= "") and raw_text or nil
    end

    local base_text = base_owned_text[pid]
    if base_text == nil then
        base_text = rich_sanitized_value(owned_label.Text)
        if base_text == "" then return end
        base_owned_text[pid] = base_text
    end

    local total = owned_totals[pid]
    local high = owned_high[pid]
    if total == nil or total <= 0 or high == nil then
        if not update_tooltip and total ~= nil and total > 0
            and rich_sanitized_value(owned_label.Text) ~= base_text then
            owned_label.Text = make_rich_string(base_text, false)
        end
        return
    end

    local rect_w = owned_label.Rect ~= nil and owned_label.Rect.Width or 0
    local pad = owned_label.Padding
    local pad_x = (pad ~= nil and ((pad.X or 0) + (pad.Z or 0))) or 0
    local avail_w = rect_w - pad_x
    local scale = owned_label.TextScale or 0.85
    if scale <= 0 then scale = 0.85 end
    local font = owned_label.Font

    local fits_fn = nil
    if avail_w > 0 and font ~= nil then
        fits_fn = function(candidate)
            local size = font.MeasureString(make_raw_lstring(candidate))
            return (size.X * scale) <= avail_w
        end
    end

    local labels = get_quality_labels()
    local formatted = core.format_owned_split(base_text, total, high, labels.short, fits_fn)
    if formatted == nil then return end

    local final_text = formatted.display
    if not formatted.fits and avail_w > 0 and font ~= nil and ToolBox ~= nil then
        local limit_w = math.max(10, math.floor(avail_w / scale))
        final_text = localized_value(ToolBox.LimitString(make_raw_lstring(final_text), font, limit_w))
    end
    owned_label.Text = make_rich_string(final_text, false)

    if update_tooltip and item_component.ToolTip ~= nil then
        local existing_tip = localized_value(item_component.ToolTip.NestedStr or item_component.ToolTip)
        -- The vanilla tooltip already gives the total, so only the breakdown is added.
        if existing_tip ~= "" and not existing_tip:find(formatted.breakdown, 1, true) then
            item_component.ToolTip = make_rich_string(existing_tip .. "\n" .. formatted.breakdown, true)
        end
    end
end

-- Quality selector rows UI (B1, B2, B3, B4, B7) ---------------------------------------------------

local function base_row_height()
    local y_scale = (GUI ~= nil and GUI.yScale) or 1.0
    return math.floor(y_scale * 80)
end

local function quality_line_height()
    local y_scale = (GUI ~= nil and GUI.yScale) or 1.0
    return math.max(22, math.floor(y_scale * 24))
end

local function find_top_layout_group(item_frame)
    for child in iter_clr(item_frame.Children) do
        if child ~= nil and child.UserData ~= QUALITY_GROUP_TAG then
            if LuaUserData.IsTargetType(child, LAYOUT_GROUP_CLASS) then
                return child
            end
        end
    end
    return nil
end

local function remove_quality_group(item_frame)
    local existing = item_frame.FindChild(QUALITY_GROUP_TAG, false)
    if existing ~= nil then
        local saved_base_h = existing.RectTransform ~= nil
            and existing.RectTransform.AbsoluteOffset ~= nil
            and existing.RectTransform.AbsoluteOffset.Y or nil
        item_frame.RemoveChild(existing)
        return true, saved_base_h
    end
    return false, nil
end

local function restore_vanilla_row_height(item_frame, base_h)
    local width = item_frame.Rect.Width
    local top_group = find_top_layout_group(item_frame)
    if item_frame.RectTransform.NonScaledSize.Y ~= base_h then
        item_frame.RectTransform.Resize(Point(width, base_h), false)
    end
    if top_group ~= nil then
        local top_w = (top_group.Rect ~= nil and top_group.Rect.Width > 0)
            and top_group.Rect.Width or math.floor(width * 0.95)
        top_group.RectTransform.SetPosition(GUI.Anchor.Center)
        top_group.RectTransform.Resize(Point(top_w, base_h), false)
    end
end

local function handle_quality_step(store, tab_key, store_id, prefab, pid, pi, quality, delta)
    if not active then return false end
    local active_store = store.ActiveStore
    local cm = store.CargoManager
    if active_store == nil or cm == nil then return false end
    if tostring(active_store.Identifier) ~= store_id then return false end
    if not get_tab_permissions(store, tab_key) then return false end

    local records = get_sellable_items_for_tab(cm, tab_key)
    local grouped = core.group_items_by_prefab(records)
    local group = grouped[pid]
    if group == nil then return false end

    local crate_before = get_crate_quantity(cm, tab_key, active_store, prefab)
    local prev_choice = core.get_choice(state, tab_key, store_id, pid)
    local allowed, next_choice = core.step_choice(group.count_by_q, prev_choice, crate_before, quality, delta)
    if not allowed then return false end

    local modified = false
    if tab_key == TAB_SELL then
        modified = store.ModifySellQuantity(pi, delta) == true
    elseif tab_key == TAB_SELL_SUB then
        modified = store.ModifySellFromSubQuantity(pi, delta) == true
    end
    if not modified then return false end

    local crate_after = get_crate_quantity(cm, tab_key, active_store, prefab)
    if crate_after - crate_before ~= delta then
        -- Vanilla crate rejected the change (e.g. MaxSoldItemsPerList): reconcile against actual crate.
        local reconciled = core.reconcile_choice(group.count_by_q, prev_choice, crate_after)
        core.set_choice(state, tab_key, store_id, pid, reconciled)
        return false
    end

    core.set_choice(state, tab_key, store_id, pid, next_choice)
    return true
end

local function build_quality_group(store, tab_key, store_id, item_frame, pi, pid, count_by_q, chosen, has_perms, base_h)
    local qualities = core.sorted_qualities(count_by_q)
    local row_base_h = (base_h ~= nil and base_h > 0) and base_h or base_row_height()
    local line_h = quality_line_height()
    local spacing = 2
    local pad_bottom = 4
    local extra_h = (#qualities * line_h) + (math.max(0, #qualities - 1) * spacing) + pad_bottom

    local width = item_frame.Rect.Width
    local top_group = find_top_layout_group(item_frame)
    local top_w = (top_group ~= nil and top_group.Rect ~= nil and top_group.Rect.Width > 0)
        and top_group.Rect.Width or math.floor(width * 0.95)
    if top_group ~= nil then
        top_group.RectTransform.SetPosition(GUI.Anchor.TopCenter)
        top_group.RectTransform.IsFixedSize = true
        top_group.RectTransform.Resize(Point(top_w, row_base_h), false)
    end

    item_frame.RectTransform.Resize(Point(width, row_base_h + extra_h), false)

    local group_rt = GUI.RectTransform(Point(top_w, extra_h - pad_bottom), item_frame.RectTransform, GUI.Anchor.TopCenter)
    group_rt.AbsoluteOffset = Point(0, row_base_h)
    group_rt.IsFixedSize = true
    local group_layout = GUI.LayoutGroup(group_rt, false, GUI.Anchor.TopLeft)
    group_layout.AbsoluteSpacing = spacing
    group_layout.CanBeFocused = false
    group_layout.UserData = QUALITY_GROUP_TAG

    local font = GUI.Style.SmallFont or GUI.Style.Font
    local prefab = pi.ItemPrefab

    for _, q in ipairs(qualities) do
        local avail_q = count_by_q[q] or 0
        local chosen_q = (chosen and chosen[q]) or 0
        local rich_label = get_quality_label(q)

        local row_rt = GUI.RectTransform(Point(top_w, line_h), group_layout.RectTransform, GUI.Anchor.TopLeft)
        row_rt.IsFixedSize = true
        local row_layout = GUI.LayoutGroup(row_rt, true, GUI.Anchor.CenterLeft)
        row_layout.Stretch = true
        row_layout.RelativeSpacing = 0.01
        row_layout.CanBeFocused = false
        row_layout.UserData = "sbq_q_row"

        local name_block = GUI.TextBlock(
            GUI.RectTransform(Vector2(0.48, 1.0), row_layout.RectTransform),
            make_rich_string(rich_label, true),
            nil,
            font,
            GUI.Alignment.CenterLeft
        )
        name_block.CanBeFocused = false
        name_block.AutoScaleHorizontal = true

        local avail_block = GUI.TextBlock(
            GUI.RectTransform(Vector2(0.14, 1.0), row_layout.RectTransform),
            make_rich_string(tostring(avail_q), false),
            nil,
            font,
            GUI.Alignment.CenterRight
        )
        avail_block.CanBeFocused = false

        local minus_btn = GUI.Button(
            GUI.RectTransform(Vector2(0.11, 0.85), row_layout.RectTransform),
            make_raw_lstring("-"),
            GUI.Alignment.Center,
            "GUIButtonSmall"
        )
        minus_btn.ClickSound = GUI.SoundType.Cart
        minus_btn.Enabled = has_perms and chosen_q > 0
        minus_btn.UserData = "sbq_q_minus"
        minus_btn.OnClicked = function()
            return try("minus.OnClicked", function()
                return handle_quality_step(store, tab_key, store_id, prefab, pid, pi, q, -1)
            end) == true
        end

        local chosen_block = GUI.TextBlock(
            GUI.RectTransform(Vector2(0.12, 1.0), row_layout.RectTransform),
            make_rich_string(tostring(chosen_q), false),
            nil,
            font,
            GUI.Alignment.Center
        )
        chosen_block.CanBeFocused = false
        chosen_block.UserData = "sbq_q_count"

        local plus_btn = GUI.Button(
            GUI.RectTransform(Vector2(0.11, 0.85), row_layout.RectTransform),
            make_raw_lstring("+"),
            GUI.Alignment.Center,
            "GUIButtonSmall"
        )
        plus_btn.ClickSound = GUI.SoundType.Cart
        plus_btn.Enabled = has_perms and chosen_q < avail_q
        plus_btn.UserData = "sbq_q_plus"
        plus_btn.OnClicked = function()
            return try("plus.OnClicked", function()
                return handle_quality_step(store, tab_key, store_id, prefab, pid, pi, q, 1)
            end) == true
        end

        row_layout.Recalculate()
    end

    group_layout.Recalculate()
end

local function update_row_container(store, tab_key, store_id, container, grouped, crate_map, has_perms)
    if container == nil then return false end
    local changed = false
    for child in iter_clr(container.Children) do
        if child ~= nil and child.UserData ~= nil and LuaUserData.IsTargetType(child.UserData, PURCHASED_ITEM_CLASS) then
            local pi = child.UserData
            local pid = prefab_id_of(pi.ItemPrefab)
            if pid ~= nil then
                local had_lines, saved_base_h = remove_quality_group(child)
                local group = grouped[pid]
                local crate_qty = crate_map[pid] or 0
                if group ~= nil and core.has_multiple_qualities(group.count_by_q) then
                    local row_base_h = (had_lines and saved_base_h ~= nil and saved_base_h > 0)
                        and saved_base_h
                        or (child.Rect ~= nil and child.Rect.Height > 0 and child.Rect.Height or base_row_height())
                    local prev_choice = core.get_choice(state, tab_key, store_id, pid)
                    local reconciled = core.reconcile_choice(group.count_by_q, prev_choice, crate_qty)
                    core.set_choice(state, tab_key, store_id, pid, reconciled)
                    build_quality_group(
                        store, tab_key, store_id, child, pi, pid,
                        group.count_by_q, reconciled, has_perms, row_base_h
                    )
                    changed = true
                else
                    core.drop_choice(state, tab_key, store_id, pid)
                    if had_lines then
                        local row_base_h = (saved_base_h ~= nil and saved_base_h > 0)
                            and saved_base_h or base_row_height()
                        restore_vanilla_row_height(child, row_base_h)
                        changed = true
                    end
                end
                apply_owned_split_to_row(store, child, nil, false)
            end
        end
    end
    return changed
end

local function resize_deals_group(deals_group)
    if deals_group == nil or deals_group.Parent == nil then return end
    local total_h = 0
    for child in iter_clr(deals_group.Children) do
        if child ~= nil then
            total_h = total_h + child.Rect.Height
        end
    end
    if total_h <= 0 then return end
    local parent_frame = deals_group.Parent
    if parent_frame.Rect.Height == total_h and deals_group.Rect.Height == total_h then
        return
    end
    local w = parent_frame.Rect.Width
    parent_frame.RectTransform.Resize(Point(w, total_h), false)
    deals_group.RectTransform.Resize(Point(w, total_h), false)
    deals_group.Recalculate()
end

local function refresh_sell_tab_ui(store, tab_key)
    if not active then return end
    -- Any UI refresh happens outside CargoManager.SellItems; clear stale active_sale defensively.
    active_sale = nil

    local active_store = store.ActiveStore
    local cm = store.CargoManager
    if active_store == nil or cm == nil then return end

    -- F9: rescan owned quality counts when a sell list is rebuilt.
    refresh_owned_quality_counts(store, true)

    local store_id = tostring(active_store.Identifier)
    local list_box = tab_key == TAB_SELL and store.storeSellList or store.storeSellFromSubList
    local deals_group = tab_key == TAB_SELL and store.storeRequestedGoodGroup or store.storeRequestedSubGoodGroup
    if list_box == nil then return end

    local records = get_sellable_items_for_tab(cm, tab_key)
    local grouped = core.group_items_by_prefab(records)
    local crate_map = get_crate_quantities(cm, tab_key, active_store)
    core.drop_choices_not_in_crate(state, tab_key, store_id, crate_map)

    local has_perms = get_tab_permissions(store, tab_key)
    local saved_scroll = list_box.BarScroll

    local list_changed = update_row_container(store, tab_key, store_id, list_box.Content, grouped, crate_map, has_perms)
    local deals_changed = false
    if deals_group ~= nil then
        deals_changed = update_row_container(store, tab_key, store_id, deals_group, grouped, crate_map, has_perms)
        if deals_changed then
            resize_deals_group(deals_group)
        end
    end

    if list_changed or deals_changed then
        list_box.RecalculateChildren()
        list_box.UpdateScrollBarSize()
        list_box.BarScroll = saved_scroll
    end
end

-- Patch callbacks ---------------------------------------------------------------------------------

local function on_sell_items_before(instance, ptable)
    if not active then return end
    try("SellItems.Before", function()
        local tab_key = tab_to_key(ptable["sellingMode"])
        if tab_key == nil then
            active_sale = nil
            return
        end
        local store_id_obj = ptable["storeIdentifier"]
        local store_id = store_id_obj ~= nil and tostring(store_id_obj) or ""
        local target_quantities = {}
        for pi in iter_clr(ptable["itemsToSell"]) do
            if pi ~= nil then
                local pid = prefab_id_of(pi.ItemPrefab)
                if pid ~= nil and (pi.Quantity or 0) > 0 then
                    target_quantities[pid] = (target_quantities[pid] or 0) + pi.Quantity
                end
            end
        end

        local is_mp = Game.IsMultiplayer == true
        local is_mp_sub = is_mp and (tab_key == TAB_SELL_SUB)
        local prev_sold_items_count = 0
        local prev_sold_entities_count = 0
        if is_mp then
            prev_sold_items_count = #to_list(instance.GetSoldItems(store_id_obj, false))
        end
        if is_mp_sub then
            prev_sold_entities_count = #to_list(instance.SoldEntities)
        end

        active_sale = {
            cm = instance,
            tab_key = tab_key,
            store_id = store_id,
            store_id_obj = store_id_obj,
            target_quantities = target_quantities,
            prev_sold_items_count = prev_sold_items_count,
            prev_sold_entities_count = prev_sold_entities_count,
            mp_sub_candidates = nil,
            handled_get_sellable = false,
            is_mp = is_mp,
            is_mp_sub = is_mp_sub,
        }
    end)
end

local function handle_get_sellable_after(instance, ptable, expected_tab)
    if not active then return end
    local is_mp = Game.IsMultiplayer == true
    local sale = active_sale
    local is_this_sale = sale ~= nil
        and not sale.handled_get_sellable
        and sale.cm == instance
        and sale.tab_key == expected_tab

    local active_recent = nil
    if is_mp then
        active_recent = core.get_active_recently_sold(state, get_time())
    end

    if not is_this_sale then
        if not is_mp or active_recent == nil or next(active_recent) == nil then
            return
        end
        local ok, filtered = pcall(function()
            local out = {}
            for item in iter_clr(ptable.OriginalReturnValue) do
                if item ~= nil then
                    local id = item.ID
                    if id == nil or id == 0 or not active_recent[id] then
                        out[#out + 1] = item
                    end
                end
            end
            return out
        end)
        if not ok then
            log_error_once("GetSellable.Filter." .. expected_tab, filtered)
            return
        end
        return filtered
    end

    sale.handled_get_sellable = true

    local ok, reordered = pcall(function()
        local raw_records = extract_item_records(ptable.OriginalReturnValue, not is_mp)
        local records = is_mp and core.filter_recently_sold(raw_records, active_recent) or raw_records
        local choices = core.get_choices_for_tab_store(state, sale.tab_key, sale.store_id)
        local ordered_items, chosen_by_prefab = core.order_items_for_sale(
            records,
            sale.target_quantities,
            choices
        )
        if sale.is_mp_sub then
            sale.mp_sub_candidates = chosen_by_prefab
        end
        return ordered_items
    end)

    if not ok then
        log_error_once("GetSellable." .. expected_tab, reordered)
        return
    end
    if reordered ~= nil then
        return reordered
    end
end

local function on_get_sellable_items_after(instance, ptable)
    return handle_get_sellable_after(instance, ptable, TAB_SELL)
end

local function on_get_sellable_items_from_sub_after(instance, ptable)
    return handle_get_sellable_after(instance, ptable, TAB_SELL_SUB)
end

local function apply_mp_sub_assignments(cm, sale, active_recent)
    if not sale.is_mp_sub or sale.mp_sub_candidates == nil then return end

    local all_sold_items = to_list(cm.GetSoldItems(sale.store_id_obj, false))
    local all_sold_entities = to_list(cm.SoldEntities)

    local new_sold_items = {}
    for i = sale.prev_sold_items_count + 1, #all_sold_items do
        local si = all_sold_items[i]
        if si ~= nil then
            new_sold_items[#new_sold_items + 1] = {
                ref = si,
                prefab_id = prefab_id_of(si.ItemPrefab),
                id = si.ID or 0,
                origin_is_sub = (SellOrigin ~= nil and si.Origin == SellOrigin.Submarine),
                removed = si.Removed == true,
            }
        end
    end

    local new_sold_entities = {}
    for i = sale.prev_sold_entities_count + 1, #all_sold_entities do
        local se = all_sold_entities[i]
        if se ~= nil then
            new_sold_entities[#new_sold_entities + 1] = {
                ref = se,
                prefab_id = prefab_id_of(se.ItemPrefab),
                has_item = se.Item ~= nil,
            }
        end
    end

    local assignments = core.assign_mp_sub_sold_entries(
        new_sold_items,
        new_sold_entities,
        sale.mp_sub_candidates,
        active_recent
    )

    for _, entry in ipairs(assignments) do
        local si = entry.sold_item
        local se = entry.sold_entity
        if (si.ID or 0) == 0 and se.Item == nil then
            local ok_id, err_id = pcall(function() si.SetItemId(entry.id) end)
            if ok_id then
                local ok_item, err_item = pcall(function() se.SetItem(entry.item) end)
                if not ok_item then
                    log_error_once("SoldEntity.SetItem", err_item)
                end
            else
                log_error_once("SoldItem.SetItemId", err_id)
            end
        end
    end
end

local function record_mp_sent_ids(cm, sale, now)
    local all_sold_items = to_list(cm.GetSoldItems(sale.store_id_obj, false))
    local sent_ids = {}
    for i = sale.prev_sold_items_count + 1, #all_sold_items do
        local si = all_sold_items[i]
        if si ~= nil and si.ID ~= nil and si.ID ~= 0 then
            sent_ids[#sent_ids + 1] = si.ID
        end
    end
    if #sent_ids > 0 then
        core.record_recently_sold(state, sent_ids, now)
    end
end

local function on_sell_items_after(instance, _ptable)
    local sale = active_sale
    active_sale = nil
    if not active or sale == nil or sale.cm ~= instance then return end

    try("SellItems.After", function()
        if sale.is_mp then
            local now = get_time()
            local active_recent = core.get_active_recently_sold(state, now)
            if sale.is_mp_sub then
                apply_mp_sub_assignments(instance, sale, active_recent)
            end
            record_mp_sent_ids(instance, sale, now)
        end
        -- Drop choices for prefabs sold in this transaction (B4); keep any skipped due to balance.
        local remaining_crate = get_crate_quantities(instance, sale.tab_key, sale.store_id_obj)
        for pid in pairs(sale.target_quantities) do
            if (remaining_crate[pid] or 0) <= 0 then
                core.drop_choice(state, sale.tab_key, sale.store_id, pid)
            end
        end
    end)
end

local function on_refresh_sell_list_after(instance, _ptable)
    if not active then return end
    try("RefreshStoreSellList", function()
        refresh_sell_tab_ui(instance, TAB_SELL)
    end)
end

local function on_refresh_sell_sub_list_after(instance, _ptable)
    if not active then return end
    try("RefreshStoreSellFromSubList", function()
        refresh_sell_tab_ui(instance, TAB_SELL_SUB)
    end)
end

local function on_update_owned_items_after(instance, _ptable)
    if not active then return end
    try("UpdateOwnedItems", function()
        refresh_owned_quality_counts(instance, false)
    end)
end

local function on_set_owned_text_after(instance, ptable)
    if not active then return end
    try("SetOwnedText", function()
        local item_component = ptable["itemComponent"]
        local owned_label = ptable["ownedLabel"]
        apply_owned_split_to_row(instance, item_component, owned_label, true)
    end)
end

local function on_refresh_crate_list_after(instance, ptable)
    if not active then return end
    try("RefreshShoppingCrateList", function()
        local tab_key = tab_to_key(ptable["tab"])
        if tab_key == nil then return end
        local list_box = ptable["listBox"]
        if list_box == nil or list_box.Content == nil then return end
        for child in iter_clr(list_box.Content.Children) do
            if child ~= nil then
                apply_owned_split_to_row(instance, child, nil, false)
            end
        end
    end)
end

-- Installation and S4 fail-safe rollback ----------------------------------------------------------

local function rollback_patches()
    for i = #registered_patches, 1, -1 do
        local p = registered_patches[i]
        pcall(function()
            if p.param_types ~= nil then
                Hook.RemovePatch(p.id, p.class_name, p.method, p.param_types, p.hook_type)
            else
                Hook.RemovePatch(p.id, p.class_name, p.method, p.hook_type)
            end
        end)
    end
    registered_patches = {}
    active = false
    active_sale = nil
end

local function register_type_checked(type_name)
    local ok, desc = pcall(function() return LuaUserData.RegisterType(type_name) end)
    if not ok or desc == nil then
        return nil, "RegisterType(" .. type_name .. ") failed: " .. tostring(desc)
    end
    return desc, nil
end

local function require_members(desc, type_name, members)
    for _, member in ipairs(members) do
        local ok, has = pcall(function() return LuaUserData.HasMember(desc, member) end)
        if not ok or has ~= true then
            return false, "missing member " .. type_name .. "." .. member
        end
    end
    return true, nil
end

local function expose_fields(desc, type_name, fields)
    for _, field in ipairs(fields) do
        local ok, err = pcall(function() LuaUserData.MakeFieldAccessible(desc, field) end)
        if not ok then
            return false, "MakeFieldAccessible(" .. type_name .. "." .. field .. ") failed: " .. tostring(err)
        end
    end
    return true, nil
end

local function expose_properties(desc, type_name, props)
    for _, prop in ipairs(props) do
        local ok, err = pcall(function() LuaUserData.MakePropertyAccessible(desc, prop) end)
        if not ok then
            return false, "MakePropertyAccessible(" .. type_name .. "." .. prop .. ") failed: " .. tostring(err)
        end
    end
    return true, nil
end

local function expose_methods(desc, type_name, methods)
    for _, entry in ipairs(methods) do
        local ok, err = pcall(function()
            if entry.param_types ~= nil then
                LuaUserData.MakeMethodAccessible(desc, entry.name, entry.param_types)
            else
                LuaUserData.MakeMethodAccessible(desc, entry.name)
            end
        end)
        if not ok then
            return false, "MakeMethodAccessible(" .. type_name .. "." .. entry.name .. ") failed: " .. tostring(err)
        end
    end
    return true, nil
end

local function add_patch(name, class_name, method, param_types, callback, hook_type)
    local id = "SellByQuality." .. name
    local ok, err = pcall(function()
        if param_types ~= nil then
            Hook.Patch(id, class_name, method, param_types, callback, hook_type)
        else
            Hook.Patch(id, class_name, method, callback, hook_type)
        end
    end)
    if not ok then
        return false, "Hook.Patch(" .. class_name .. "." .. method .. ") failed: " .. tostring(err)
    end
    registered_patches[#registered_patches + 1] = {
        id = id,
        class_name = class_name,
        method = method,
        param_types = param_types,
        hook_type = hook_type,
    }
    return true, nil
end

function M.reset_round()
    core.reset_choices(state)
    core.reset_recently_sold(state)
    active_sale = nil
    owned_totals = {}
    owned_high = {}
    owned_scan_valid = false
    base_owned_text = {}
    quality_labels_cache = nil
end

function M.is_active()
    return active
end

function M.get_state()
    return state
end

-- Registers all needed types, members and patches. On ANY failure, rolls back every patch and
-- stays completely inactive (pure vanilla) with a single clear error reason (S4).
function M.install()
    rollback_patches()
    M.reset_round()
    logged_errors = {}

    local function fail(reason)
        rollback_patches()
        SBQ.log("disabled (pure vanilla): " .. tostring(reason))
        return false, reason
    end

    -- 1. Register CLR types.
    local store_desc, err = register_type_checked(STORE_CLASS)
    if not store_desc then return fail(err) end
    local _, err2 = register_type_checked(STORE_TAB_CLASS)
    if err2 then return fail(err2) end
    local _, err3 = register_type_checked(ITEM_QUANTITY_CLASS)
    if err3 then return fail(err3) end
    local cm_desc, err4 = register_type_checked(CARGO_MANAGER_CLASS)
    if not cm_desc then return fail(err4) end
    local se_desc, err5 = register_type_checked(SOLD_ENTITY_CLASS)
    if not se_desc then return fail(err5) end
    local _, err6 = register_type_checked(SELL_STATUS_CLASS)
    if err6 then return fail(err6) end
    local si_desc, err7 = register_type_checked(SOLD_ITEM_CLASS)
    if not si_desc then return fail(err7) end
    local _, err8 = register_type_checked(SELL_ORIGIN_CLASS)
    if err8 then return fail(err8) end
    local pi_desc, err9 = register_type_checked(PURCHASED_ITEM_CLASS)
    if not pi_desc then return fail(err9) end
    local store_info_desc, err10 = register_type_checked(STORE_INFO_CLASS)
    if not store_info_desc then return fail(err10) end
    local _, err11 = register_type_checked(CAMPAIGN_UI_CLASS)
    if err11 then return fail(err11) end
    local _, err12 = register_type_checked(CAMPAIGN_MODE_CLASS)
    if err12 then return fail(err12) end
    local _, err13 = register_type_checked(CREW_MANAGER_CLASS)
    if err13 then return fail(err13) end

    -- 2. Enum tables.
    local ok_tab, tab_enum = pcall(function() return LuaUserData.CreateEnumTable(STORE_TAB_CLASS) end)
    if not ok_tab or tab_enum == nil or tab_enum.Sell == nil or tab_enum.SellSub == nil then
        return fail("CreateEnumTable(" .. STORE_TAB_CLASS .. ") missing Sell/SellSub")
    end
    StoreTab = tab_enum

    local ok_orig, orig_enum = pcall(function() return LuaUserData.CreateEnumTable(SELL_ORIGIN_CLASS) end)
    if not ok_orig or orig_enum == nil or orig_enum.Submarine == nil or orig_enum.Character == nil then
        return fail("CreateEnumTable(" .. SELL_ORIGIN_CLASS .. ") missing Submarine/Character")
    end
    SellOrigin = orig_enum

    -- 3. Expose required private members.
    local ok, merr = expose_fields(store_desc, STORE_CLASS, {
        "storeSellList",
        "storeSellFromSubList",
        "storeRequestedGoodGroup",
        "storeRequestedSubGoodGroup",
        "shoppingCrateSellList",
        "shoppingCrateSellFromSubList",
        "campaignUI",
    })
    if not ok then return fail(merr) end

    ok, merr = expose_properties(store_desc, STORE_CLASS, {
        "ActiveStore",
        "CargoManager",
        "OwnedItems",
        "HasSellInventoryPermissions",
        "HasSellSubPermissions",
    })
    if not ok then return fail(merr) end

    ok, merr = expose_methods(store_desc, STORE_CLASS, {
        { name = "ModifySellQuantity", param_types = { PURCHASED_ITEM_CLASS, "System.Int32", }, },
        { name = "ModifySellFromSubQuantity", param_types = { PURCHASED_ITEM_CLASS, "System.Int32", }, },
    })
    if not ok then return fail(merr) end

    ok, merr = expose_properties(cm_desc, CARGO_MANAGER_CLASS, { "SoldEntities", })
    if not ok then return fail(merr) end

    -- 4. Verify required public and exposed members exist.
    ok, merr = require_members(cm_desc, CARGO_MANAGER_CLASS, {
        "GetSellableItems",
        "GetSellableItemsFromSub",
        "GetSellCrateItems",
        "GetSellCrateItem",
        "GetSubCrateItems",
        "GetSubCrateItem",
        "GetSoldItems",
        "SoldEntities",
    })
    if not ok then return fail(merr) end

    ok, merr = require_members(si_desc, SOLD_ITEM_CLASS, {
        "ID",
        "ItemPrefab",
        "Origin",
        "Removed",
        "SetItemId",
    })
    if not ok then return fail(merr) end

    ok, merr = require_members(se_desc, SOLD_ENTITY_CLASS, {
        "Item",
        "ItemPrefab",
        "Status",
        "SetItem",
    })
    if not ok then return fail(merr) end

    ok, merr = require_members(pi_desc, PURCHASED_ITEM_CLASS, {
        "ItemPrefab",
        "ItemPrefabIdentifier",
        "Quantity",
    })
    if not ok then return fail(merr) end

    ok, merr = require_members(store_info_desc, STORE_INFO_CLASS, { "Identifier", })
    if not ok then return fail(merr) end

    -- 5. Register all patches (if any fails, fail() rolls back all previously registered patches).
    local h_before = Hook.HookMethodType.Before
    local h_after = Hook.HookMethodType.After
    local patch_specs = {
        { "SellItemsBefore", CARGO_MANAGER_CLASS, "SellItems", nil, on_sell_items_before, h_before, },
        { "SellItemsAfter", CARGO_MANAGER_CLASS, "SellItems", nil, on_sell_items_after, h_after, },
        {
            "GetSellableItems",
            CARGO_MANAGER_CLASS,
            "GetSellableItems",
            { CHARACTER_CLASS, },
            on_get_sellable_items_after,
            h_after,
        },
        {
            "GetSellableItemsFromSub",
            CARGO_MANAGER_CLASS,
            "GetSellableItemsFromSub",
            {},
            on_get_sellable_items_from_sub_after,
            h_after,
        },
        { "RefreshStoreSellList", STORE_CLASS, "RefreshStoreSellList", {}, on_refresh_sell_list_after, h_after, },
        {
            "RefreshStoreSellFromSubList",
            STORE_CLASS,
            "RefreshStoreSellFromSubList",
            {},
            on_refresh_sell_sub_list_after,
            h_after,
        },
        { "UpdateOwnedItems", STORE_CLASS, "UpdateOwnedItems", {}, on_update_owned_items_after, h_after, },
        {
            "SetOwnedText",
            STORE_CLASS,
            "SetOwnedText",
            { "Barotrauma.GUIComponent", "Barotrauma.GUITextBlock", },
            on_set_owned_text_after,
            h_after,
        },
        { "RefreshShoppingCrateList", STORE_CLASS, "RefreshShoppingCrateList", nil, on_refresh_crate_list_after, h_after, },
    }
    for _, spec in ipairs(patch_specs) do
        ok, merr = add_patch(spec[1], spec[2], spec[3], spec[4], spec[5], spec[6])
        if not ok then return fail(merr) end
    end

    active = true
    return true, nil
end

return M
