-- Offline unit and integration tests for Sell by Quality.
-- Run from the repo root:
--   lua tests/run_tests.lua
--   pwsh -NoProfile -File tools/run_moonsharp.ps1
-- CLR collections are stubbed as function iterators (not Lua tables), matching MoonSharp's
-- EnumerableWrapper for IEnumerable properties/returns.

local script_dir = (arg and arg[0] or ""):match("^(.*)[/\\][^/\\]*$") or "."
local mod_dir = script_dir .. "/../SellByQuality"
local init_path = mod_dir .. "/Lua/Autorun/init.lua"
local core_path = mod_dir .. "/Lua/core.lua"

local real_print = print
local passed, failed = 0, 0
local current = "?"

local function check(name, condition, detail)
    if condition then
        passed = passed + 1
    else
        failed = failed + 1
        real_print("FAIL [" .. current .. "] " .. name .. (detail and (": " .. detail) or ""))
    end
end

local function eq(name, got, want)
    check(name, got == want, "got " .. tostring(got) .. ", want " .. tostring(want))
end

local function run_test(name, fn)
    current = name
    local ok, err = pcall(fn)
    if not ok then
        failed = failed + 1
        real_print("ERROR [" .. current .. "] " .. tostring(err))
    end
end

-- Function-iterator helper mimicking MoonSharp's EnumerableWrapper (one-shot iterator).
local function make_iter(list)
    local snapshot = {}
    for i = 1, #list do snapshot[i] = list[i] end
    local i = 0
    return function()
        i = i + 1
        return snapshot[i]
    end
end

