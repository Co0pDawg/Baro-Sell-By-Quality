-- Sell by Quality core: pure logic with no game globals. Handles per-quality choice state,
-- reconciliation against the vanilla crate quantity, item selection/ordering for sales,
-- multiplayer submarine SoldItem/SoldEntity assignment, quality label parsing, and owned-text splits.

local M = {}

M.RECENT_SOLD_TTL = 10 -- seconds to withhold recently sent IDs on multiplayer clients

-- Non-ASCII markers must be literals, never byte escapes: MoonSharp strings are .NET strings, so
-- "‖" read from this file is one character, matching the game's text, while "\226\128\150" is three.
local RICH_DELIM = "‖" -- U+2016 (Barotrauma RichTextData.definitionIndicator)
local WIDE_OPEN, WIDE_CLOSE = "（", "）"

-- Helpers -----------------------------------------------------------------------------------------

local function trim(s)
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function sum_counts(tbl)
    local total = 0
    if tbl == nil then return 0 end
    for _, count in pairs(tbl) do
        if type(count) == "number" and count > 0 then
            total = total + count
        end
    end
    return total
end

local function copy_counts(tbl)
    local out = {}
    if tbl == nil then return out end
    for q, count in pairs(tbl) do
        if type(count) == "number" and count > 0 then
            out[q] = count
        end
    end
    return out
end