local function make_dict_iter(tbl)
    local entries = {}
    for k, v in pairs(tbl) do
        entries[#entries + 1] = { Key = k, Value = v, }
    end
    local i = 0
    return function()
        i = i + 1
        return entries[i]
    end
end

local function iter_any(coll)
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

-- =================================================================================================
-- Part 1: Pure core.lua unit tests
-- =================================================================================================

local core = dofile(core_path)

run_test("core: quality label parsing (B2)", function()
    -- Literal, not byte escapes: on MoonSharp this is one character, as in the game's own strings.
    local d = "‖"
    local p0 = core.parse_quality_label("[itemname] (Normal quality)", 0)
    eq("q0 plain", p0.plain, "Normal quality")
    eq("q0 rich", p0.rich, "Normal quality")

    local raw_q1 = "[itemname] (" .. d .. "color:100,200,100" .. d .. "Good quality" .. d .. "color:end" .. d .. ")"
    local p1 = core.parse_quality_label(raw_q1, 1)
    eq("q1 plain", p1.plain, "Good quality")
    eq("q1 rich keeps color", p1.rich, d .. "color:100,200,100" .. d .. "Good quality" .. d .. "color:end" .. d)

    local p2 = core.parse_quality_label("[itemname] " .. d .. "color:50,150,255" .. d .. "(Excellent quality)" .. d .. "color:end" .. d, 2)
    eq("q2 plain", p2.plain, "Excellent quality")
    eq("q2 rich unwraps inside color", p2.rich, d .. "color:50,150,255" .. d .. "Excellent quality" .. d .. "color:end" .. d)

    local p3 = core.parse_quality_label("[itemname] " .. d .. "color:255,180,50" .. d .. "(Masterwork)" .. d .. "end" .. d, 3)
    eq("q3 plain", p3.plain, "Masterwork")
    eq("q3 rich", p3.rich, d .. "color:255,180,50" .. d .. "Masterwork" .. d .. "end" .. d)

    -- The shipped format: a named colour tag around the parentheses, closed by "end"
    local shipped = "[itemname] " .. d .. "color:gui.itemqualitycolornormal" .. d .. "(Normal quality)" .. d .. "end" .. d
    local ps = core.parse_quality_label(shipped, 0)
    eq("shipped format plain", ps.plain, "Normal quality")
    eq("shipped format rich", ps.rich, d .. "color:gui.itemqualitycolornormal" .. d .. "Normal quality" .. d .. "end" .. d)

    -- Non-English full-width parentheses
    local p_jp = core.parse_quality_label("（良品）[itemname]", 1)
    eq("non-english plain", p_jp.plain, "良品")

    -- Empty fallback
    local p_empty = core.parse_quality_label("", 2)
    eq("empty fallback", p_empty.plain, "Q2")

    -- Shortening shared trailing word without hard-coding English
    local short = core.shorten_quality_labels({
        [0] = "Normal quality",
        [1] = "Good quality",
        [2] = "Excellent quality",
        [3] = "Masterwork",
    })
    eq("short 0", short[0], "Normal")
    eq("short 1", short[1], "Good")
    eq("short 2", short[2], "Excellent")
    eq("short 3", short[3], "Masterwork")
end)

run_test("core: B4 reconciliation rules", function()
    local avail = { [0] = 2, [1] = 1, [3] = 2, }

    -- Crate 0 drops choice
    eq("crate 0 returns nil", core.reconcile_choice(avail, { [3] = 1, }, 0), nil)

    -- Increase from nil takes lowest free first
    local c1 = core.reconcile_choice(avail, nil, 3)
    eq("inc q0", c1[0], 2)
    eq("inc q1", c1[1], 1)
    eq("inc q3", c1[3], nil)

    -- Increase from manual Masterwork choice takes lowest free first
    local c2 = core.reconcile_choice(avail, { [3] = 1, }, 3)
    eq("inc with prev q0", c2[0], 2)
    eq("inc with prev q1", c2[1], nil)
    eq("inc with prev q3", c2[3], 1)

    -- Decrease drops highest quality first
    local c3 = core.reconcile_choice(avail, { [0] = 1, [1] = 1, [3] = 2, }, 2)
    eq("dec q0 kept", c3[0], 1)
    eq("dec q1 kept", c3[1], 1)
    eq("dec q3 dropped", c3[3], nil)

    -- Items vanishing clamps chosen and fills from lowest free
    local vanished_avail = { [0] = 2, [3] = 1, }
    local c4 = core.reconcile_choice(vanished_avail, { [3] = 2, }, 2)
    eq("vanished q3 clamped", c4[3], 1)
    eq("vanished q0 filled", c4[0], 1)

    -- Crate > total available never exceeds available
    local c5 = core.reconcile_choice({ [0] = 1, [3] = 1, }, nil, 5)
    eq("clamped q0", c5[0], 1)
    eq("clamped q3", c5[3], 1)
end)

run_test("core: B4 state isolation per tab, store, item and pruning", function()
    local st = core.new_state()
    core.set_choice(st, "sell", "merchant_a", "divingknife", { [3] = 1, })
    core.set_choice(st, "sell_sub", "merchant_a", "divingknife", { [0] = 2, })
    core.set_choice(st, "sell", "merchant_b", "divingknife", { [1] = 1, })

    eq("tab sell store a", core.get_choice(st, "sell", "merchant_a", "divingknife")[3], 1)
    eq("tab sell_sub store a", core.get_choice(st, "sell_sub", "merchant_a", "divingknife")[0], 2)
    eq("tab sell store b", core.get_choice(st, "sell", "merchant_b", "divingknife")[1], 1)

    core.drop_choices_not_in_crate(st, "sell", "merchant_a", {})
    eq("pruned sell store a", core.get_choice(st, "sell", "merchant_a", "divingknife"), nil)
    eq("sell_sub store a intact", core.get_choice(st, "sell_sub", "merchant_a", "divingknife")[0], 2)
    eq("sell store b intact", core.get_choice(st, "sell", "merchant_b", "divingknife")[1], 1)

    core.reset_choices(st)
    eq("reset clears all", core.get_choice(st, "sell_sub", "merchant_a", "divingknife"), nil)
end)

run_test("core: B5 ordering lowest condition first, F2 no exclusion & F4 duplicate guard", function()
    local items = {
        { item = "k_n_100", id = 10, prefab_id = "divingknife", quality = 0, condition_pct = 100, condition = 100, },
        { item = "k_n_92", id = 11, prefab_id = "divingknife", quality = 0, condition_pct = 92, condition = 92, },
        { item = "k_m_99", id = 20, prefab_id = "divingknife", quality = 3, condition_pct = 99, condition = 99, },
        { item = "k_m_93", id = 21, prefab_id = "divingknife", quality = 3, condition_pct = 93, condition = 93, },
        { item = "k_m_93_dup", id = 21, prefab_id = "divingknife", quality = 3, condition_pct = 91, condition = 91, }, -- duplicate ID (F4)
        -- Non-quality item (single quality = 0): still sells lowest condition first
        { item = "b_100", id = 30, prefab_id = "bandage", quality = 0, condition_pct = 100, condition = 100, },
        { item = "b_91", id = 31, prefab_id = "bandage", quality = 0, condition_pct = 91, condition = 91, },
        { item = "b_96", id = 32, prefab_id = "bandage", quality = 0, condition_pct = 96, condition = 96, },
        -- Unsold prefab item (must remain in reordered list, F2)
        { item = "other_item", id = 0, prefab_id = "wrench", quality = 0, condition_pct = 100, condition = 100, },
    }
    local targets = { divingknife = 2, bandage = 2, }
    local choices = { divingknife = { [0] = 1, [3] = 1, }, }

    local ordered, chosen = core.order_items_for_sale(items, targets, choices)
    eq("chosen knives count", #chosen.divingknife, 2)
    eq("chosen knife 1 lowest cond normal", chosen.divingknife[1].id, 11)
    eq("chosen knife 2 lowest cond masterwork", chosen.divingknife[2].id, 21)

    eq("chosen bandages count", #chosen.bandage, 2)
    eq("chosen bandage 1 lowest cond", chosen.bandage[1].id, 31)
    eq("chosen bandage 2 second lowest cond", chosen.bandage[2].id, 32)

    -- Duplicate ID 21 must NOT appear twice in reordered (F4), while id=0 other_item stays (F2)
    eq("reordered count excludes only duplicate ID", #ordered, 8)
    local saw_dup, saw_other = false, false
    for _, v in ipairs(ordered) do
        if v == "k_m_93_dup" then saw_dup = true end
        if v == "other_item" then saw_other = true end
    end
    eq("duplicate ID omitted from reordered (F4)", saw_dup, false)
    eq("id=0 other item kept in reordered (F2)", saw_other, true)
end)

run_test("core: F3 recently_sold recording, 10s expiry, filtering & reset", function()
    local st = core.new_state()
    eq("default TTL is 10s", core.RECENT_SOLD_TTL, 10)
    core.record_recently_sold(st, { 0, 501, 502, }, 100)
    local active_at_105 = core.get_active_recently_sold(st, 105)
    eq("id 0 never recorded", active_at_105[0], nil)
    eq("501 active at +5s", active_at_105[501], 100)
    eq("502 active at +5s", active_at_105[502], 100)

    local recs = {
        { item = "a", id = 501, },
        { item = "b", id = 503, },
        { item = "c", id = 502, },
    }
    local filtered = core.filter_recently_sold(recs, active_at_105)
    eq("only 503 remains within 10s", #filtered, 1)
    eq("remaining item is 503", filtered[1].id, 503)

    -- Boundary: at +9.99s still active; at +10s expired
    local active_at_109 = core.get_active_recently_sold(st, 109.99)
    eq("501 still active at +9.99s", active_at_109[501], 100)
    local active_at_110 = core.get_active_recently_sold(st, 110)
    eq("501 expired at +10s", active_at_110[501], nil)
    eq("502 expired at +10s", active_at_110[502], nil)

    core.record_recently_sold(st, { 600, }, 200)
    core.reset_recently_sold(st)
    eq("reset clears recently_sold", next(st.recently_sold), nil)
end)

run_test("core: F4/S2 MP SellSub assignment safety, duplicate guard and fallback", function()
    local si1 = { tag = "si1", }
    local si2 = { tag = "si2", }
    local si3 = { tag = "si3", }
    local si_preset = { tag = "si_preset", }
    local se1 = { tag = "se1", }
    local se2 = { tag = "se2", }
    local se3 = { tag = "se3", }

    local new_si = {
        { ref = si_preset, prefab_id = "divingknife", id = 54, origin_is_sub = true, removed = false, },
        { ref = si1, prefab_id = "divingknife", id = 0, origin_is_sub = true, removed = false, },
        { ref = si2, prefab_id = "divingknife", id = 0, origin_is_sub = true, removed = false, },
        { ref = si3, prefab_id = "divingknife", id = 0, origin_is_sub = true, removed = false, },
    }
    local new_se = {
        { ref = se1, prefab_id = "divingknife", has_item = false, },
        { ref = se2, prefab_id = "divingknife", has_item = false, },
        { ref = se3, prefab_id = "divingknife", has_item = false, },
    }
    local cands = {
        divingknife = {
            { item = "obj_50", id = 50, removed = false, }, -- in already_used_ids
            { item = "obj_54", id = 54, removed = false, }, -- already on si_preset in same sale (F4)
            { item = "obj_51", id = 51, removed = false, },
            { item = "obj_51_dup", id = 51, removed = false, }, -- duplicate ID (F4)
            { item = "obj_52_rem", id = 52, removed = true, }, -- removed
            { item = "obj_53", id = 53, removed = false, },
        },
    }
    local already_used = { [50] = true, }

    local assigned = core.assign_mp_sub_sold_entries(new_si, new_se, cands, already_used)
    eq("only 2 valid items assigned, 3rd left 0", #assigned, 2)
    eq("assign 1 id", assigned[1].id, 51)
    eq("assign 1 si", assigned[1].sold_item, si1)
    eq("assign 1 se", assigned[1].sold_entity, se1)
    eq("assign 2 id", assigned[2].id, 53)
    eq("assign 2 si", assigned[2].sold_item, si2)
    eq("assign 2 se", assigned[2].sold_entity, se2)
end)

run_test("core: B6 owned text formatting and shortening", function()
    local short = { [0] = "Normal", [1] = "Good", [2] = "Excellent", [3] = "Masterwork", }

    -- All Normal -> nil (leave vanilla untouched)
    eq("all normal returns nil", core.format_owned_split("Owned: 5", 5, {}, short, nil), nil)

    -- 7 total (5 Normal, 2 Masterwork)
    local r1 = core.format_owned_split("Owned: 7", 7, { [3] = 2, }, short, nil)
    eq("split display", r1.display, "Owned: 7 (5 Normal, 2 Masterwork)")
    eq("split fits", r1.fits, true)

    -- A narrow row leaves Normal out (the total implies it) and never uses quality codes
    local r2 = core.format_owned_split("Owned: 7", 7, { [3] = 2, }, short, function(s) return #s <= 27 end)
    eq("compact display", r2.display, "Owned: 7 (2 Masterwork)")
    eq("compact breakdown kept", r2.breakdown, "5 Normal, 2 Masterwork")
    eq("compact fits", r2.fits, true)

    -- Extremely narrow width signals fits = false
    local r3 = core.format_owned_split("Owned: 7", 7, { [3] = 2, }, short, function(s) return #s <= 12 end)
    eq("very narrow fits false", r3.fits, false)
    eq("very narrow breakdown kept", r3.breakdown, "5 Normal, 2 Masterwork")

    -- Normal derived from vanilla_total - sum_high even when vanilla_total includes undelivered items
    local r4 = core.format_owned_split("Owned: 6/7", 7, { [1] = 1, [3] = 2, }, short, nil)
    eq("non-empty base preserved", r4.display, "Owned: 6/7 (4 Normal, 1 Good, 2 Masterwork)")

    -- All copies above Normal (0 Normal omitted)
    local r5 = core.format_owned_split("Owned: 2", 2, { [3] = 2, }, short, nil)
    eq("zero normal omitted", r5.display, "Owned: 2 (2 Masterwork)")
end)

-- =================================================================================================
-- Part 2: Integration tests loading the real SellByQuality/Lua/Autorun/init.lua against stubs
-- =================================================================================================

local function new_env(opts)
    opts = opts or {}
    local env = {
        logs = {},
        patches = {}, -- key = class.."."..method.."."..hookType -> { [id] = cb }
        hooks = {}, -- eventName -> { [name] = fn }
        registered_types = {},
        exposed_members = {},
        sent_campaign_states = {},
        removed_queue = {},
        fail_patch = opts.fail_patch, -- method name to fail Hook.Patch on
        missing_member = opts.missing_member, -- "Class.Member" to report missing
        is_mp = opts.multiplayer == true,
        is_server = opts.server == true,
        next_id = 100,
        now = opts.start_time or 100,
        y_scale = opts.y_scale or 1.0,
        vanilla_row_height = opts.vanilla_row_height,
    }

    local StoreTab = { Buy = 0, Sell = 1, SellSub = 2, }
    local SellOrigin = { Character = 0, Submarine = 1, }
    local SellStatus = { Confirmed = 0, Unconfirmed = 1, Local = 2, }
    env.StoreTab = StoreTab
    env.SellOrigin = SellOrigin
    env.SellStatus = SellStatus

    -- Type metadata for HasMember / IsTargetType
    local type_members = {
        ["Barotrauma.Store"] = {
            storeSellList = true,
            storeSellFromSubList = true,
            storeRequestedGoodGroup = true,
            storeRequestedSubGoodGroup = true,
            shoppingCrateSellList = true,
            shoppingCrateSellFromSubList = true,
            campaignUI = true,
            ActiveStore = true,
            CargoManager = true,
            OwnedItems = true,
            HasSellInventoryPermissions = true,
            HasSellSubPermissions = true,
            ModifySellQuantity = true,
            ModifySellFromSubQuantity = true,
        },
        ["Barotrauma.Store+StoreTab"] = {},
        ["Barotrauma.Store+ItemQuantity"] = { Total = true, NonEmpty = true, },
        ["Barotrauma.CargoManager"] = {
            GetSellableItems = true,
            GetSellableItemsFromSub = true,
            GetSellCrateItems = true,
            GetSellCrateItem = true,
            GetSubCrateItems = true,
            GetSubCrateItem = true,
            GetSoldItems = true,
            SoldItems = true,
            SoldEntities = true,
        },
        ["Barotrauma.CargoManager+SoldEntity"] = {
            Item = true,
            ItemPrefab = true,
            Status = true,
            SetItem = true,
        },
        ["Barotrauma.CargoManager+SoldEntity+SellStatus"] = {},
        ["Barotrauma.SoldItem"] = {
            ID = true,
            ItemPrefab = true,
            Origin = true,
            Removed = true,
            SetItemId = true,
        },
        ["Barotrauma.SoldItem+SellOrigin"] = {},
        ["Barotrauma.PurchasedItem"] = {
            ItemPrefab = true,
            ItemPrefabIdentifier = true,
            Quantity = true,
        },
        ["Barotrauma.Location+StoreInfo"] = { Identifier = true, Balance = true, },
        ["Barotrauma.CampaignUI"] = { Campaign = true, },
        ["Barotrauma.CampaignMode"] = { CrewManager = true, },
        ["Barotrauma.CrewManager"] = { GetCharacters = true, },
    }

    -- Set globals
    CLIENT = not env.is_server
    SERVER = env.is_server
    Game = {
        IsSingleplayer = not env.is_mp,
        IsMultiplayer = env.is_mp,
        GameSession = nil,
    }
    _G["Timer"] = {
        GetTime = function()
            return env.now
        end,
    }

    print = function(msg)
        env.logs[#env.logs + 1] = tostring(msg)
    end

    Hook = {
        HookMethodType = { Before = "Before", After = "After", },
        Add = function(event_name, hook_name, fn)
            env.hooks[event_name] = env.hooks[event_name] or {}
            env.hooks[event_name][hook_name] = fn
        end,
        Patch = function(a1, a2, a3, a4, a5, a6)
            local id, class_name, method, cb, hook_type
            if type(a5) == "function" then
                id, class_name, method, cb, hook_type = a1, a2, a3, a5, a6
            else
                id, class_name, method, cb, hook_type = a1, a2, a3, a4, a5
            end
            if env.fail_patch ~= nil and method == env.fail_patch then
                error("simulated patch failure on " .. class_name .. "." .. method)
            end
            local key = class_name .. "." .. method .. "." .. tostring(hook_type)
            env.patches[key] = env.patches[key] or {}
            env.patches[key][id] = cb
            return id
        end,
        RemovePatch = function(a1, a2, a3, a4, a5)
            local id, class_name, method, hook_type
            if a5 ~= nil then
                id, class_name, method, hook_type = a1, a2, a3, a5
            else
                id, class_name, method, hook_type = a1, a2, a3, a4
            end
            local key = class_name .. "." .. method .. "." .. tostring(hook_type)
            if env.patches[key] ~= nil then
                env.patches[key][id] = nil
                if next(env.patches[key]) == nil then
                    env.patches[key] = nil
                end
            end
            return true
        end,
    }

    function env.count_patches()
        local n = 0
        for _, bucket in pairs(env.patches) do
            for _ in pairs(bucket) do n = n + 1 end
        end
        return n
    end

    LuaUserData = {
        RegisterType = function(type_name)
            if type_members[type_name] == nil then
                error("unknown type " .. tostring(type_name))
            end
            env.registered_types[type_name] = true
            return { _type_name = type_name, }
        end,
        CreateEnumTable = function(type_name)
            if type_name == "Barotrauma.Store+StoreTab" then return StoreTab end
            if type_name == "Barotrauma.SoldItem+SellOrigin" then return SellOrigin end
            error("unknown enum " .. tostring(type_name))
        end,
        MakeFieldAccessible = function(desc, field)
            local key = desc._type_name .. "." .. field
            if env.missing_member == key or not type_members[desc._type_name][field] then
                error("field not found: " .. key)
            end
            env.exposed_members[key] = true
        end,
        MakePropertyAccessible = function(desc, prop)
            local key = desc._type_name .. "." .. prop
            if env.missing_member == key or not type_members[desc._type_name][prop] then
                error("property not found: " .. key)
            end
            env.exposed_members[key] = true
        end,
        MakeMethodAccessible = function(desc, method, _params)
            local key = desc._type_name .. "." .. method
            if env.missing_member == key or not type_members[desc._type_name][method] then
                error("method not found: " .. key)
            end
            env.exposed_members[key] = true
        end,
        HasMember = function(desc, member)
            local key = desc._type_name .. "." .. member
            if env.missing_member == key then return false end
            return type_members[desc._type_name][member] == true
        end,
        IsTargetType = function(obj, type_name)
            if type(obj) ~= "table" then return false end
            return obj._clr_type == type_name
        end,
    }

    -- TextManager / RichString / RawLString / ToolBox stubs
    RawLString = function(s)
        return { Value = tostring(s or ""), }
    end
    LocalizedString = { EmptyString = RawLString(""), }
    RichString = {
        Rich = function(loc)
            local raw = type(loc) == "table" and loc.Value or tostring(loc or "")
            return {
                NestedStr = { Value = raw, },
                SanitizedValue = core.strip_rich_tags(raw),
            }
        end,
        Plain = function(loc)
            local raw = type(loc) == "table" and loc.Value or tostring(loc or "")
            return {
                NestedStr = { Value = raw, },
                SanitizedValue = raw,
            }
        end,
    }

    -- The four labels exactly as the game's English text ships them.
    local function shipped_label(key, words)
        return "[itemname] ‖color:gui.itemqualitycolor" .. key .. "‖(" .. words .. ")‖end‖"
    end
    local localized_table = {
        ["itemname.quality0"] = shipped_label("normal", "Normal quality"),
        ["itemname.quality1"] = shipped_label("good", "Good quality"),
        ["itemname.quality2"] = shipped_label("excellent", "Excellent quality"),
        ["itemname.quality3"] = shipped_label("masterwork", "Masterwork quality"),
    }
    TextManager = {
        Get = function(tag)
            return RawLString(localized_table[tag] or tag)
        end,
        GetWithVariable = function(tag, var, val)
            local base = localized_table[tag] or tag
            local rep = type(val) == "table" and val.Value or tostring(val or "")
            return RawLString((base:gsub(var:gsub("([%%%[%]%(%)%.%+%-%*%?%^%$])", "%%%1"), rep)))
        end,
    }
    ToolBox = {
        LimitString = function(loc, _font, max_w)
            local s = type(loc) == "table" and loc.Value or tostring(loc or "")
            local max_chars = math.max(1, math.floor(max_w / 8))
            if #s <= max_chars then return RawLString(s) end
            return RawLString(s:sub(1, math.max(1, max_chars - 3)) .. "...")
        end,
    }

    -- Basic math & GUI stubs
    Point = function(x, y) return { X = x, Y = y, } end
    Vector2 = function(x, y) return { X = x, Y = y, } end
    Color = { White = { R = 255, G = 255, B = 255, A = 255, }, }

    local stub_font = {
        MeasureString = function(loc)
            local s = type(loc) == "table" and loc.Value or tostring(loc or "")
            return { X = #s * 8, Y = 16, }
        end,
    }

    local function new_gui_component(clr_type, rect_t)
        local comp = {
            _clr_type = clr_type,
            _children = {},
            RectTransform = rect_t,
            Rect = { Width = rect_t.NonScaledSize.X, Height = rect_t.NonScaledSize.Y, },
            Padding = { X = 0, Y = 0, Z = 0, W = 0, },
            CanBeFocused = true,
            Visible = true,
            Enabled = true,
            UserData = nil,
            Parent = rect_t.Parent and rect_t.Parent.GUIComponent or nil,
        }
        rect_t.GUIComponent = comp
        if comp.Parent ~= nil then
            local p = comp.Parent
            p._children[#p._children + 1] = comp
        end
        function comp.FindChild(ud, recursive)
            for _, c in ipairs(comp._children) do
                if c.UserData == ud then return c end
                if recursive then
                    local found = c.FindChild(ud, true)
                    if found ~= nil then return found end
                end
            end
            return nil
        end
        function comp.RemoveChild(child)
            for i = #comp._children, 1, -1 do
                if comp._children[i] == child then
                    table.remove(comp._children, i)
                    child.Parent = nil
                    return
                end
            end
        end
        function comp.Recalculate() end
        return setmetatable(comp, {
            __index = function(t, key)
                if key == "Children" then
                    return make_iter(t._children)
                end
                return rawget(t, key)
            end,
        })
    end

    local function new_rect_transform(size, parent_rt, anchor)
        local w, h = 100, 24
        if size ~= nil and size.X ~= nil then
            if parent_rt ~= nil and size.X <= 1.0 and size.Y <= 1.0 then
                w = math.floor(parent_rt.NonScaledSize.X * size.X)
                h = math.floor(parent_rt.NonScaledSize.Y * size.Y)
            else
                w = size.X
                h = size.Y
            end
        end
        local rt = {
            NonScaledSize = { X = w, Y = h, },
            Parent = parent_rt,
            Anchor = anchor or "TopLeft",
            AbsoluteOffset = { X = 0, Y = 0, },
            IsFixedSize = false,
            GUIComponent = nil,
            resize_calls = 0,
        }
        function rt.Resize(pt, _resize_children)
            rt.resize_calls = rt.resize_calls + 1
            rt.NonScaledSize = { X = pt.X, Y = pt.Y, }
            if rt.GUIComponent ~= nil then
                rt.GUIComponent.Rect = { Width = pt.X, Height = pt.Y, }
            end
        end
        function rt.SetPosition(a)
            rt.Anchor = a
        end
        return rt
    end

    GUI = {
        yScale = env.y_scale,
        Style = { SmallFont = stub_font, Font = stub_font, },
        Anchor = { TopCenter = "TopCenter", Center = "Center", TopLeft = "TopLeft", CenterLeft = "CenterLeft", },
        Alignment = { Center = "Center", CenterLeft = "CenterLeft", CenterRight = "CenterRight", Left = "Left", },
        SoundType = { Cart = "Cart", },
        RectTransform = function(size, parent_rt, anchor)
            return new_rect_transform(size, parent_rt, anchor)
        end,
        LayoutGroup = function(rt, is_horiz, child_anchor)
            local lg = new_gui_component("Barotrauma.GUILayoutGroup", rt)
            lg.IsHorizontal = is_horiz == true
            lg.ChildAnchor = child_anchor
            return lg
        end,
        TextBlock = function(rt, text, _tc, font, align)
            local tb = new_gui_component("Barotrauma.GUITextBlock", rt)
            tb.Text = text
            tb.Font = font or stub_font
            tb.TextScale = 0.85
            tb.TextAlignment = align
            return tb
        end,
        Button = function(rt, text, align, style)
            local btn = new_gui_component("Barotrauma.GUIButton", rt)
            btn.Text = text
            btn.TextAlignment = align
            btn.Style = style
            btn.OnClicked = nil
            return btn
        end,
    }

    -- Patch runner helper mirroring LuaPatcherService (with DynValue.IsVoid check!)
    function env.call_patched(class_name, method, instance, param_dict, orig_fn)
        local before_key = class_name .. "." .. method .. ".Before"
        local after_key = class_name .. "." .. method .. ".After"
        local ptable = setmetatable({
            PreventExecution = false,
            OriginalReturnValue = nil,
        }, {
            __index = function(_, k) return param_dict[k] end,
            __newindex = function(t, k, v)
                if k == "PreventExecution" or k == "OriginalReturnValue" then
                    rawset(t, k, v)
                else
                    param_dict[k] = v
                end
            end,
        })
        if env.patches[before_key] ~= nil then
            for _, cb in pairs(env.patches[before_key]) do
                cb(instance, ptable)
                if ptable.PreventExecution then return nil end
            end
        end
        local result = orig_fn()
        ptable.OriginalReturnValue = result
        if env.patches[after_key] ~= nil then
            for _, cb in pairs(env.patches[after_key]) do
                local packed = table.pack(cb(instance, ptable))
                if packed.n > 0 then
                    result = packed[1]
                end
            end
        end
        return result
    end

    -- Domain constructors: Prefab, Item, SoldItem, SoldEntity, PurchasedItem, CargoManager, Store
    function env.new_prefab(id, sell_price, allow_broken)
        local p = {
            _clr_type = "Barotrauma.ItemPrefab",
            Identifier = id,
            Name = id,
            CanBeSold = true,
            AllowSellingWhenBroken = allow_broken == true,
            _price = sell_price or 100,
        }
        function p.GetPriceInfo(_store_info)
            return { Price = p._price, }
        end
        return p
    end

    function env.new_item(prefab, opts_item)
        opts_item = opts_item or {}
        env.next_id = env.next_id + 1
        local cond = opts_item.condition or 100
        local it = {
            _clr_type = "Barotrauma.Item",
            ID = opts_item.id or env.next_id,
            Prefab = prefab,
            Quality = opts_item.quality or 0,
            ConditionPercentage = cond,
            Condition = cond,
            Removed = opts_item.removed == true,
            DisallowSelling = opts_item.disallow == true,
            IsPlayerTeamInteractable = opts_item.interactable ~= false,
            Container = nil,
            _owner = opts_item.owner,
            _components = opts_item.components or {},
        }
        function it.GetRootInventoryOwner() return it._owner end
        return setmetatable(it, {
            __index = function(t, key)
                if key == "Components" then return make_iter(t._components) end
                return rawget(t, key)
            end,
        })
    end

    function env.new_purchased_item(prefab, qty)
        return {
            _clr_type = "Barotrauma.PurchasedItem",
            ItemPrefab = prefab,
            ItemPrefabIdentifier = prefab.Identifier,
            Quantity = qty,
        }
    end

    function env.new_sold_item(prefab, id, removed, origin)
        local si = {
            _clr_type = "Barotrauma.SoldItem",
            ItemPrefab = prefab,
            ID = id,
            Removed = removed == true,
            Origin = origin,
            _set_id_errors = 0,
        }
        function si.SetItemId(new_id)
            if si.ID ~= 0 then
                si._set_id_errors = si._set_id_errors + 1
                error("SoldItem.ID already set")
            end
            si.ID = new_id
        end
        return si
    end

    function env.new_sold_entity(prefab, item, status)
        local se = {
            _clr_type = "Barotrauma.CargoManager+SoldEntity",
            Item = item,
            ItemPrefab = item and item.Prefab or prefab,
            Status = status,
            _set_item_errors = 0,
        }
        function se.SetItem(new_item)
            if se.Item ~= nil then
                se._set_item_errors = se._set_item_errors + 1
                error("SoldEntity.Item already set")
            end
            se.Item = new_item
        end
        return se
    end

    function env.new_store_info(id, balance, requested_prefabs)
        local info = {
            _clr_type = "Barotrauma.Location+StoreInfo",
            Identifier = id,
            Balance = balance or 10000,
            RequestedGoods = requested_prefabs or {},
        }
        function info.GetAdjustedItemSellPrice(prefab)
            return prefab._price
        end
        return info
    end

    function env.new_world(store_info, inv_items, sub_items, extra_owned)
        local controlled = {
            _clr_type = "Barotrauma.Character",
            Inventory = {
                FindAllItems = function(_pred, _rec)
                    return make_iter(inv_items)
                end,
            },
        }
        Character = { Controlled = controlled, }
        local sub_scan_counter = { count = 0, }
        Submarine = {
            MainSub = {
                GetItems = function(_connected)
                    sub_scan_counter.count = sub_scan_counter.count + 1
                    return make_iter(sub_items)
                end,
            },
        }
        local crew_manager = {
            _clr_type = "Barotrauma.CrewManager",
            GetCharacters = function()
                return make_iter({ controlled, })
            end,
        }
        local campaign = {
            _clr_type = "Barotrauma.CampaignMode",
            CrewManager = crew_manager,
            BankBalance = 0,
        }
        Game.GameSession = { CrewManager = crew_manager, }

        local cm_raw = {
            _clr_type = "Barotrauma.CargoManager",
            _sell_crate = {}, -- store_id -> array of PurchasedItem
            _sub_crate = {}, -- store_id -> array of PurchasedItem
            _sold_items = {}, -- store_id -> array of SoldItem
            _sold_entities = {}, -- array of SoldEntity
            _reject_crate_add = false,
            _stores = { [store_info.Identifier] = store_info, },
        }

        local function get_list_in(dict, key)
            local sid = type(key) == "table" and key.Identifier or tostring(key)
            dict[sid] = dict[sid] or {}
            return dict[sid]
        end

        local function is_item_sellable(item, confirmed_entities, undetermined)
            if item.Removed or not item.Prefab.CanBeSold or item.DisallowSelling then return false end
            if not item.Prefab.AllowSellingWhenBroken and item.ConditionPercentage < 90 then return false end
            for _, se in ipairs(confirmed_entities) do
                if se.Item == item then return false end
            end
            local u = undetermined and undetermined[item.Prefab.Identifier] or 0
            if u > 0 then
                undetermined[item.Prefab.Identifier] = u - 1
                return false
            end
            return true
        end

        local function get_confirmed_entities()
            local out = {}
            for _, se in ipairs(cm_raw._sold_entities) do
                if se.Status ~= SellStatus.Unconfirmed then
                    out[#out + 1] = se
                end
            end
            return out
        end

        local cm = setmetatable({}, {
            __index = function(_, key)
                if key == "SoldItems" then
                    local by_store = {}
                    for sid, list in pairs(cm_raw._sold_items) do
                        by_store[sid] = make_iter(list)
                    end
                    return make_dict_iter(by_store)
                elseif key == "SoldEntities" then
                    return make_iter(cm_raw._sold_entities)
                end
                return cm_raw[key]
            end,
        })

        function cm_raw.GetSellableItems(ch)
            return env.call_patched("Barotrauma.CargoManager", "GetSellableItems", cm, { character = ch, }, function()
                local confirmed = get_confirmed_entities()
                local out = {}
                for _, it in ipairs(inv_items) do
                    if is_item_sellable(it, confirmed, nil) then
                        out[#out + 1] = it
                    end
                end
                return make_iter(out)
            end)
        end

        function cm_raw.GetSellableItemsFromSub()
            return env.call_patched("Barotrauma.CargoManager", "GetSellableItemsFromSub", cm, {}, function()
                local confirmed = get_confirmed_entities()
                local undetermined = {}
                for _, se in ipairs(cm_raw._sold_entities) do
                    if se.Item == nil then
                        local pid = se.ItemPrefab.Identifier
                        undetermined[pid] = (undetermined[pid] or 0) + 1
                    end
                end
                local out = {}
                for _, it in ipairs(sub_items) do
                    if is_item_sellable(it, confirmed, undetermined) then
                        out[#out + 1] = it
                    end
                end
                return make_iter(out)
            end)
        end

        function cm_raw.GetSellCrateItems(store_or_id)
            return make_iter(get_list_in(cm_raw._sell_crate, store_or_id))
        end

        function cm_raw.GetSellCrateItem(store_or_id, prefab)
            for _, pi in ipairs(get_list_in(cm_raw._sell_crate, store_or_id)) do
                if pi.ItemPrefab == prefab then return pi end
            end
            return nil
        end

        function cm_raw.GetSubCrateItems(store_or_id)
            return make_iter(get_list_in(cm_raw._sub_crate, store_or_id))
        end

        function cm_raw.GetSubCrateItem(store_or_id, prefab)
            for _, pi in ipairs(get_list_in(cm_raw._sub_crate, store_or_id)) do
                if pi.ItemPrefab == prefab then return pi end
            end
            return nil
        end

        function cm_raw.GetSoldItems(store_or_id, _create)
            return make_iter(get_list_in(cm_raw._sold_items, store_or_id))
        end

        local function modify_crate(crate_dict, sid, prefab, delta)
            if delta > 0 and cm_raw._reject_crate_add then return end
            local list = get_list_in(crate_dict, sid)
            for i, pi in ipairs(list) do
                if pi.ItemPrefab == prefab then
                    pi.Quantity = pi.Quantity + delta
                    if pi.Quantity < 1 then table.remove(list, i) end
                    return
                end
            end
            if delta > 0 then
                list[#list + 1] = env.new_purchased_item(prefab, delta)
            end
        end

        -- Vanilla CargoManager.SellItems mirror (CargoManager.cs:274-361)
        function cm_raw.SellItems(sid, items_to_sell_list, selling_mode)
            local params = {
                storeIdentifier = sid,
                itemsToSell = make_iter(items_to_sell_list),
                sellingMode = selling_mode,
            }
            return env.call_patched("Barotrauma.CargoManager", "SellItems", cm, params, function()
                local raw_source = (selling_mode == StoreTab.Sell)
                    and cm_raw.GetSellableItems(Character.Controlled)
                    or cm_raw.GetSellableItemsFromSub()
                local source = {}
                if type(raw_source) == "table" then
                    for i = 1, #raw_source do source[i] = raw_source[i] end
                else
                    for it in raw_source do source[#source + 1] = it end
                end

                local is_sp = not env.is_mp
                local store_obj = cm_raw._stores[sid]
                local sold_list = get_list_in(cm_raw._sold_items, sid)

                for _, pi in ipairs(items_to_sell_list) do
                    local total_price = pi.Quantity * store_obj.GetAdjustedItemSellPrice(pi.ItemPrefab)
                    if store_obj.Balance >= total_price then
                        local matching = {}
                        for _, it in ipairs(source) do
                            if it.Prefab.Identifier == pi.ItemPrefabIdentifier then
                                matching[#matching + 1] = it
                            end
                        end
                        local num2 = math.min(pi.Quantity, #matching)
                        local origin = (selling_mode ~= StoreTab.Sell) and SellOrigin.Submarine or SellOrigin.Character
                        if origin == SellOrigin.Character or is_sp then
                            for j = 1, num2 do
                                local it = matching[j]
                                sold_list[#sold_list + 1] = env.new_sold_item(it.Prefab, it.ID, is_sp, origin)
                                local status = is_sp and SellStatus.Confirmed or SellStatus.Local
                                cm_raw._sold_entities[#cm_raw._sold_entities + 1] = env.new_sold_entity(it.Prefab, it, status)
                                if is_sp then
                                    it.Removed = true
                                    env.removed_queue[#env.removed_queue + 1] = it
                                end
                            end
                        else
                            for _ = 1, num2 do
                                sold_list[#sold_list + 1] = env.new_sold_item(pi.ItemPrefab, 0, false, origin)
                                local se = env.new_sold_entity(pi.ItemPrefab, nil, SellStatus.Local)
                                cm_raw._sold_entities[#cm_raw._sold_entities + 1] = se
                            end
                        end
                        store_obj.Balance = store_obj.Balance - total_price
                        if is_sp then
                            campaign.BankBalance = campaign.BankBalance + total_price
                        end
                        local crate_dict = (selling_mode == StoreTab.Sell) and cm_raw._sell_crate or cm_raw._sub_crate
                        modify_crate(crate_dict, sid, pi.ItemPrefab, -pi.Quantity)
                    end
                end
            end)
        end

        -- Vanilla CargoManager.SetSoldItems mirror (CargoManager.cs:193-250)
        function cm_raw.SetSoldItems(server_sold_by_store)
            cm_raw._sold_items = {}
            for sid, list in pairs(server_sold_by_store) do
                local copy = {}
                for i = 1, #list do copy[i] = list[i] end
                cm_raw._sold_items[sid] = copy
            end
            local function match(si, se, match_id)
                if si.ItemPrefab ~= se.ItemPrefab then return false end
                if match_id and (se.Item == nil or si.ID ~= se.Item.ID) then return false end
                return true
            end
            for _, se in ipairs(cm_raw._sold_entities) do
                if se.Status ~= SellStatus.Confirmed then
                    local found = false
                    for _, list in pairs(cm_raw._sold_items) do
                        for _, si in ipairs(list) do
                            if match(si, se, true) then found = true break end
                        end
                        if found then break end
                    end
                    se.Status = found and SellStatus.Confirmed or SellStatus.Unconfirmed
                end
            end
            for _, list in pairs(cm_raw._sold_items) do
                for _, si in ipairs(list) do
                    if si.Origin == SellOrigin.Submarine then
                        for _, se in ipairs(cm_raw._sold_entities) do
                            if se.Item == nil and match(si, se, false) then
                                for _, it in ipairs(sub_items) do
                                    if it.ID == si.ID then
                                        se.SetItem(it)
                                        se.Status = SellStatus.Confirmed
                                        break
                                    end
                                end
                                break
                            end
                        end
                    end
                end
            end
        end

        -- Build Store stub with GUIListBoxes and DealsGroups
        local function make_list_box()
            local lb_rt = GUI.RectTransform(Point(460, 500), nil)
            local lb = new_gui_component("Barotrauma.GUIListBox", lb_rt)
            local content_rt = GUI.RectTransform(Point(460, 500), lb_rt)
            lb.Content = new_gui_component("Barotrauma.GUIFrame", content_rt)
            lb.BarScroll = 0.25
            lb.recalc_calls = 0
            lb.scroll_updates = 0
            function lb.RecalculateChildren() lb.recalc_calls = lb.recalc_calls + 1 end
            function lb.UpdateScrollBarSize() lb.scroll_updates = lb.scroll_updates + 1 end
            return lb
        end

        local row_h = env.vanilla_row_height or math.floor(env.y_scale * 80)

        local function make_deals_group(parent_list)
            local deals_init_h = row_h + 3
            local parent_frame = new_gui_component(
                "Barotrauma.GUIFrame",
                GUI.RectTransform(Point(460, deals_init_h), parent_list.Content.RectTransform)
            )
            parent_frame.UserData = "deals"
            local lg = GUI.LayoutGroup(GUI.RectTransform(Point(460, deals_init_h), parent_frame.RectTransform), false)
            local hdr = GUI.LayoutGroup(GUI.RectTransform(Point(437, row_h), lg.RectTransform), true)
            hdr.UserData = "header"
            local div = new_gui_component("Barotrauma.GUIFrame", GUI.RectTransform(Point(460, 3), lg.RectTransform))
            div.UserData = "divider"
            return lg
        end

        local buy_list = make_list_box()
        local sell_list = make_list_box()
        local sell_sub_list = make_list_box()
        local crate_buy_list = make_list_box()
        local crate_sell_list = make_list_box()
        local crate_sub_list = make_list_box()
        local req_group = make_deals_group(sell_list)
        local req_sub_group = make_deals_group(sell_sub_list)

        local store_raw = {
            _clr_type = "Barotrauma.Store",
            storeBuyList = buy_list,
            storeSellList = sell_list,
            storeSellFromSubList = sell_sub_list,
            storeRequestedGoodGroup = req_group,
            storeRequestedSubGoodGroup = req_sub_group,
            shoppingCrateBuyList = crate_buy_list,
            shoppingCrateSellList = crate_sell_list,
            shoppingCrateSellFromSubList = crate_sub_list,
            campaignUI = { _clr_type = "Barotrauma.CampaignUI", Campaign = campaign, },
            ActiveStore = store_info,
            CargoManager = cm,
            HasSellInventoryPermissions = true,
            HasSellSubPermissions = true,
            _owned_items = {},
            _owned_label_width = 260,
        }

        local store = setmetatable({}, {
            __index = function(_, key)
                if key == "OwnedItems" then
                    return make_dict_iter(store_raw._owned_items)
                end
                return store_raw[key]
            end,
            __newindex = function(_, key, val)
                store_raw[key] = val
            end,
        })

        local function create_row(parent_comp, pi)
            local frame = new_gui_component("Barotrauma.GUIFrame", GUI.RectTransform(Point(460, row_h), parent_comp.RectTransform))
            frame.UserData = pi
            local top_lg = GUI.LayoutGroup(GUI.RectTransform(Point(437, row_h), frame.RectTransform, GUI.Anchor.Center), true)
            local owned_tb = GUI.TextBlock(
                GUI.RectTransform(Point(store_raw._owned_label_width, 24), top_lg.RectTransform),
                RichString.Plain(RawLString("")),
                nil,
                stub_font,
                GUI.Alignment.Left
            )
            owned_tb.UserData = "owned"
            return frame, owned_tb
        end

        function store_raw.SetOwnedText(frame, owned_label)
            local params = { itemComponent = frame, ownedLabel = owned_label, }
            env.call_patched("Barotrauma.Store", "SetOwnedText", store, params, function()
                local label = owned_label or frame.FindChild("owned", true)
                local pi = frame.UserData
                local q = store_raw._owned_items[pi.ItemPrefab]
                local text = (q and q.Total > 0) and ("Owned: " .. tostring(q.Total)) or ""
                frame.ToolTip = RichString.Rich(RawLString(pi.ItemPrefab.Name .. "\n\n" .. text))
                if label ~= nil then
                    label.Text = RichString.Plain(RawLString(text))
                end
            end)
        end

        function store_raw.UpdateOwnedItems()
            env.call_patched("Barotrauma.Store", "UpdateOwnedItems", store, {}, function()
                store_raw._owned_items = {}
                local function add_one(prefab)
                    local cur = store_raw._owned_items[prefab]
                    if cur == nil then
                        cur = { Total = 0, NonEmpty = 0, }
                        store_raw._owned_items[prefab] = cur
                    end
                    cur.Total = cur.Total + 1
                    cur.NonEmpty = cur.NonEmpty + 1
                end
                for _, it in ipairs(sub_items) do
                    if not it.Removed and it.IsPlayerTeamInteractable and it._owner == nil then
                        add_one(it.Prefab)
                    end
                end
                for _, it in ipairs(inv_items) do
                    if not it.Removed then add_one(it.Prefab) end
                end
                for _, pair in ipairs(extra_owned or {}) do
                    for _ = 1, pair.qty do add_one(pair.prefab) end
                end
            end)
        end

        local function count_available(tab)
            local list = (tab == StoreTab.Sell) and cm_raw.GetSellableItems(Character.Controlled) or cm_raw.GetSellableItemsFromSub()
            local counts = {}
            local order = {}
            local by_id = {}
            for it in iter_any(list) do
                local pid = it.Prefab.Identifier
                if counts[pid] == nil then
                    counts[pid] = 0
                    order[#order + 1] = it.Prefab
                    by_id[pid] = it.Prefab
                end
                counts[pid] = counts[pid] + 1
            end
            return counts, order, by_id
        end

        local function is_requested(prefab)
            for _, p in ipairs(store_raw.ActiveStore.RequestedGoods) do
                if p == prefab then return true end
            end
            return false
        end

        function store_raw.ModifySellQuantity(pi, delta)
            if not store_raw.HasSellInventoryPermissions then return false end
            if delta > 0 then
                local counts = count_available(StoreTab.Sell)
                local cur = cm_raw.GetSellCrateItem(store_raw.ActiveStore, pi.ItemPrefab)
                local next_q = (cur and cur.Quantity or 0) + delta
                if next_q > (counts[pi.ItemPrefab.Identifier] or 0) then return false end
            end
            modify_crate(cm_raw._sell_crate, store_raw.ActiveStore.Identifier, pi.ItemPrefab, delta)
            return true
        end

        function store_raw.ModifySellFromSubQuantity(pi, delta)
            if not store_raw.HasSellSubPermissions then return false end
            if delta > 0 then
                local counts = count_available(StoreTab.SellSub)
                local cur = cm_raw.GetSubCrateItem(store_raw.ActiveStore, pi.ItemPrefab)
                local next_q = (cur and cur.Quantity or 0) + delta
                if next_q > (counts[pi.ItemPrefab.Identifier] or 0) then return false end
            end
            modify_crate(cm_raw._sub_crate, store_raw.ActiveStore.Identifier, pi.ItemPrefab, delta)
            return true
        end

        local function refresh_list(tab, list_box, deals_group, method_name)
            env.call_patched("Barotrauma.Store", method_name, store, {}, function()
                local counts, prefabs = count_available(tab)
                local seen = {}
                local function ensure_row(prefab, avail)
                    seen[prefab] = true
                    local parent = is_requested(prefab) and deals_group or list_box.Content
                    local crate_pi = (tab == StoreTab.Sell)
                        and cm_raw.GetSellCrateItem(store_raw.ActiveStore, prefab)
                        or cm_raw.GetSubCrateItem(store_raw.ActiveStore, prefab)
                    local rem = math.max(avail - (crate_pi and crate_pi.Quantity or 0), 0)
                    local existing = nil
                    for _, c in ipairs(parent._children) do
                        if c.UserData ~= nil and c.UserData._clr_type == "Barotrauma.PurchasedItem"
                            and c.UserData.ItemPrefab == prefab then
                            existing = c
                            break
                        end
                    end
                    if existing == nil then
                        local frame, owned_tb = create_row(parent, env.new_purchased_item(prefab, rem))
                        store_raw.SetOwnedText(frame, owned_tb)
                    else
                        existing.UserData.Quantity = rem
                        store_raw.SetOwnedText(existing, nil)
                    end
                end
                for _, p in ipairs(prefabs) do ensure_row(p, counts[p.Identifier]) end
                for _, p in ipairs(store_raw.ActiveStore.RequestedGoods) do
                    if not seen[p] then ensure_row(p, 0) end
                end
            end)
        end

        function store_raw.RefreshStoreBuyRow(prefab, qty)
            local frame, owned_tb = create_row(buy_list.Content, env.new_purchased_item(prefab, qty))
            store_raw.SetOwnedText(frame, owned_tb)
            return frame
        end

        function store_raw.RefreshStoreSellList()
            refresh_list(StoreTab.Sell, sell_list, req_group, "RefreshStoreSellList")
        end

        function store_raw.RefreshStoreSellFromSubList()
            refresh_list(StoreTab.SellSub, sell_sub_list, req_sub_group, "RefreshStoreSellFromSubList")
        end

        function store_raw.RefreshShoppingCrateList(tab)
            local list_box = (tab == StoreTab.Buy and crate_buy_list)
                or (tab == StoreTab.Sell and crate_sell_list)
                or crate_sub_list
            local ok_crate_items = (tab == StoreTab.Sell)
                and get_list_in(cm_raw._sell_crate, store_raw.ActiveStore.Identifier)
                or (tab == StoreTab.SellSub and get_list_in(cm_raw._sub_crate, store_raw.ActiveStore.Identifier) or {})
            local params = { listBox = list_box, tab = tab, }
            env.call_patched("Barotrauma.Store", "RefreshShoppingCrateList", store, params, function()
                list_box.Content._children = {}
                for _, pi in ipairs(ok_crate_items) do
                    local frame, owned_tb = create_row(list_box.Content, pi)
                    store_raw.SetOwnedText(frame, owned_tb)
                end
            end)
        end

        -- Simulates Store.SellItems: calls CargoManager.SellItems then SendCampaignState (Store.cs:2535-2536)
        function store_raw.SellItems(tab)
            local crate_dict = (tab == StoreTab.Sell) and cm_raw._sell_crate or cm_raw._sub_crate
            local copy = {}
            for _, pi in ipairs(get_list_in(crate_dict, store_raw.ActiveStore.Identifier)) do
                copy[#copy + 1] = env.new_purchased_item(pi.ItemPrefab, pi.Quantity)
            end
            cm_raw.SellItems(store_raw.ActiveStore.Identifier, copy, tab)
            if env.is_mp then
                -- Snapshot SoldItems as sent over the wire by SendCampaignState!
                local wire = {}
                for _, si in ipairs(get_list_in(cm_raw._sold_items, store_raw.ActiveStore.Identifier)) do
                    wire[#wire + 1] = { prefab = si.ItemPrefab.Identifier, id = si.ID, origin = si.Origin, }
                end
                env.sent_campaign_states[#env.sent_campaign_states + 1] = wire
            end
        end

        return {
            store = store,
            store_raw = store_raw,
            cm = cm,
            cm_raw = cm_raw,
            campaign = campaign,
            modify_crate = modify_crate,
            sub_scan_counter = sub_scan_counter,
        }
    end

    function env.load_mod()
        local chunk, err = loadfile(init_path)
        assert(chunk, err)
        chunk(mod_dir)
    end

    return env
end

local function find_row(container, prefab)
    for _, c in ipairs(container._children) do
        if c.UserData ~= nil and c.UserData._clr_type == "Barotrauma.PurchasedItem"
            and c.UserData.ItemPrefab == prefab then
            return c
        end
    end
    return nil
end

-- Test S5: Server side does nothing ---------------------------------------------------------------

run_test("S5: SERVER side does nothing", function()
    local env = new_env({ server = true, })
    env.load_mod()
    eq("no patches on server", env.count_patches(), 0)
    eq("no hooks on server", next(env.hooks), nil)
    eq("no logs on server", #env.logs, 0)
end)

-- Test S4: Missing member / patch failure -> full rollback, pure vanilla, one log line ------------

run_test("S4: missing SoldItem.SetItemId rolls back cleanly to pure vanilla", function()
    local env = new_env({ missing_member = "Barotrauma.SoldItem.SetItemId", })
    env.load_mod()
    eq("inactive on missing member", SellByQuality.store.is_active(), false)
    eq("zero patches remain", env.count_patches(), 0)
    eq("no roundEnd hook registered", env.hooks.roundEnd, nil)
    eq("one clear log line", #env.logs, 1)
    check("log mentions disabled", env.logs[1]:find("disabled", 1, true) ~= nil)
end)

run_test("S4: missing StoreInfo.Identifier rolls back cleanly to pure vanilla", function()
    local env = new_env({ missing_member = "Barotrauma.Location+StoreInfo.Identifier", })
    env.load_mod()
    eq("inactive on missing store identifier", SellByQuality.store.is_active(), false)
    eq("zero patches remain without store identifier", env.count_patches(), 0)
end)

run_test("S4: mid-install Hook.Patch failure rolls back all earlier patches", function()
    local env = new_env({ fail_patch = "RefreshStoreSellFromSubList", })
    env.load_mod()
    eq("inactive on patch failure", SellByQuality.store.is_active(), false)
    eq("all earlier patches rolled back", env.count_patches(), 0)
    eq("one clear log line", #env.logs, 1)

    -- Verify store refresh shows no quality lines and selling behaves pure vanilla
    local knife = env.new_prefab("divingknife", 29)
    local store_info = env.new_store_info("outpost_merchant", 5000)
    local k_high = env.new_item(knife, { id = 201, quality = 3, condition = 100, })
    local k_low = env.new_item(knife, { id = 202, quality = 0, condition = 95, })
    local w = env.new_world(store_info, { k_high, k_low, }, {})
    w.store_raw.UpdateOwnedItems()
    w.store_raw.RefreshStoreSellList()
    local row = find_row(w.store_raw.storeSellList.Content, knife)
    check("knife row found", row ~= nil)
    eq("no quality group shown when inactive", row.FindChild("sbq_quality_group", false), nil)
    eq("vanilla row height", row.Rect.Height, 80)

    -- Vanilla sells first item in inventory order (k_high, ID 201)
    w.store_raw.ModifySellQuantity(env.new_purchased_item(knife, 1), 1)
    w.store_raw.SellItems(env.StoreTab.Sell)
    eq("vanilla sold first match", env.removed_queue[1].ID, 201)
end)

-- Test B1-B7 & S3: Singleplayer Sell + Requested Goods + Non-Quality Item + Buy Tab ---------------

run_test("SP Sell: B1-B7 UI, buttons, reconciliation, requested goods, B5 pick, B6 owned split", function()
    local env = new_env({ multiplayer = false, })
    env.load_mod()
    eq("active on client", SellByQuality.store.is_active(), true)
    eq("9 patches registered", env.count_patches(), 9)

    -- Data precondition: divingknife carries Quality and is only sellable at >= 90% condition.
    local knife = env.new_prefab("divingknife", 29, false)
    local bandage = env.new_prefab("bandage", 15, false) -- non-quality item (Quality = 0 only)
    local req_wrench = env.new_prefab("wrench", 20, false) -- requested good with 2 qualities
    local store_info = env.new_store_info("merchant_1", 5000, { req_wrench, })

    local inv = {
        env.new_item(knife, { id = 301, quality = 0, condition = 100, }),
        env.new_item(knife, { id = 302, quality = 0, condition = 92, }),
        env.new_item(knife, { id = 303, quality = 3, condition = 100, }),
        env.new_item(knife, { id = 304, quality = 3, condition = 91, }),
        env.new_item(knife, { id = 305, quality = 0, condition = 100, disallow = true, }), -- unsellable!
        env.new_item(knife, { id = 306, quality = 3, condition = 85, }), -- below 90%, unsellable!
        env.new_item(bandage, { id = 310, quality = 0, condition = 100, }),
        env.new_item(bandage, { id = 311, quality = 0, condition = 91, }),
        env.new_item(req_wrench, { id = 320, quality = 0, condition = 100, }),
        env.new_item(req_wrench, { id = 321, quality = 2, condition = 90, }),
    }
    -- 2 extra undelivered purchased Normal knives (tests B6: Normal = vanilla_total - high!)
    local w = env.new_world(store_info, inv, {}, { { prefab = knife, qty = 2, }, })
    w.store_raw.UpdateOwnedItems()

    -- B1: Buy tab row must NEVER show owned split or quality lines
    local buy_row = w.store_raw.RefreshStoreBuyRow(knife, 5)
    eq("B1 buy row no quality group", buy_row.FindChild("sbq_quality_group", false), nil)
    eq("B1 buy row vanilla owned text", buy_row.FindChild("owned", true).Text.SanitizedValue, "Owned: 8")

    -- Refresh Sell tab
    w.store_raw.RefreshStoreSellList()
    -- Idempotency check (B7): refreshing twice must not duplicate quality groups
    w.store_raw.RefreshStoreSellList()

    local knife_row, bandage_row = nil, nil
    for _, c in ipairs(w.store_raw.storeSellList.Content._children) do
        if c.UserData and c.UserData._clr_type == "Barotrauma.PurchasedItem" then
            if c.UserData.ItemPrefab == knife then knife_row = c end
            if c.UserData.ItemPrefab == bandage then bandage_row = c end
        end
    end
    check("knife row created", knife_row ~= nil)
    check("bandage row created", bandage_row ~= nil)

    -- B2: knife has 2 sellable qualities (Normal=2, Masterwork=2; disallow 305 & 85% 306 excluded)
    local qgroup = knife_row.FindChild("sbq_quality_group", false)
    check("knife has quality group", qgroup ~= nil)
    eq("knife has 2 quality lines", #qgroup._children, 2)
    eq("line 1 is Normal (lowest first)", qgroup._children[1]._children[1].Text.SanitizedValue, "Normal quality")
    eq("line 1 avail count is 2", qgroup._children[1]._children[2].Text.SanitizedValue, "2")
    eq("line 2 is Masterwork", qgroup._children[2]._children[1].Text.SanitizedValue, "Masterwork quality")
    eq("line 2 avail count is 2", qgroup._children[2]._children[2].Text.SanitizedValue, "2")
    check("knife row taller than vanilla", knife_row.Rect.Height > 80)

    -- B2: non-quality bandage has only 1 quality -> looks exactly like vanilla
    eq("bandage has no quality group", bandage_row.FindChild("sbq_quality_group", false), nil)
    eq("bandage vanilla height", bandage_row.Rect.Height, 80)

    -- B1/B7: requested goods group also gets quality lines and deals frame grows
    local req_row = nil
    for _, c in ipairs(w.store_raw.storeRequestedGoodGroup._children) do
        if c.UserData and c.UserData._clr_type == "Barotrauma.PurchasedItem" and c.UserData.ItemPrefab == req_wrench then
            req_row = c
        end
    end
    check("requested good has quality group", req_row ~= nil and req_row.FindChild("sbq_quality_group", false) ~= nil)
    check("deals parent resized to hold quality lines", w.store_raw.storeRequestedGoodGroup.Parent.Rect.Height > 163)

    -- B6: owned text split for knife: 6 inv + 2 undelivered = 8 total, 3 Masterwork -> 5 Normal, 3 Masterwork
    eq("B6 knife owned text", knife_row.FindChild("owned", true).Text.SanitizedValue, "Owned: 8 (5 Normal, 3 Masterwork)")
    -- Non-quality bandage has no copy above Normal -> vanilla owned text
    eq("B6 bandage vanilla owned text", bandage_row.FindChild("owned", true).Text.SanitizedValue, "Owned: 2")

    -- B3: click [+] on Masterwork line once
    local m_plus = qgroup._children[2].FindChild("sbq_q_plus", false)
    local m_minus = qgroup._children[2].FindChild("sbq_q_minus", false)
    eq("minus disabled at 0", m_minus.Enabled, false)
    eq("plus enabled at 0", m_plus.Enabled, true)
    eq("plus click succeeds", m_plus.OnClicked(), true)
    eq("crate quantity is now 1", w.cm_raw.GetSellCrateItem(store_info, knife).Quantity, 1)

    -- Refresh and verify chosen counts updated
    w.store_raw.RefreshStoreSellList()
    qgroup = knife_row.FindChild("sbq_quality_group", false)
    eq("normal chosen 0", qgroup._children[1].FindChild("sbq_q_count", false).Text.SanitizedValue, "0")
    eq("masterwork chosen 1", qgroup._children[2].FindChild("sbq_q_count", false).Text.SanitizedValue, "1")
    eq("masterwork minus enabled", qgroup._children[2].FindChild("sbq_q_minus", false).Enabled, true)

    -- B3: if crate rejects add (e.g. MaxSoldItemsPerList), choice must NOT desync
    w.cm_raw._reject_crate_add = true
    eq("rejected plus returns false", qgroup._children[2].FindChild("sbq_q_plus", false).OnClicked(), false)
    w.cm_raw._reject_crate_add = false
    eq("choice stayed 1 after rejection", SellByQuality.store.get_state().choices.sell.merchant_1.divingknife[3], 1)

    -- B4: external add via row's vanilla add button takes lowest free quality (Normal)
    w.store_raw.ModifySellQuantity(env.new_purchased_item(knife, 1), 1)
    w.store_raw.RefreshStoreSellList()
    qgroup = knife_row.FindChild("sbq_quality_group", false)
    eq("external add took normal", qgroup._children[1].FindChild("sbq_q_count", false).Text.SanitizedValue, "1")
    eq("masterwork still 1", qgroup._children[2].FindChild("sbq_q_count", false).Text.SanitizedValue, "1")

    -- Also add 1 bandage via vanilla path (tests single-quality lowest-condition-first)
    w.store_raw.ModifySellQuantity(env.new_purchased_item(bandage, 1), 1)

    -- B5: sell! Expect: knife ID 302 (Normal 92%), knife ID 304 (Masterwork 91%), bandage ID 311 (91%)
    local balance_before = store_info.Balance
    w.store_raw.SellItems(env.StoreTab.Sell)
    eq("removed 3 items", #env.removed_queue, 3)
    eq("removed knife 1 = Normal lowest cond (302)", env.removed_queue[1].ID, 302)
    eq("removed knife 2 = Masterwork lowest cond (304)", env.removed_queue[2].ID, 304)
    eq("removed bandage = lowest cond (311)", env.removed_queue[3].ID, 311)
    eq("money paid exact vanilla (2*29 + 15 = 73)", w.campaign.BankBalance, 73)
    eq("merchant balance exact vanilla", balance_before - store_info.Balance, 73)

    -- B4: choice dropped after sale
    eq("choice dropped after sale", SellByQuality.store.get_state().choices.sell, nil)
end)

-- Test F1 & F2 (per tab): Single player reorders only, never removes reused freed IDs -------------

run_test("F1/F2 SP Sell: reorders only, never excludes reused freed ID in SoldItems/SoldEntities", function()
    local env = new_env({ multiplayer = false, start_time = 100, })
    env.load_mod()

    local knife = env.new_prefab("divingknife", 29, false)
    local store_info = env.new_store_info("merchant_sp_f2", 5000)
    local inv = {
        env.new_item(knife, { id = 351, quality = 0, condition = 100, }),
        env.new_item(knife, { id = 352, quality = 3, condition = 95, }),
    }
    local w = env.new_world(store_info, inv, {})
    w.store_raw.RefreshStoreSellList()
    local row = find_row(w.store_raw.storeSellList.Content, knife)
    row.FindChild("sbq_quality_group", false)._children[2].FindChild("sbq_q_plus", false).OnClicked()

    -- Sale 1 removes knife 352; ID 352 stays in CargoManager.SoldItems and SoldEntities
    w.store_raw.SellItems(env.StoreTab.Sell)
    eq("SP Sell sale 1 removed 352", env.removed_queue[1].ID, 352)
    eq("SP Sell paid 29", w.campaign.BankBalance, 29)

    -- New knife spawns 1s later reusing freed ID 352 (Entity.cs:173 FindFreeId)
    env.now = 101
    local reused = env.new_item(knife, { id = 352, quality = 3, condition = 98, })
    inv[#inv + 1] = reused
    w.store_raw.RefreshStoreSellList()

    -- Must still be sellable, selectable, and removed on sale (not dropped while paying vanilla price!)
    local qgroup = row.FindChild("sbq_quality_group", false)
    check("reused ID 352 still forms 2-quality group", qgroup ~= nil and #qgroup._children == 2)
    eq("click Masterwork on reused ID 352", qgroup._children[2].FindChild("sbq_q_plus", false).OnClicked(), true)
    w.store_raw.SellItems(env.StoreTab.Sell)
    eq("SP Sell sale 2 removed reused knife object", #env.removed_queue, 2)
    eq("SP Sell sale 2 removed exact reused reference", env.removed_queue[2], reused)
    eq("SP Sell total bank balance exact vanilla (58)", w.campaign.BankBalance, 58)
end)

run_test("F1/F2 SP SellSub: reorders only, never excludes reused freed ID in SoldItems/SoldEntities", function()
    local env = new_env({ multiplayer = false, start_time = 100, })
    env.load_mod()

    local knife = env.new_prefab("divingknife", 29, false)
    local store_info = env.new_store_info("merchant_sp_sub_f2", 5000)
    local sub = {
        env.new_item(knife, { id = 361, quality = 0, condition = 100, }),
        env.new_item(knife, { id = 362, quality = 3, condition = 94, }),
    }
    local w = env.new_world(store_info, {}, sub)
    w.store_raw.RefreshStoreSellFromSubList()
    local row = find_row(w.store_raw.storeSellFromSubList.Content, knife)
    row.FindChild("sbq_quality_group", false)._children[2].FindChild("sbq_q_plus", false).OnClicked()

    w.store_raw.SellItems(env.StoreTab.SellSub)
    eq("SP SellSub sale 1 removed 362", env.removed_queue[1].ID, 362)

    -- New sub knife spawns 1s later reusing freed ID 362
    env.now = 101
    local reused = env.new_item(knife, { id = 362, quality = 3, condition = 97, })
    sub[#sub + 1] = reused
    w.store_raw.RefreshStoreSellFromSubList()

    local qgroup = row.FindChild("sbq_quality_group", false)
    check("reused sub ID 362 still forms 2-quality group", qgroup ~= nil and #qgroup._children == 2)
    eq("click Masterwork on reused sub ID 362", qgroup._children[2].FindChild("sbq_q_plus", false).OnClicked(), true)
    w.store_raw.SellItems(env.StoreTab.SellSub)
    eq("SP SellSub sale 2 removed reused knife object", #env.removed_queue, 2)
    eq("SP SellSub sale 2 removed exact reused reference", env.removed_queue[2], reused)
    eq("SP SellSub total bank balance exact vanilla (58)", w.campaign.BankBalance, 58)
end)

-- Test F3 & S2: Multiplayer SellSub back-to-back sales, SetSoldItems confirmation, 10s window -----

run_test("F3/S2 MP SellSub: sets SoldItem.ID + SoldEntity.Item before SendCampaignState, safe on 2nd sale & SetSoldItems", function()
    local env = new_env({ multiplayer = true, start_time = 100, })
    env.load_mod()
    eq("active on MP client", SellByQuality.store.is_active(), true)

    local knife = env.new_prefab("divingknife", 29, false)
    local store_info = env.new_store_info("merchant_mp", 5000)
    local sub = {
        env.new_item(knife, { id = 401, quality = 0, condition = 100, }),
        env.new_item(knife, { id = 402, quality = 0, condition = 95, }),
        env.new_item(knife, { id = 403, quality = 3, condition = 100, }),
        env.new_item(knife, { id = 404, quality = 3, condition = 92, }),
    }
    local w = env.new_world(store_info, {}, sub)
    w.store_raw.UpdateOwnedItems()
    w.store_raw.RefreshStoreSellFromSubList()

    -- Choose 1 Masterwork on SellSub tab
    local row = find_row(w.store_raw.storeSellFromSubList.Content, knife)
    local qgroup = row.FindChild("sbq_quality_group", false)
    eq("MP SellSub plus Masterwork", qgroup._children[2].FindChild("sbq_q_plus", false).OnClicked(), true)

    -- Sale #1 (server has NOT answered yet!)
    w.store_raw.SellItems(env.StoreTab.SellSub)
    eq("campaign state sent once", #env.sent_campaign_states, 1)
    eq("wire SoldItem count", #env.sent_campaign_states[1], 1)
    eq("wire SoldItem ID is lowest-cond Masterwork (404)", env.sent_campaign_states[1][1].id, 404)
    eq("SoldEntity[1].Item is item 404", w.cm_raw._sold_entities[1].Item.ID, 404)
    eq("SoldEntity[1].Status is Local", w.cm_raw._sold_entities[1].Status, env.SellStatus.Local)

    -- Second sale BEFORE server has answered Sale #1!
    env.now = 101
    w.store_raw.RefreshStoreSellFromSubList()
    qgroup = row.FindChild("sbq_quality_group", false)
    eq("only 1 Masterwork left sellable", qgroup._children[2]._children[2].Text.SanitizedValue, "1")
    eq("click plus on remaining Masterwork", qgroup._children[2].FindChild("sbq_q_plus", false).OnClicked(), true)

    w.store_raw.SellItems(env.StoreTab.SellSub)
    eq("campaign state sent twice", #env.sent_campaign_states, 2)
    eq("wire has 2 SoldItems", #env.sent_campaign_states[2], 2)
    eq("sale 1 ID still 404", env.sent_campaign_states[2][1].id, 404)
    eq("sale 2 ID is 403 (no duplicate!)", env.sent_campaign_states[2][2].id, 403)
    eq("SoldEntity[2].Item is 403", w.cm_raw._sold_entities[2].Item.ID, 403)

    -- S2: Verify SetSoldItems confirms both without calling SetItem a second time!
    local server_reply = {
        merchant_mp = {
            env.new_sold_item(knife, 404, true, env.SellOrigin.Submarine),
            env.new_sold_item(knife, 403, true, env.SellOrigin.Submarine),
        },
    }
    w.cm_raw.SetSoldItems(server_reply)
    eq("SoldEntity[1] Confirmed", w.cm_raw._sold_entities[1].Status, env.SellStatus.Confirmed)
    eq("SoldEntity[2] Confirmed", w.cm_raw._sold_entities[2].Status, env.SellStatus.Confirmed)
    eq("no double SetItem on se1", w.cm_raw._sold_entities[1]._set_item_errors, 0)
    eq("no double SetItem on se2", w.cm_raw._sold_entities[2]._set_item_errors, 0)
end)

-- Test F5 (reviewer's exact scenario + qualities swapped) & F3 SellSub 10s window + clear rules ---

local function run_f5_scenario(label, q501, q502, pick_q)
    local env = new_env({ multiplayer = true, start_time = 100, })
    env.load_mod()

    local knife = env.new_prefab("divingknife", 29, false)
    local store_info = env.new_store_info("merchant_f5", 5000)
    local sub = {
        env.new_item(knife, { id = 501, quality = q501, condition = 100, }),
        env.new_item(knife, { id = 502, quality = q502, condition = 100, }),
    }
    local expected_id = (q502 == pick_q) and 502 or 501
    local other_id = (expected_id == 502) and 501 or 502
    local line_idx = (pick_q == math.max(q501, q502)) and 2 or 1
    local other_idx = (line_idx == 2) and 1 or 2

    local w = env.new_world(store_info, {}, sub)
    w.store_raw.RefreshStoreSellFromSubList()
    local row = find_row(w.store_raw.storeSellFromSubList.Content, knife)
    local qgroup = row.FindChild("sbq_quality_group", false)
    check(label .. ": 2 quality lines shown", qgroup ~= nil and #qgroup._children == 2)

    -- Choose target quality and verify UI lines reflect exact choice
    eq(label .. ": click [+] on target quality", qgroup._children[line_idx].FindChild("sbq_q_plus", false).OnClicked(), true)
    w.store_raw.RefreshStoreSellFromSubList()
    qgroup = row.FindChild("sbq_quality_group", false)
    eq(label .. ": chosen line shows 1", qgroup._children[line_idx].FindChild("sbq_q_count", false).Text.SanitizedValue, "1")
    eq(label .. ": other line shows 0", qgroup._children[other_idx].FindChild("sbq_q_count", false).Text.SanitizedValue, "0")

    -- Sale #1 at t=100
    local stale_plus = qgroup._children[line_idx].FindChild("sbq_q_plus", false)
    w.store_raw.SellItems(env.StoreTab.SellSub)
    eq(label .. ": sale 1 wire ID matches chosen quality", env.sent_campaign_states[1][1].id, expected_id)
    eq(label .. ": sale 1 SoldEntity.Item set", w.cm_raw._sold_entities[1].Item.ID, expected_id)

    -- Server rejects (update without the entry) at t=102 -> vanilla marks SoldEntity Unconfirmed
    env.now = 102
    w.cm_raw.SetSoldItems({})
    eq(label .. ": SoldEntity marked Unconfirmed", w.cm_raw._sold_entities[1].Status, env.SellStatus.Unconfirmed)

    -- Within 10 seconds (t=105): rejected ID MUST be excluded from GetSellableItemsFromSub ALWAYS!
    env.now = 105
    local avail_within = {}
    local avail_within_count = 0
    for it in iter_any(w.cm_raw.GetSellableItemsFromSub()) do
        avail_within[it.ID] = true
        avail_within_count = avail_within_count + 1
    end
    eq(label .. ": within 10s only 1 knife sellable", avail_within_count, 1)
    eq(label .. ": within 10s recently-sold ID excluded", avail_within[expected_id], nil)
    eq(label .. ": within 10s other knife still sellable", avail_within[other_id], true)

    -- Stale [+] click for target quality within 10s must fail (cannot pick excluded quality)
    eq(label .. ": stale [+] within 10s rejected", stale_plus.OnClicked(), false)
    eq(label .. ": crate stays empty after rejected click", w.cm_raw.GetSubCrateItem(store_info, knife), nil)

    -- Refresh within 10s: vanilla row count is 1, quality lines disappear (only other knife left)
    w.store_raw.RefreshStoreSellFromSubList()
    eq(label .. ": within 10s row quantity agrees (1)", row.UserData.Quantity, 1)
    eq(label .. ": within 10s no quality lines shown (only 1 quality)", row.FindChild("sbq_quality_group", false), nil)

    -- After 10 seconds (t=111): vanilla rules apply again, both knives sellable!
    env.now = 111
    local avail_after = {}
    local avail_after_count = 0
    for it in iter_any(w.cm_raw.GetSellableItemsFromSub()) do
        avail_after[it.ID] = true
        avail_after_count = avail_after_count + 1
    end
    eq(label .. ": after 10s both knives sellable", avail_after_count, 2)
    eq(label .. ": after 10s rejected ID sellable again", avail_after[expected_id], true)

    -- Refresh after 10s: both lines back, choose target quality again, sell -> MUST take target quality!
    w.store_raw.RefreshStoreSellFromSubList()
    qgroup = row.FindChild("sbq_quality_group", false)
    check(label .. ": after 10s 2 quality lines restored", qgroup ~= nil and #qgroup._children == 2)
    eq(label .. ": after 10s click [+] on target quality", qgroup._children[line_idx].FindChild("sbq_q_plus", false).OnClicked(), true)
    w.store_raw.RefreshStoreSellFromSubList()
    qgroup = row.FindChild("sbq_quality_group", false)
    eq(label .. ": after 10s chosen line shows 1", qgroup._children[line_idx].FindChild("sbq_q_count", false).Text.SanitizedValue, "1")
    eq(label .. ": after 10s other line shows 0", qgroup._children[other_idx].FindChild("sbq_q_count", false).Text.SanitizedValue, "0")

    w.store_raw.SellItems(env.StoreTab.SellSub)
    eq(label .. ": sale 2 wire ID matches chosen quality (never wrong quality!)", env.sent_campaign_states[2][1].id, expected_id)
    eq(label .. ": no SetItem errors on retry", w.cm_raw._sold_entities[1]._set_item_errors, 0)
    eq(label .. ": sale 2 SoldEntity.Item set cleanly", w.cm_raw._sold_entities[2].Item.ID, expected_id)
end

run_test("F5 MP SellSub reviewer scenario: 501 Normal & 502 Masterwork, reject, retry within & after 10s (and swapped)", function()
    run_f5_scenario("501=N,502=MW pick MW", 0, 3, 3)
    run_f5_scenario("swapped 501=MW,502=N pick MW", 3, 0, 3)
    run_f5_scenario("swapped 501=MW,502=N pick N", 3, 0, 0)
end)

-- Test F3 per tab: MP Sell (inventory) 10s exclusion, expiry, roundEnd & reload clears ------------

run_test("F3 MP Sell (inventory): 10s exclusion always active (UI + sale), expires after 10s, cleared on roundEnd & reload", function()
    local env = new_env({ multiplayer = true, start_time = 100, })
    env.load_mod()

    local knife = env.new_prefab("divingknife", 29, false)
    local store_info = env.new_store_info("merchant_mp_inv", 5000)
    local inv = {
        env.new_item(knife, { id = 601, quality = 0, condition = 100, }),
        env.new_item(knife, { id = 602, quality = 3, condition = 95, }),
    }
    local w = env.new_world(store_info, inv, {})
    w.store_raw.RefreshStoreSellList()
    local row = find_row(w.store_raw.storeSellList.Content, knife)
    row.FindChild("sbq_quality_group", false)._children[2].FindChild("sbq_q_plus", false).OnClicked()

    w.store_raw.SellItems(env.StoreTab.Sell)
    eq("MP inv SoldItem has chosen ID 602", env.sent_campaign_states[1][1].id, 602)
    eq("MP inv SoldEntity has item 602", w.cm_raw._sold_entities[1].Item.ID, 602)

    -- Stale server update arrives at t=102 -> vanilla marks SoldEntity Unconfirmed and offers 602 again
    env.now = 102
    w.cm_raw.SetSoldItems({})
    eq("MP inv SoldEntity marked Unconfirmed", w.cm_raw._sold_entities[1].Status, env.SellStatus.Unconfirmed)

    -- Within 10s (t=105): 602 MUST be removed from GetSellableItems ALWAYS (UI + sale)!
    env.now = 105
    local avail = {}
    for it in iter_any(w.cm_raw.GetSellableItems(Character.Controlled)) do avail[it.ID] = true end
    eq("MP inv within 10s excludes 602", avail[602], nil)
    eq("MP inv within 10s keeps 601", avail[601], true)

    w.store_raw.RefreshStoreSellList()
    eq("MP inv within 10s row qty is 1", row.UserData.Quantity, 1)
    eq("MP inv within 10s quality lines hidden", row.FindChild("sbq_quality_group", false), nil)

    -- After 10s (t=110): 602 becomes sellable again
    env.now = 110
    avail = {}
    for it in iter_any(w.cm_raw.GetSellableItems(Character.Controlled)) do avail[it.ID] = true end
    eq("MP inv after 10s restores 602", avail[602], true)

    -- Sell 602 again at t=110, reject at t=111, then roundEnd clears recently_sold immediately!
    w.store_raw.RefreshStoreSellList()
    row.FindChild("sbq_quality_group", false)._children[2].FindChild("sbq_q_plus", false).OnClicked()
    w.store_raw.SellItems(env.StoreTab.Sell)
    env.now = 111
    w.cm_raw.SetSoldItems({})
    avail = {}
    for it in iter_any(w.cm_raw.GetSellableItems(Character.Controlled)) do avail[it.ID] = true end
    eq("MP inv 602 excluded before roundEnd", avail[602], nil)
    env.hooks.roundEnd["SellByQuality.roundEnd"]()
    avail = {}
    for it in iter_any(w.cm_raw.GetSellableItems(Character.Controlled)) do avail[it.ID] = true end
    eq("MP inv roundEnd clears recently_sold", avail[602], true)

    -- Sell 602 again at t=112, reject at t=113, then reload clears recently_sold immediately!
    env.now = 112
    w.store_raw.RefreshStoreSellList()
    row.FindChild("sbq_quality_group", false)._children[2].FindChild("sbq_q_plus", false).OnClicked()
    w.store_raw.SellItems(env.StoreTab.Sell)
    env.now = 113
    w.cm_raw.SetSoldItems({})
    env.load_mod()
    avail = {}
    for it in iter_any(w.cm_raw.GetSellableItems(Character.Controlled)) do avail[it.ID] = true end
    eq("MP inv reload clears recently_sold", avail[602], true)
end)

run_test("F3 MP SellSub: roundEnd and reload clear recently_sold immediately", function()
    local env = new_env({ multiplayer = true, start_time = 200, })
    env.load_mod()

    local knife = env.new_prefab("divingknife", 29, false)
    local store_info = env.new_store_info("merchant_sub_clr", 5000)
    local sub = {
        env.new_item(knife, { id = 611, quality = 0, condition = 100, }),
        env.new_item(knife, { id = 612, quality = 3, condition = 100, }),
    }
    local w = env.new_world(store_info, {}, sub)
    w.store_raw.RefreshStoreSellFromSubList()
    local row = find_row(w.store_raw.storeSellFromSubList.Content, knife)
    row.FindChild("sbq_quality_group", false)._children[2].FindChild("sbq_q_plus", false).OnClicked()
    w.store_raw.SellItems(env.StoreTab.SellSub)

    env.now = 201
    w.cm_raw.SetSoldItems({})
    local avail = {}
    for it in iter_any(w.cm_raw.GetSellableItemsFromSub()) do avail[it.ID] = true end
    eq("MP sub 612 excluded before roundEnd", avail[612], nil)

    env.hooks.roundEnd["SellByQuality.roundEnd"]()
    avail = {}
    for it in iter_any(w.cm_raw.GetSellableItemsFromSub()) do avail[it.ID] = true end
    eq("MP sub roundEnd clears recently_sold", avail[612], true)

    env.now = 202
    w.store_raw.RefreshStoreSellFromSubList()
    row.FindChild("sbq_quality_group", false)._children[2].FindChild("sbq_q_plus", false).OnClicked()
    w.store_raw.SellItems(env.StoreTab.SellSub)
    env.now = 203
    w.cm_raw.SetSoldItems({})
    env.load_mod()
    avail = {}
    for it in iter_any(w.cm_raw.GetSellableItemsFromSub()) do avail[it.ID] = true end
    eq("MP sub reload clears recently_sold", avail[612], true)
end)

-- Test F4 (per tab): Never put the same ID into two SoldItems of one sale -------------------------

run_test("F4 Sell tab: never puts the same ID into two SoldItems of one sale (SP & MP)", function()
    for _, is_mp in ipairs({ false, true, }) do
        local mode = is_mp and "MP" or "SP"
        local env = new_env({ multiplayer = is_mp, start_time = 100, })
        env.load_mod()

        local knife = env.new_prefab("divingknife", 29, false)
        local store_info = env.new_store_info("merchant_f4_sell", 5000)
        -- Duplicate ID 701 appears twice at lowest quality alongside distinct ID 702 at Masterwork;
        -- selling 2 would pick both 701 copies if the F4 duplicate guard were broken.
        local inv = {
            env.new_item(knife, { id = 701, quality = 0, condition = 95, }),
            env.new_item(knife, { id = 701, quality = 0, condition = 92, }),
            env.new_item(knife, { id = 702, quality = 3, condition = 100, }),
        }
        local w = env.new_world(store_info, inv, {})
        w.store_raw.ModifySellQuantity(env.new_purchased_item(knife, 2), 2)
        w.store_raw.SellItems(env.StoreTab.Sell)

        local seen = {}
        local count_701 = 0
        for _, si in ipairs(w.cm_raw._sold_items["merchant_f4_sell"] or {}) do
            if si.ID == 701 then count_701 = count_701 + 1 end
            if si.ID ~= 0 then
                eq(mode .. " Sell no duplicate SoldItem ID " .. tostring(si.ID), seen[si.ID], nil)
                seen[si.ID] = true
            end
        end
        eq(mode .. " Sell ID 701 put into at most 1 SoldItem", count_701, 1)
    end
end)

run_test("F4 SellSub tab: never puts the same ID into two SoldItems of one sale (SP & MP)", function()
    for _, is_mp in ipairs({ false, true, }) do
        local mode = is_mp and "MP" or "SP"
        local env = new_env({ multiplayer = is_mp, start_time = 100, })
        env.load_mod()

        local knife = env.new_prefab("divingknife", 29, false)
        local store_info = env.new_store_info("merchant_f4_sub", 5000)
        -- Duplicate ID 711 appears twice at lowest quality alongside distinct ID 712 at Masterwork;
        -- selling 2 would pick both 711 copies if the F4 duplicate guard were broken.
        local sub = {
            env.new_item(knife, { id = 711, quality = 0, condition = 95, }),
            env.new_item(knife, { id = 711, quality = 0, condition = 92, }),
            env.new_item(knife, { id = 712, quality = 3, condition = 100, }),
        }
        local w = env.new_world(store_info, {}, sub)
        w.store_raw.ModifySellFromSubQuantity(env.new_purchased_item(knife, 2), 2)
        w.store_raw.SellItems(env.StoreTab.SellSub)

        local seen = {}
        local count_711 = 0
        for _, si in ipairs(w.cm_raw._sold_items["merchant_f4_sub"] or {}) do
            if si.ID == 711 then count_711 = count_711 + 1 end
            if si.ID ~= 0 then
                eq(mode .. " SellSub no duplicate SoldItem ID " .. tostring(si.ID), seen[si.ID], nil)
                seen[si.ID] = true
            end
        end
        eq(mode .. " SellSub ID 711 put into at most 1 SoldItem", count_711, 1)
    end
end)

-- Test SP SellSub (90-100% conditions) ------------------------------------------------------------

run_test("SP SellSub: steers pick lowest condition first within chosen quality", function()
    local env = new_env({ multiplayer = false, })
    env.load_mod()

    local knife = env.new_prefab("divingknife", 29, false)
    local store_info = env.new_store_info("merchant_sp_sub", 5000)
    local sub = {
        env.new_item(knife, { id = 651, quality = 0, condition = 100, }),
        env.new_item(knife, { id = 652, quality = 2, condition = 98, }),
        env.new_item(knife, { id = 653, quality = 2, condition = 91, }),
    }
    local w = env.new_world(store_info, {}, sub)
    w.store_raw.RefreshStoreSellFromSubList()
    local row = find_row(w.store_raw.storeSellFromSubList.Content, knife)
    row.FindChild("sbq_quality_group", false)._children[2].FindChild("sbq_q_plus", false).OnClicked()

    w.store_raw.SellItems(env.StoreTab.SellSub)
    eq("SP sub removed 1 item", #env.removed_queue, 1)
    eq("SP sub removed lowest-cond Excellent (653)", env.removed_queue[1].ID, 653)
end)

-- Test F8: Do not resize untouched single-quality rows or deals frame without line changes --------

run_test("F8 UI: untouched single-quality rows at fractional yScale & deals frame only resizes when lines change", function()
    -- Simulate float32 vs float64 rounding: vanilla row height is 91 while floor(1.13 * 80) == 90
    local env = new_env({ multiplayer = false, y_scale = 1.13, vanilla_row_height = 91, })
    env.load_mod()

    local bandage = env.new_prefab("bandage", 15, false)
    local req_knife = env.new_prefab("divingknife", 29, false)
    local store_info = env.new_store_info("merchant_f8", 5000, { req_knife, })
    local inv = {
        env.new_item(bandage, { id = 851, quality = 0, condition = 100, }),
        env.new_item(req_knife, { id = 852, quality = 0, condition = 100, }),
    }
    local w = env.new_world(store_info, inv, {})
    w.store_raw.RefreshStoreSellList()

    local bandage_row = find_row(w.store_raw.storeSellList.Content, bandage)
    local req_row = find_row(w.store_raw.storeRequestedGoodGroup, req_knife)
    local deals_group = w.store_raw.storeRequestedGoodGroup
    local deals_parent = deals_group.Parent

    -- Neither row has quality lines and neither ever had them: ZERO Resize calls!
    eq("single-quality row height untouched (91)", bandage_row.Rect.Height, 91)
    eq("single-quality row resize_calls == 0", bandage_row.RectTransform.resize_calls, 0)
    eq("single-quality top_group resize_calls == 0", bandage_row._children[1].RectTransform.resize_calls, 0)
    eq("requested single-quality row height untouched (91)", req_row.Rect.Height, 91)
    eq("requested single-quality row resize_calls == 0", req_row.RectTransform.resize_calls, 0)
    eq("deals parent NOT resized when no lines added/removed", deals_parent.RectTransform.resize_calls, 0)
    eq("deals group NOT resized when no lines added/removed", deals_group.RectTransform.resize_calls, 0)

    -- Add a Masterwork knife so requested good gains quality lines -> deals frame MUST resize!
    local mw_knife = env.new_item(req_knife, { id = 853, quality = 3, condition = 100, })
    inv[#inv + 1] = mw_knife
    w.store_raw.RefreshStoreSellList()
    eq("deals parent resized once when lines added", deals_parent.RectTransform.resize_calls, 1)
    check("requested row expanded from exact 91", req_row.Rect.Height > 91)
    eq("untouched bandage row STILL has 0 resize calls", bandage_row.RectTransform.resize_calls, 0)

    -- Refresh again with identical quality lines -> deals frame NOT needlessly resized again
    w.store_raw.RefreshStoreSellList()
    eq("deals parent not re-resized when height unchanged", deals_parent.RectTransform.resize_calls, 1)

    -- Remove Masterwork knife -> lines removed -> row restores to exact 91 and deals frame resizes back!
    mw_knife.Removed = true
    w.store_raw.RefreshStoreSellList()
    eq("requested row restored to exact vanilla 91", req_row.Rect.Height, 91)
    eq("deals parent resized back when lines removed", deals_parent.RectTransform.resize_calls, 2)
    eq("untouched bandage row STILL has 0 resize calls", bandage_row.RectTransform.resize_calls, 0)
end)

-- Test F9: Owned-quality scan skips sub walk on unchanged 1.5s UpdateOwnedItems calls -------------

run_test("F9 owned scan: skips sub walk on unchanged UpdateOwnedItems, rescans on total change or sell list rebuild", function()
    local env = new_env({ multiplayer = false, })
    env.load_mod()

    local knife = env.new_prefab("divingknife", 29, false)
    local store_info = env.new_store_info("merchant_f9", 5000)
    local k1 = env.new_item(knife, { id = 901, quality = 0, condition = 100, })
    local k2 = env.new_item(knife, { id = 902, quality = 0, condition = 100, })
    local sub = { k1, k2, }
    local w = env.new_world(store_info, {}, sub)

    -- First UpdateOwnedItems scans once
    w.store_raw.UpdateOwnedItems()
    eq("first UpdateOwnedItems walks sub once", w.sub_scan_counter.count, 1)

    -- Repeated 1.5s UpdateOwnedItems with unchanged totals MUST NOT walk Submarine.MainSub.GetItems!
    w.store_raw.UpdateOwnedItems()
    w.store_raw.UpdateOwnedItems()
    w.store_raw.UpdateOwnedItems()
    eq("unchanged 1.5s UpdateOwnedItems skips sub walk", w.sub_scan_counter.count, 1)

    -- Adding an item changes vanilla owned totals -> UpdateOwnedItems rescans!
    sub[#sub + 1] = env.new_item(knife, { id = 903, quality = 3, condition = 100, })
    w.store_raw.UpdateOwnedItems()
    eq("changed totals triggers rescan", w.sub_scan_counter.count, 2)

    -- Same-total quality swap (remove Normal k2, add Masterwork k4): total stays 3
    k2.Removed = true
    sub[#sub + 1] = env.new_item(knife, { id = 904, quality = 3, condition = 100, })
    w.store_raw.UpdateOwnedItems()
    eq("same total skips sub walk on 1.5s tick", w.sub_scan_counter.count, 2)

    -- Rebuilding a sell list MUST rescan and update the owned quality split!
    w.store_raw.RefreshStoreSellFromSubList()
    eq("RefreshStoreSellFromSubList rescans", w.sub_scan_counter.count, 3)
    local row = find_row(w.store_raw.storeSellFromSubList.Content, knife)
    eq("owned split reflects newly scanned 2 Masterwork", row.FindChild("owned", true).Text.SanitizedValue,
        "Owned: 3 (1 Normal, 2 Masterwork)")

    -- Subsequent unchanged UpdateOwnedItems skips again
    w.store_raw.UpdateOwnedItems()
    eq("subsequent unchanged UpdateOwnedItems skips again", w.sub_scan_counter.count, 3)

    -- Rebuilding Sell list also rescans
    w.store_raw.RefreshStoreSellList()
    eq("RefreshStoreSellList rescans", w.sub_scan_counter.count, 4)
end)

run_test("B3 permissions disabled & B4 Clear All / vanish drops choice", function()
    local env = new_env({ multiplayer = false, })
    env.load_mod()

    local knife = env.new_prefab("divingknife", 29, false)
    local store_info = env.new_store_info("merchant_perm", 5000)
    local inv = {
        env.new_item(knife, { id = 681, quality = 0, condition = 100, }),
        env.new_item(knife, { id = 682, quality = 3, condition = 100, }),
    }
    local w = env.new_world(store_info, inv, {})
    w.store_raw.HasSellInventoryPermissions = false
    w.store_raw.RefreshStoreSellList()
    local row = find_row(w.store_raw.storeSellList.Content, knife)
    local plus = row.FindChild("sbq_quality_group", false)._children[2].FindChild("sbq_q_plus", false)
    eq("plus disabled without permissions", plus.Enabled, false)
    eq("plus click blocked without permissions", plus.OnClicked(), false)

    -- Restore permissions, choose Masterwork, then Clear All drops choice
    w.store_raw.HasSellInventoryPermissions = true
    w.store_raw.RefreshStoreSellList()
    row.FindChild("sbq_quality_group", false)._children[2].FindChild("sbq_q_plus", false).OnClicked()
    eq("choice recorded", SellByQuality.store.get_state().choices.sell.merchant_perm.divingknife[3], 1)
    w.store_raw.ModifySellQuantity(env.new_purchased_item(knife, 1), -1)
    w.store_raw.RefreshStoreSellList()
    eq("choice dropped when crate reaches 0", SellByQuality.store.get_state().choices.sell, nil)
end)

run_test("B4 roundEnd & cl_reloadlua idempotency + void return check", function()
    local env = new_env({ multiplayer = false, })
    env.load_mod()

    local knife = env.new_prefab("divingknife", 29, false)
    local store_info = env.new_store_info("merchant_r", 5000)
    local inv = {
        env.new_item(knife, { id = 701, quality = 0, condition = 100, }),
        env.new_item(knife, { id = 702, quality = 3, condition = 100, }),
    }
    local w = env.new_world(store_info, inv, {})
    w.store_raw.RefreshStoreSellList()
    local row = find_row(w.store_raw.storeSellList.Content, knife)
    row.FindChild("sbq_quality_group", false)._children[2].FindChild("sbq_q_plus", false).OnClicked()
    check("choice stored before roundEnd", SellByQuality.store.get_state().choices.sell ~= nil)

    -- Verify GetSellableItems After patch returns 0 values (void) outside SellItems!
    local get_sell_after = env.patches["Barotrauma.CargoManager.GetSellableItems.After"]["SellByQuality.GetSellableItems"]
    local packed = table.pack(get_sell_after(w.cm, { OriginalReturnValue = make_iter(inv), }))
    eq("GetSellableItems After returns void (n=0) when not selling", packed.n, 0)

    -- roundEnd drops choices
    env.hooks.roundEnd["SellByQuality.roundEnd"]()
    eq("roundEnd drops choices", next(SellByQuality.store.get_state().choices), nil)

    -- cl_reloadlua re-runs init.lua without duplicating patches
    env.load_mod()
    eq("still 9 patches after reload", env.count_patches(), 9)
    eq("still active after reload", SellByQuality.store.is_active(), true)
end)

run_test("B6 narrow owned label shortens & keeps full split in tooltip", function()
    local env = new_env({ multiplayer = false, })
    env.load_mod()

    local knife = env.new_prefab("divingknife", 29, false)
    local store_info = env.new_store_info("merchant_narrow", 5000)
    local inv = {
        env.new_item(knife, { id = 801, quality = 0, condition = 100, }),
        env.new_item(knife, { id = 802, quality = 1, condition = 100, }),
        env.new_item(knife, { id = 803, quality = 3, condition = 100, }),
    }
    local w = env.new_world(store_info, inv, {})
    w.store_raw._owned_label_width = 160 -- too narrow for full "(1 Normal, 1 Good, 1 Masterwork)"
    w.store_raw.UpdateOwnedItems()
    w.store_raw.RefreshStoreSellList()

    local row = find_row(w.store_raw.storeSellList.Content, knife)
    local owned_text = row.FindChild("owned", true).Text.SanitizedValue
    check("shortened owned text fits narrow width", #owned_text <= 28, "got: " .. owned_text)
    check("tooltip preserves full breakdown", row.ToolTip.SanitizedValue:find("1 Normal, 1 Good, 1 Masterwork", 1, true) ~= nil)
end)

-- F3: a sale made inside the 10-second window must not take the withheld copy ----------------------

local function sale_within_window(tab_name)
    local env = new_env({ multiplayer = true, start_time = 100, })
    env.load_mod()
    local knife = env.new_prefab("divingknife", 29, false)
    local store_info = env.new_store_info("merchant_window_" .. tab_name, 5000)
    local items = {
        env.new_item(knife, { id = 701, quality = 3, condition = 100, }),
        env.new_item(knife, { id = 702, quality = 0, condition = 100, }),
    }
    local is_inv = tab_name == "inv"
    local w = is_inv and env.new_world(store_info, items, {}) or env.new_world(store_info, {}, items)
    local refresh = is_inv and w.store_raw.RefreshStoreSellList or w.store_raw.RefreshStoreSellFromSubList
    local list = is_inv and w.store_raw.storeSellList or w.store_raw.storeSellFromSubList
    local tab = is_inv and env.StoreTab.Sell or env.StoreTab.SellSub
    refresh()
    local row = find_row(list.Content, knife)
    row.FindChild("sbq_quality_group", false)._children[1].FindChild("sbq_q_plus", false).OnClicked() -- Normal
    w.store_raw.SellItems(tab)
    eq("window " .. tab_name .. ": sale 1 sends Normal 702", env.sent_campaign_states[1][1].id, 702)
    env.now = 102
    w.cm_raw.SetSoldItems({}) -- stale server update: vanilla marks the sale Unconfirmed
    env.now = 105
    refresh()
    eq("window " .. tab_name .. ": row shows only the other copy", row.UserData.Quantity, 1)
    local ok = is_inv and w.store_raw.ModifySellQuantity(row.UserData, 1)
        or w.store_raw.ModifySellFromSubQuantity(row.UserData, 1)
    eq("window " .. tab_name .. ": vanilla add works", ok, true)
    refresh()
    w.store_raw.SellItems(tab)
    local wire = env.sent_campaign_states[2]
    eq("window " .. tab_name .. ": sale 2 sends 701, never 702 again", wire[#wire].id, 701)
end

run_test("F3: sale inside the 10s window, inventory tab", function() sale_within_window("inv") end)
run_test("F3: sale inside the 10s window, sub tab", function() sale_within_window("sub") end)

-- Summary -----------------------------------------------------------------------------------------

print = real_print
real_print(string.format("Sell by Quality tests: %d passed, %d failed", passed, failed))
if failed > 0 then
    os.exit(1)
end