-- Removes rich-text tags delimited by '‖' (same split rule as Barotrauma RichTextData.GetRichTextData).
function M.strip_rich_tags(s)
    if type(s) ~= "string" then return "" end
    local parts = {}
    local pos = 1
    local odd = true
    local dlen = #RICH_DELIM
    while true do
        local found = s:find(RICH_DELIM, pos, true)
        if not found then
            if odd then
                parts[#parts + 1] = s:sub(pos)
            end
            break
        end
        if odd then
            parts[#parts + 1] = s:sub(pos, found - 1)
        end
        odd = not odd
        pos = found + dlen
    end
    return table.concat(parts)
end

-- Unwraps one outer pair of ASCII or full-width parentheses around a plain string if balanced.
local function unwrap_parens_plain(s)
    local trimmed = trim(s)
    local open_p, close_p
    if trimmed:sub(1, 1) == "(" and trimmed:sub(-1) == ")" then
        open_p, close_p = "(", ")"
    elseif trimmed:sub(1, #WIDE_OPEN) == WIDE_OPEN and trimmed:sub(-#WIDE_CLOSE) == WIDE_CLOSE then
        open_p, close_p = WIDE_OPEN, WIDE_CLOSE
    else
        return trimmed
    end
    local inner = trimmed:sub(#open_p + 1, #trimmed - #close_p)
    -- Only unwrap if the opening paren actually closes at the very end.
    local depth = 0
    local pos = 1
    while pos <= #inner do
        if inner:sub(pos, pos + #open_p - 1) == open_p then
            depth = depth + 1
            pos = pos + #open_p
        elseif inner:sub(pos, pos + #close_p - 1) == close_p then
            depth = depth - 1
            if depth < 0 then return trimmed end
            pos = pos + #close_p
        else
            pos = pos + 1
        end
    end
    if depth ~= 0 then return trimmed end
    return trim(inner)
end

-- Unwraps outer parentheses from a rich string, preserving surrounding or interior color tags.
local function unwrap_parens_rich(s)
    local trimmed = trim(s)
    local tag_pat = "(" .. RICH_DELIM .. ".-" .. RICH_DELIM .. ")"
    local leading_tag, middle, trailing_tag = trimmed:match("^" .. tag_pat .. "(.*)" .. tag_pat .. "$")
    if leading_tag ~= nil then
        local unwrapped = unwrap_parens_plain(middle)
        if unwrapped ~= trim(middle) then
            return leading_tag .. unwrapped .. trailing_tag
        end
    end
    return unwrap_parens_plain(trimmed)
end

-- Parses a raw localized itemname.quality<q> string (e.g. "[itemname] (Normal quality)" with optional
-- rich colour markup) into { rich = ..., plain = ... }. Falls back to "Q<q>" if empty or unresolved.
function M.parse_quality_label(raw, quality)
    local q_num = type(quality) == "number" and quality or 0
    local fallback = "Q" .. tostring(q_num)
    if type(raw) ~= "string" or raw == "" then
        return { rich = fallback, plain = fallback, }
    end
    -- Strip [itemname] case-insensitively.
    local cleaned = raw:gsub("%[[Ii][Tt][Ee][Mm][Nn][Aa][Mm][Ee]%]", "")
    cleaned = trim(cleaned)
    local rich = unwrap_parens_rich(cleaned)
    local plain = unwrap_parens_plain(M.strip_rich_tags(rich))
    if plain == "" then
        return { rich = fallback, plain = fallback, }
    end
    return { rich = rich, plain = plain, }
end

-- Derives shorter quality labels for compact owned-text display without hard-coding English:
-- if 2 or more labels share the same trailing space-separated word (such as "quality" in
-- "Normal quality" / "Good quality" / "Excellent quality"), trims that repeated word.
function M.shorten_quality_labels(plain_labels)
    local suffix_counts = {}
    local suffixes = {}
    for q, label in pairs(plain_labels) do
        if type(label) == "string" then
            local head, tail = label:match("^(.-)%s+(%S+)$")
            if head ~= nil and head ~= "" and tail ~= nil then
                local key = tail:lower()
                suffix_counts[key] = (suffix_counts[key] or 0) + 1
                suffixes[q] = { head = trim(head), key = key, }
            end
        end
    end
    local shared_key, shared_count = nil, 1
    for key, count in pairs(suffix_counts) do
        if count > shared_count then
            shared_key = key
            shared_count = count
        end
    end
    local out = {}
    for q, label in pairs(plain_labels) do
        local info = suffixes[q]
        if shared_key ~= nil and info ~= nil and info.key == shared_key then
            out[q] = info.head
        else
            out[q] = label
        end
    end
    return out
end

-- Quality grouping --------------------------------------------------------------------------------

function M.sorted_qualities(counts_by_q)
    local list = {}
    if counts_by_q == nil then return list end
    for q, count in pairs(counts_by_q) do
        if type(q) == "number" and type(count) == "number" and count > 0 then
            list[#list + 1] = q
        end
    end
    table.sort(list)
    return list
end

function M.has_multiple_qualities(counts_by_q)
    return #M.sorted_qualities(counts_by_q) >= 2
end

-- Groups item records { item, id, prefab_id, quality, condition_pct, condition } by prefab_id.
function M.group_items_by_prefab(items)
    local by_prefab = {}
    if items == nil then return by_prefab end
    for _, rec in ipairs(items) do
        local pid = rec.prefab_id
        if pid ~= nil then
            local group = by_prefab[pid]
            if group == nil then
                group = { count_by_q = {}, total = 0, records = {}, }
                by_prefab[pid] = group
            end
            local q = rec.quality or 0
            group.count_by_q[q] = (group.count_by_q[q] or 0) + 1
            group.total = group.total + 1
            group.records[#group.records + 1] = rec
        end
    end
    return by_prefab
end

-- Choice state (keyed by tab_key -> store_id -> prefab_id -> { [q] = count })
-- and multiplayer recently-sold ID memory (keyed by item id -> timestamp in seconds) --------------

function M.new_state()
    return {
        choices = {},
        recently_sold = {},
    }
end

function M.reset_choices(state)
    state.choices = {}
end

function M.reset_recently_sold(state)
    state.recently_sold = {}
end

function M.record_recently_sold(state, ids, now)
    if state == nil or ids == nil or type(now) ~= "number" then return end
    local recent = state.recently_sold
    if recent == nil then
        recent = {}
        state.recently_sold = recent
    end
    for _, id in ipairs(ids) do
        if id ~= nil and id ~= 0 then
            recent[id] = now
        end
    end
end

function M.prune_recently_sold(state, now, ttl)
    if state == nil or state.recently_sold == nil or type(now) ~= "number" then return end
    local window = ttl or M.RECENT_SOLD_TTL
    local expired = {}
    for id, ts in pairs(state.recently_sold) do
        if type(ts) ~= "number" or (now - ts) >= window then
            expired[#expired + 1] = id
        end
    end
    for _, id in ipairs(expired) do
        state.recently_sold[id] = nil
    end
end

function M.get_active_recently_sold(state, now, ttl)
    M.prune_recently_sold(state, now, ttl)
    return (state and state.recently_sold) or {}
end

function M.filter_recently_sold(records, active_recent)
    if records == nil then return {} end
    if active_recent == nil or next(active_recent) == nil then
        return records
    end
    local out = {}
    for _, rec in ipairs(records) do
        local id = rec.id
        if id == nil or id == 0 or not active_recent[id] then
            out[#out + 1] = rec
        end
    end
    return out
end

function M.get_choice(state, tab_key, store_id, prefab_id)
    local by_tab = state.choices[tab_key]
    if by_tab == nil then return nil end
    local by_store = by_tab[store_id]
    if by_store == nil then return nil end
    return by_store[prefab_id]
end

function M.get_choices_for_tab_store(state, tab_key, store_id)
    local by_tab = state.choices[tab_key]
    if by_tab == nil then return nil end
    return by_tab[store_id]
end

function M.drop_choice(state, tab_key, store_id, prefab_id)
    local by_tab = state.choices[tab_key]
    if by_tab == nil then return end
    local by_store = by_tab[store_id]
    if by_store == nil then return end
    by_store[prefab_id] = nil
    if next(by_store) == nil then
        by_tab[store_id] = nil
        if next(by_tab) == nil then
            state.choices[tab_key] = nil
        end
    end
end

function M.set_choice(state, tab_key, store_id, prefab_id, choice)
    if choice == nil or sum_counts(choice) <= 0 then
        M.drop_choice(state, tab_key, store_id, prefab_id)
        return
    end
    local by_tab = state.choices[tab_key]
    if by_tab == nil then
        by_tab = {}
        state.choices[tab_key] = by_tab
    end
    local by_store = by_tab[store_id]
    if by_store == nil then
        by_store = {}
        by_tab[store_id] = by_store
    end
    by_store[prefab_id] = copy_counts(choice)
end

-- Drops any stored choices for (tab_key, store_id) whose crate quantity is 0 or absent.
function M.drop_choices_not_in_crate(state, tab_key, store_id, crate_quantities)
    local by_store = M.get_choices_for_tab_store(state, tab_key, store_id)
    if by_store == nil then return end
    local to_drop = {}
    for prefab_id in pairs(by_store) do
        local qty = crate_quantities and crate_quantities[prefab_id] or 0
        if qty <= 0 then
            to_drop[#to_drop + 1] = prefab_id
        end
    end
    for _, prefab_id in ipairs(to_drop) do
        M.drop_choice(state, tab_key, store_id, prefab_id)
    end
end

-- Reconciliation (B4) -----------------------------------------------------------------------------

-- Reconciles prev_choice to match vanilla crate_qty given available_by_q.
-- * crate_qty <= 0 drops the choice (returns nil).
-- * Each quality is clamped to available_by_q[q] (handles vanishing items).
-- * Increases take the lowest quality still free first.
-- * Decreases drop the highest quality first.
function M.reconcile_choice(available_by_q, prev_choice, crate_qty)
    if crate_qty == nil or crate_qty <= 0 then
        return nil
    end
    local qualities = M.sorted_qualities(available_by_q)
    if #qualities == 0 then
        return nil
    end

    local chosen = {}
    local total = 0
    for _, q in ipairs(qualities) do
        local avail = available_by_q[q]
        local prev = (prev_choice and prev_choice[q]) or 0
        if prev < 0 then prev = 0 end
        local clamped = math.min(prev, avail)
        chosen[q] = clamped
        total = total + clamped
    end

    if total < crate_qty then
        local need = crate_qty - total
        for _, q in ipairs(qualities) do
            local free = available_by_q[q] - chosen[q]
            if free > 0 then
                local take = math.min(free, need)
                chosen[q] = chosen[q] + take
                total = total + take
                need = need - take
                if need <= 0 then break end
            end
        end
    elseif total > crate_qty then
        local excess = total - crate_qty
        for i = #qualities, 1, -1 do
            local q = qualities[i]
            local cur = chosen[q]
            if cur > 0 then
                local drop = math.min(cur, excess)
                chosen[q] = cur - drop
                total = total - drop
                excess = excess - drop
                if excess <= 0 then break end
            end
        end
    end

    if total <= 0 then
        return nil
    end
    return copy_counts(chosen)
end

-- Evaluates a +1 / -1 step on a single quality line against the current reconciled choice.
-- Returns (allowed, next_choice). next_choice is nil when the resulting total is 0.
function M.step_choice(available_by_q, prev_choice, crate_qty, quality, delta)
    if delta ~= 1 and delta ~= -1 then
        return false, prev_choice
    end
    local avail_q = (available_by_q and available_by_q[quality]) or 0
    local current = M.reconcile_choice(available_by_q, prev_choice, crate_qty) or {}
    local cur_q = current[quality] or 0

    if delta == 1 then
        if cur_q >= avail_q then
            return false, current
        end
        current[quality] = cur_q + 1
        return true, copy_counts(current)
    end

    -- delta == -1
    if cur_q <= 0 then
        return false, current
    end
    current[quality] = cur_q - 1
    if sum_counts(current) <= 0 then
        return true, nil
    end
    return true, copy_counts(current)
end

-- Sale selection and ordering (B5, F2, F4, S2) ----------------------------------------------------

local function compare_condition_asc(a, b)
    local a_pct = a.condition_pct or 100
    local b_pct = b.condition_pct or 100
    if a_pct ~= b_pct then return a_pct < b_pct end
    local a_cond = a.condition or a_pct
    local b_cond = b.condition or b_pct
    if a_cond ~= b_cond then return a_cond < b_cond end
    return (a.id or 0) < (b.id or 0)
end

-- Orders vanilla-sellable item records for a sale.
-- * items: array of { item, id, prefab_id, quality, condition_pct, condition }
-- * target_quantities: map { [prefab_id] = qty } for prefabs in itemsToSell
-- * choices_for_tab_store: map { [prefab_id] = { [q] = count } } (may be nil)
-- Never excludes items by prior SoldItems/SoldEntities (F1/F2); only skips a duplicate non-zero ID
-- appearing twice within the same call so the same ID never enters two SoldItems of one sale (F4).
-- Returns:
--   reordered_items: array of rec.item (chosen items first for each sold prefab, lowest condition
--     first within each quality, followed by all remaining items)
--   chosen_by_prefab: map { [prefab_id] = { rec, ... } } of chosen candidates in pick order (for S2)
function M.order_items_for_sale(items, target_quantities, choices_for_tab_store)
    local seen_ids = {}
    local grouped_sold = {}
    local sold_order = {}
    local other_items = {}

    for _, rec in ipairs(items or {}) do
        local id = rec.id
        local is_duplicate = id ~= nil and id ~= 0 and seen_ids[id]
        if not is_duplicate then
            if id ~= nil and id ~= 0 then
                seen_ids[id] = true
            end
            local pid = rec.prefab_id
            local target_qty = target_quantities and pid ~= nil and target_quantities[pid] or 0
            if target_qty > 0 then
                local bucket = grouped_sold[pid]
                if bucket == nil then
                    bucket = {}
                    grouped_sold[pid] = bucket
                    sold_order[#sold_order + 1] = pid
                end
                bucket[#bucket + 1] = rec
            else
                other_items[#other_items + 1] = rec.item
            end
        end
    end

    local reordered = {}
    local chosen_by_prefab = {}

    for _, pid in ipairs(sold_order) do
        local records = grouped_sold[pid]
        local by_q = {}
        local count_by_q = {}
        for _, rec in ipairs(records) do
            local q = rec.quality or 0
            local list = by_q[q]
            if list == nil then
                list = {}
                by_q[q] = list
            end
            list[#list + 1] = rec
            count_by_q[q] = (count_by_q[q] or 0) + 1
        end

        local qualities = M.sorted_qualities(count_by_q)
        for _, q in ipairs(qualities) do
            table.sort(by_q[q], compare_condition_asc)
        end

        local target_qty = math.min(target_quantities[pid] or 0, #records)
        local prev_choice = choices_for_tab_store and choices_for_tab_store[pid] or nil
        local choice = M.reconcile_choice(count_by_q, prev_choice, target_qty) or {}

        local chosen_list = {}
        local rest_list = {}
        for _, q in ipairs(qualities) do
            local want = choice[q] or 0
            local list = by_q[q]
            for i, rec in ipairs(list) do
                if i <= want then
                    chosen_list[#chosen_list + 1] = rec
                else
                    rest_list[#rest_list + 1] = rec
                end
            end
        end

        chosen_by_prefab[pid] = chosen_list
        for _, rec in ipairs(chosen_list) do
            reordered[#reordered + 1] = rec.item
        end
        for _, rec in ipairs(rest_list) do
            reordered[#reordered + 1] = rec.item
        end
    end

    for _, item in ipairs(other_items) do
        reordered[#reordered + 1] = item
    end

    return reordered, chosen_by_prefab
end

-- Computes safe SoldItem.SetItemId + SoldEntity.SetItem assignments for newly added MP SellSub
-- entries (F3, F4, S2). Never assigns a duplicate ID within the sale or any ID in already_used_ids.
-- Leaves entries unassigned (ID stays 0, vanilla behaviour) if no valid item or matching SoldEntity
-- is available.
function M.assign_mp_sub_sold_entries(new_sold_items, new_sold_entities, candidates_by_prefab, already_used_ids)
    local used = {}
    if already_used_ids ~= nil then
        for id, flag in pairs(already_used_ids) do
            if flag then used[id] = true end
        end
    end
    for _, si in ipairs(new_sold_items or {}) do
        if si ~= nil and si.id ~= nil and si.id ~= 0 then
            used[si.id] = true
        end
    end

    local next_index = {}
    local matched_entity = {}
    local assignments = {}

    for _, si in ipairs(new_sold_items or {}) do
        if si.origin_is_sub and si.id == 0 and not si.removed and si.prefab_id ~= nil then
            -- Find the first unmatched new SoldEntity for this prefab whose Item is still nil.
            local entity_idx = nil
            for i, se in ipairs(new_sold_entities or {}) do
                if not matched_entity[i] and not se.has_item and se.prefab_id == si.prefab_id then
                    entity_idx = i
                    break
                end
            end

            if entity_idx ~= nil then
                local candidates = candidates_by_prefab and candidates_by_prefab[si.prefab_id]
                if candidates ~= nil then
                    local idx = next_index[si.prefab_id] or 1
                    local picked = nil
                    while idx <= #candidates do
                        local cand = candidates[idx]
                        idx = idx + 1
                        if cand ~= nil and cand.id ~= nil and cand.id ~= 0
                            and not cand.removed and not used[cand.id] then
                            picked = cand
                            break
                        end
                    end
                    next_index[si.prefab_id] = idx

                    if picked ~= nil then
                        used[picked.id] = true
                        matched_entity[entity_idx] = true
                        assignments[#assignments + 1] = {
                            sold_item = si.ref,
                            sold_entity = new_sold_entities[entity_idx].ref,
                            item = picked.item,
                            id = picked.id,
                        }
                    end
                end
            end
        end
    end

    return assignments
end

-- Owned text split formatting (B6) ----------------------------------------------------------------

-- Formats the owned label text when at least one owned copy is above Normal quality.
-- * base_text: vanilla owned text (e.g. "Owned: 7" or "Owned: 5/7")
-- * vanilla_total: vanilla OwnedItems[prefab].Total
-- * high_counts: map { [q] = count } for q >= 1 (Normal is derived as vanilla_total - sum_high)
-- * short_labels: map { [q] = short localized label } (e.g. "Normal", "Good", "Masterwork")
-- * fits_fn: optional function(text) -> boolean returning true if text fits in the row width
-- Returns nil if no owned copy is above Normal (leave vanilla text untouched), otherwise:
--   { display = string, breakdown = string (every quality, for the tooltip), fits = boolean }
function M.format_owned_split(base_text, vanilla_total, high_counts, short_labels, fits_fn)
    if type(base_text) ~= "string" or base_text == "" then return nil end
    if type(vanilla_total) ~= "number" or vanilla_total <= 0 then return nil end
    if high_counts == nil then return nil end

    local high_qualities = {}
    for q, count in pairs(high_counts) do
        if type(q) == "number" and q >= 1 and type(count) == "number" and count > 0 then
            high_qualities[#high_qualities + 1] = q
        end
    end
    if #high_qualities == 0 then
        return nil
    end
    table.sort(high_qualities)

    -- Clamp higher-quality counts so they never exceed vanilla_total and always sum to vanilla_total.
    local clamped_high = {}
    local remaining = vanilla_total
    local sum_high = 0
    for _, q in ipairs(high_qualities) do
        local take = math.min(high_counts[q], remaining)
        if take > 0 then
            clamped_high[q] = take
            sum_high = sum_high + take
            remaining = remaining - take
        end
    end
    if sum_high <= 0 then
        return nil
    end

    local normal_count = vanilla_total - sum_high
    local entries = {}
    if normal_count > 0 then
        entries[#entries + 1] = { q = 0, count = normal_count, }
    end
    for _, q in ipairs(high_qualities) do
        if clamped_high[q] ~= nil and clamped_high[q] > 0 then
            entries[#entries + 1] = { q = q, count = clamped_high[q], }
        end
    end

    local named_parts = {}
    local higher_parts = {} -- without Normal, which the total already implies
    for _, entry in ipairs(entries) do
        local label = (short_labels and short_labels[entry.q]) or ("Q" .. tostring(entry.q))
        local part = tostring(entry.count) .. " " .. label
        named_parts[#named_parts + 1] = part
        if entry.q > 0 then
            higher_parts[#higher_parts + 1] = part
        end
    end

    local breakdown = table.concat(named_parts, ", ")
    local full_text = base_text .. " (" .. breakdown .. ")"
    if fits_fn == nil or fits_fn(full_text) then
        return { display = full_text, breakdown = breakdown, fits = true, }
    end

    -- Too wide: leave Normal out. If that is still too wide, the UI layer limits it cleanly.
    local compact_text = base_text .. " (" .. table.concat(higher_parts, ", ") .. ")"
    return { display = compact_text, breakdown = breakdown, fits = fits_fn(compact_text) == true, }
end

return M
