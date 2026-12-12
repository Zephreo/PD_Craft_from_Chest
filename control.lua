local SHORTCUT_NAME = "pd-craft-from-chest-toggle"

local GUI_ROOT_NAME = "pd_cfc_root"
local GUI_TITLEBAR_NAME = "pd_cfc_titlebar"
local GUI_SEARCH_NAME = "pd_cfc_search"
local GUI_TABS_HOLDER_NAME = "pd_cfc_tabs_holder"
local GUI_TABSTRIP_NAME = "pd_cfc_tabstrip"
local GUI_PAGES_NAME = "pd_cfc_pages"
local GUI_DETAIL_FLOW_NAME = "pd_cfc_detail"
local GUI_STATUS_LABEL_NAME = "pd_cfc_status"
local GUI_REFRESH_BTN_NAME = "pd_cfc_refresh"
local GUI_ENABLED_LABEL_NAME = "pd_cfc_enabled_label"
local GUI_CUSTOM_AMOUNT_NAME = "pd_cfc_custom_amount"
local GUI_JOB_SCROLL_NAME = "pd_cfc_job_scroll"
GUI_QUEUE_SCROLL_NAME = "pd_cfc_queue_scroll"
GUI_CURRENT_ROW_NAME = "pd_cfc_current_row"
local GUI_CANCEL_JOB_BTN_NAME = "pd_cfc_cancel_job"
local GUI_RESET_STATE_BTN_NAME = "pd_cfc_reset_state"

local GUI_CRAFT_BTN_PREFIX = "pd_cfc_craft__"

-- Refresh UI counts at most once per this many ticks while open.
local REFRESH_TICKS = 30

-- Clamp to avoid silly/overflow values.
local MAX_CRAFT_BATCH = 100000
local simulate_requirements
local compute_total_raw -- forward declaration (defined later)

local build_best_item_recipe_map -- forward declaration (defined later)
local function get_pdata(player_index)
  storage.pd_cfc = storage.pd_cfc or {}
  storage.pd_cfc.players = storage.pd_cfc.players or {}
  local pdata = storage.pd_cfc.players[player_index]
  if not pdata then
    pdata = {
      enabled = false,
      selected_recipe = nil,
      last_filter = "",
      last_refresh_tick = 0,
      last_tab_name = "",
      last_job_panel_tick = 0,
      craft_job = nil,
      job_queue = {}
    }
    storage.pd_cfc.players[player_index] = pdata
  end

  -- Backward/forward compatibility defaults
  pdata.job_queue = pdata.job_queue or {}
  pdata.last_job_panel_tick = pdata.last_job_panel_tick or 0

  return pdata
end


local function can_start_crafting_now(player)
  -- In map/remote/zoom view the engine can refuse starting NEW crafts via Lua.
  -- We pause starting the NEXT step until the player is back in normal game view.
  if not (player and player.valid) then return false end
  if player.render_mode and player.render_mode ~= defines.render_mode.game then
    return false
  end
  return true
end


local function pause_job_map_view(pdata)
  if pdata then
    pdata.paused_reason = 'map_view'
    pdata.pause_until_render_mode_game = true
  end
end

local function has_character(player)
  return player and player.valid and player.character and player.character.valid
end

local function get_logistic_network(player)
  -- Prefer the character's logistic network (tied to the physical character, not the map camera).
  -- When PD jobs are running, use a saved "network anchor" position captured when the job started
  -- to avoid map/remote-view camera movement stalling logistics checks.
  if not (player and player.valid) then return nil end

  local candidates = {}
  local pdata = get_pdata(player.index)

  if player.character and player.character.valid then
    local ln = player.character.logistic_network
    if ln and ln.valid then table.insert(candidates, ln) end
  end

  -- Choose a surface and position that represent the physical character.
  local surf = nil
  local pos = nil

  if player.character and player.character.valid then
    surf = player.character.surface
    pos = player.character.position
  else
    -- Fall back to last-known character location (never use player.position; it can be map camera).
    if pdata and pdata.last_char_surface_name and game.surfaces[pdata.last_char_surface_name] then
      surf = game.surfaces[pdata.last_char_surface_name]
    else
      surf = player.surface
    end
    pos = pdata and pdata.last_char_position or nil
  end

  -- If we have an anchor (captured at job start), prefer it when a job is active.
  if pdata and pdata.craft_job and pdata.network_anchor_pos and pdata.network_anchor_surface_name then
    local s = game.surfaces[pdata.network_anchor_surface_name]
    if s and s.valid then
      surf = s
      pos = pdata.network_anchor_pos
    end
  end

  if surf and surf.valid and pos then
    local ok, ln = pcall(function()
      return surf.find_logistic_network_by_position(pos, player.force)
    end)
    if ok and ln and ln.valid then table.insert(candidates, ln) end
  end

  if #candidates == 0 then return nil end
  if #candidates == 1 then return candidates[1] end

  -- Pick the candidate with the most contents (robust across some builds).
  local best = candidates[1]
  local best_total = -1
  for _, ln in ipairs(candidates) do
    local total = 0
    local ok, contents = pcall(function() return ln.get_contents() end)
    if ok and contents then
      for k, v in pairs(contents) do
        local c = 0
        if type(k) == "number" and type(v) == "table" then
          c = v.count or v.amount or v[2] or 0
        else
          c = v or 0
        end
        if type(c) == "number" and c > 0 then total = total + c end
      end
    end
    if total > best_total then
      best_total = total
      best = ln
    end
  end

  return best
end

local function destroy_gui(player)
  local root = player.gui.screen[GUI_ROOT_NAME]
  if root and root.valid then
    root.destroy()
  end
end

-- GUI lookup: root[name] only checks direct children. Our UI is nested.
local function gui_find_by_name(root, wanted_name)
  if not (root and root.valid) then return nil end
  if root.name == wanted_name then return root end

  local stack = { root }
  while #stack > 0 do
    local el = stack[#stack]
    stack[#stack] = nil

    if el and el.valid then
      if el.name == wanted_name then return el end
      local children = el.children
      if children then
        for _, c in pairs(children) do
          if c and c.valid then
            stack[#stack + 1] = c
          end
        end
      end
    end
  end
  return nil
end

local function set_status(player, text_key, extra)
  local root = player.gui.screen[GUI_ROOT_NAME]
  if not (root and root.valid) then return end
  local status = gui_find_by_name(root, GUI_STATUS_LABEL_NAME)
  if status and status.valid then
    if extra ~= nil then
      status.caption = {"", {"pd-craft-from-chest." .. text_key}, " ", extra}
    else
      status.caption = {"pd-craft-from-chest." .. text_key}
    end
  end
end

local function item_id_key(id)
  -- Normalize ItemWithQualityID to a stable string key.
  if id == nil then return "nil|normal" end
  local t = type(id)
  if t == "string" then return id .. "|normal" end
  if t == "number" then
    -- Some get_contents() variants return an array; numbers should never reach here in normal flow,
    -- but guard to avoid hard crashes.
    return tostring(id) .. "|normal"
  end
  -- table: {name=..., quality=...} or {"name","quality"} or {"name", count} (we only use [1] as name)
  local n = id.name or id[1]
  local q = id.quality or id[2] or "normal"
  return tostring(n) .. "|" .. tostring(q)
end

-- get_contents() may return either a map (key=id, value=count) or an array of {name=, count=} entries.
local function add_supply_from_contents(supply, contents)
  if not contents then return end
  for k, v in pairs(contents) do
    if type(k) == "number" and type(v) == "table" then
      local name = v.name or v[1]
      local count = v.count or v.amount or v[2] or 0
      if name and count and count > 0 then
        local id = { name = name }
        if v.quality ~= nil then id.quality = v.quality end
        local key = item_id_key(id)
        supply[key] = (supply[key] or 0) + count
      end
    else
      local id = k
      local count = v or 0
      if count and count > 0 then
        local key = item_id_key(id)
        supply[key] = (supply[key] or 0) + count
      end
    end
  end
end


local function add_supply_name_from_contents(supply, contents)
  if not contents then return end
  for k, v in pairs(contents) do
    if type(k) == "number" and type(v) == "table" then
      local name = v.name or v[1]
      local count = v.count or v.amount or v[2] or 0
      if name and count and count > 0 then
        supply[name] = (supply[name] or 0) + count
      end
    else
      local id = k
      local count = v or 0
      local name = nil
      if type(id) == "string" then name = id
      elseif type(id) == "table" then name = id.name or id[1] end
      if name and count and count > 0 then
        supply[name] = (supply[name] or 0) + count
      end
    end
  end
end


local function normalize_item_with_quality(x)
  local name = x.name or x[1]
  local quality = x.quality
  local out = { name = name }
  if quality ~= nil then out.quality = quality end
  return out
end

local function inventory_count(player, item_with_quality)
  -- Inventory only (character inventories), including trash inventory.
  -- Some Factorio builds do not include trash inventory in player.get_item_count(), so we sum explicitly.
  local total = 0
  local inv = player.get_main_inventory()
  if inv and inv.valid then
    total = total + (inv.get_item_count(item_with_quality) or 0)
  end
  local trash = player.get_inventory(defines.inventory.character_trash)
  if trash and trash.valid then
    total = total + (trash.get_item_count(item_with_quality) or 0)
  end
  return total
end

local function get_net_counts_cached(player)
  local pdata = get_pdata(player.index)
  local tick = game and game.tick or 0
  if pdata._pd_cfc_net_counts_tick == tick and pdata._pd_cfc_net_counts then
    return pdata._pd_cfc_net_counts
  end

  local counts = {}
  local ln = get_logistic_network(player)
  if ln and ln.valid then
    local ok, contents = pcall(function() return ln.get_contents() end)
    if ok and contents then
      for k, v in pairs(contents) do
        local name = nil
        local count = 0

        if type(k) == "number" and type(v) == "table" then
          name = v.name or v[1]
          count = v.count or v.amount or v[2] or 0
        else
          if type(k) == "string" then
            name = k
            count = v or 0
          elseif type(k) == "table" then
            name = k.name or k[1]
            count = v or 0
          else
            local okn, n = pcall(function() return k.name end)
            if okn then
              name = n
              count = v or 0
            end
          end
        end

        if name and type(count) == "number" and count > 0 then
          counts[name] = (counts[name] or 0) + count
        end
      end
    end
  end

  pdata._pd_cfc_net_counts_tick = tick
  pdata._pd_cfc_net_counts = counts
  return counts
end

local function inventory_count(player, item_with_quality)
  -- Inventory only (character inventories), including trash inventory.
  -- Some Factorio builds do not include trash inventory in player.get_item_count(), so we sum explicitly.
  local total = 0
  local inv = player.get_main_inventory()
  if inv and inv.valid then
    total = total + (inv.get_item_count(item_with_quality) or 0)
  end
  local trash = player.get_inventory(defines.inventory.character_trash)
  if trash and trash.valid then
    total = total + (trash.get_item_count(item_with_quality) or 0)
  end
  return total
end

local function network_count(player, item_with_quality)
  -- Network-only (logistic network inventories/robots), by item name. Quality is ignored for network totals in this UI.
  local name = (type(item_with_quality) == "string") and item_with_quality or (item_with_quality and item_with_quality.name)
  if not name then return 0 end
  local counts = get_net_counts_cached(player)
  return counts[name] or 0
end

local function get_player_crafting_categories(player)
  local pdata = get_pdata(player.index)
  if pdata._pd_cfc_crafting_categories then
    return pdata._pd_cfc_crafting_categories, pdata._pd_cfc_crafting_category_set
  end

  local list = {}
  local set = {}

  if player and player.valid and player.character and player.character.valid then
    local cats = player.character.prototype and player.character.prototype.crafting_categories or nil
    if cats then
      for k, v in pairs(cats) do
        local c
        if type(k) == "string" then
          c = k
        elseif type(v) == "string" then
          c = v
        end
        if c and not set[c] then
          set[c] = true
          table.insert(list, c)
        end
      end
    end
  end

  if #list == 0 then
    set["crafting"] = true
    table.insert(list, "crafting")
  end

  pdata._pd_cfc_crafting_categories = list
  pdata._pd_cfc_crafting_category_set = set
  return list, set
end

local function recipe_has_category(recipe, category)
  if type(recipe.has_category) == "function" then
    return recipe.has_category(category)
  end

  local proto = recipe.prototype
  local primary = recipe.category or (proto and proto.category) or "crafting"
  if primary == category then return true end

  local add = proto and proto.additional_categories
  if add then
    if add[category] then return true end
    for k, v in pairs(add) do
      if k == category or v == category then return true end
    end
  end
  return false
end

local function is_recipe_craftable_by_player(player, recipe)
  if not (player and player.valid and recipe and recipe.valid) then return false end
  if recipe.enabled == false then return false end
  if recipe.hidden == true then return false end
  local proto = recipe.prototype
  if proto and proto.hidden == true then return false end

  local cats = get_player_crafting_categories(player)
  for _, c in pairs(cats) do
    if recipe_has_category(recipe, c) then
      return true
    end
  end
  return false
end

local function recipe_has_fluids(recipe)
  -- Ingredients
  for _, ing in pairs(recipe.ingredients) do
    local t = ing.type or "item"
    if t ~= "item" then return true end
  end
  -- Products
  for _, p in pairs(recipe.products) do
    local t = p.type or "item"
    if t ~= "item" then return true end
  end
  return false
end

local function recipe_produces_fluids(recipe)
  -- Products only (kept separate for clearer status messages)
  for _, p in pairs(recipe.products) do
    local t = p.type or "item"
    if t ~= "item" then return true end
  end
  return false
end

local function recipe_has_random_or_variable_products(recipe)
  -- If a recipe can output variable amounts or probabilistic products,
  -- we don't attempt to simulate/consume it because it is prone to
  -- multiplayer desync and makes "total raw" ambiguous.
  for _, p in pairs(recipe.products) do
    -- Array-style: {"name", amount}
    local prob = p.probability
    local amin = p.amount_min
    local amax = p.amount_max
    if prob and prob ~= 1 then return true end
    if amin or amax then return true end
  end
  return false
end

-- Resolve a recipe's primary product item sprite for UI (safe fallback).
local function recipe_primary_item_sprite(recipe)
  if not (recipe and recipe.valid) then return "utility/questionmark" end

  local function safe_get(obj, key)
    if not obj then return nil end
    local ok, v = pcall(function() return obj[key] end)
    if ok then return v end
    return nil
  end

  -- Prefer main_product if the API provides it (some builds do not).
  local mp = safe_get(recipe, "main_product")
  if not mp then
    local proto = safe_get(recipe, "prototype")
    mp = safe_get(proto, "main_product")
  end
  if mp then
    local t = mp.type or mp[1]
    local name = mp.name or mp[2]
    if t == "item" and name then
      return "item/" .. name
    end
  end

  -- Otherwise, pick first item product from products list.
  local prods = safe_get(recipe, "products")
  if not prods then
    local proto = safe_get(recipe, "prototype")
    prods = safe_get(proto, "products")
  end
  if prods then
    for _, p in pairs(prods) do
      local t = p.type or p[1] or "item"
      local name = p.name or p[2]
      if t == "item" and name then
        return "item/" .. name
      end
    end
  end

  return "utility/questionmark"
end

-- Backwards-compatible alias used by some builds.
local recipe_item_sprite = recipe_primary_item_sprite


local function sorted_item_ingredients(recipe)
  local out = {}
  for _, ing in pairs(recipe.ingredients) do
    local t = ing.type or "item"
    if t == "item" then
      local item = normalize_item_with_quality(ing)
      local amount = ing.amount or ing[2]
      table.insert(out, { item = item, amount = amount })
    end
  end
  table.sort(out, function(a,b)
    return item_id_key(a.item) < item_id_key(b.item)
  end)
  return out
end

local function compute_direct_upper_bound(player, recipe)
  -- Upper bound ignoring intermediate crafting (safe for binary search).
  local ings = sorted_item_ingredients(recipe)
  if #ings == 0 then return MAX_CRAFT_BATCH end
  local ln = get_logistic_network(player)
  local min_count = MAX_CRAFT_BATCH
  for _, ing in ipairs(ings) do
    local need = ing.amount
    if need and need > 0 then
      local have = (player.get_item_count(ing.item) or 0) + (ln and ln.get_item_count(ing.item) or 0)
      local possible = math.floor(have / need)
      if possible < min_count then min_count = possible end
      if min_count <= 0 then return 0 end
    end
  end
  if min_count > MAX_CRAFT_BATCH then min_count = MAX_CRAFT_BATCH end
  return min_count
end

local function compute_craftable_count(player, recipe)
  if not is_recipe_craftable_by_player(player, recipe) then return 0 end
  if recipe_has_fluids(recipe) then return 0 end

  -- Upper bound with intermediate crafting:
  -- use the expanded "total raw" requirements for a single craft and
  -- compute how many crafts are possible from (inventory + logistic network)
  -- of those raw items. This avoids a false 0 when the recipe needs
  -- intermediates (e.g. electronic circuits need copper cable).
  local raw_map = compute_total_raw(player, recipe.name, 1)
  local ub = MAX_CRAFT_BATCH
  local any_raw = false
  local ln = get_logistic_network(player)
  for _, e in pairs(raw_map or {}) do
    if e and e.id and e.count and e.count > 0 then
      any_raw = true
      local have = (player.get_item_count(e.id) or 0) + (ln and ln.get_item_count(e.id) or 0)
      local possible = math.floor(have / e.count)
      if possible < ub then ub = possible end
      if ub <= 0 then return 0 end
    end
  end
  if not any_raw then
    -- No ingredients / no raw computed: fall back to direct ingredient bound.
    ub = compute_direct_upper_bound(player, recipe)
  end
  if ub > MAX_CRAFT_BATCH then ub = MAX_CRAFT_BATCH end
  if ub <= 0 then return 0 end
  local rname = recipe.name

  local lo, hi = 0, ub
  while lo < hi do
    local mid = math.floor((lo + hi + 1) / 2)
    local ok, _ = simulate_requirements(player, rname, mid, false)
    if ok then
      lo = mid
    else
      hi = mid - 1
    end
  end
  return lo
end

local function clamp_count(n)
  if n < 1 then return 1 end
  if n > MAX_CRAFT_BATCH then return MAX_CRAFT_BATCH end
  return n
end


local function pd_cfc_get_manual_crafting_speed(player)
  -- Base manual crafting speed is 1. Modifiers are additive in Factorio.
  -- LuaPlayer has character_crafting_speed_modifier and force.manual_crafting_speed_modifier.
  if not (player and player.valid) then return 1 end
  local force_mod = 0
  if player.force and player.force.valid and player.force.manual_crafting_speed_modifier then
    force_mod = player.force.manual_crafting_speed_modifier
  end
  local char_mod = 0
  if player.character_crafting_speed_modifier then
    char_mod = player.character_crafting_speed_modifier
  end
  local speed = 1 + force_mod + char_mod
  if speed <= 0 then speed = 0.0001 end
  return speed
end


local function format_seconds(sec)
  if not sec or sec < 0 then sec = 0 end
  if sec < 10 then
    return string.format("%.1fs", sec)
  end
  return string.format("%.0fs", sec)
end

compute_total_raw = function(player, recipe_name, craft_count)
  craft_count = clamp_count(craft_count)
  local recipe = player.force.recipes[recipe_name]
  if not (recipe and recipe.valid) then return {}, 0 end
  if recipe_has_fluids(recipe) then return {}, 0 end

  local best_map = build_best_item_recipe_map(player)
  local raw = {} -- key -> {id=<ItemWithQualityID>, count=<number>}

  local total_energy = 0
  local in_stack = {}

  local function add_raw(id, count)
    if not id or not count or count <= 0 then return end
    local key = item_id_key(id)
    local e = raw[key]
    if e then
      e.count = e.count + count
    else
      raw[key] = { id = normalize_item_with_quality(id), count = count }
    end
  end

  local function id_quality(id)
    if type(id) == "string" then return nil end
    return id.quality or id[2]
  end

  local function expand_recipe(rname, crafts)
    local r = player.force.recipes[rname]
    if not (r and r.valid) then return false end
    if r.enabled == false or r.hidden == true then return false end
    if not is_recipe_craftable_by_player(player, r) then return false end
    if recipe_has_fluids(r) then return false end

    local energy = r.energy or (r.prototype and r.prototype.energy) or 0
    total_energy = total_energy + (energy * crafts)

    for _, ing in pairs(r.ingredients) do
      local t = ing.type or "item"
      if t ~= "item" then
        return false
      end
      local ing_id = normalize_item_with_quality(ing)
      local amt = (ing.amount or ing[2] or 0) * crafts
      if amt > 0 then
        local q = id_quality(ing_id)
        if q and q ~= "normal" then
          add_raw(ing_id, amt)
        else
          local best = best_map[ing_id.name]
          if best and not in_stack[best.recipe] then
            in_stack[best.recipe] = true
            local subcrafts = math.ceil(amt / best.out)
            local ok = expand_recipe(best.recipe, subcrafts)
            in_stack[best.recipe] = nil
            if not ok then
              add_raw(ing_id, amt)
            end
          else
            add_raw(ing_id, amt)
          end
        end
      end
    end
    return true
  end

  in_stack[recipe_name] = true
  expand_recipe(recipe_name, craft_count)
  in_stack[recipe_name] = nil

  -- Adjust for player crafting speed like vanilla UI.
  local speed = (player and player.valid and pd_cfc_get_manual_crafting_speed(player)) or 1
  if speed <= 0 then speed = 1 end
  local time_s = total_energy / speed
  return raw, time_s
end

local function build_gui(player, pdata)
  destroy_gui(player)

  local frame = player.gui.screen.add{
    type = "frame",
    name = GUI_ROOT_NAME,
    direction = "vertical",
    caption = ""
  }
  frame.auto_center = true

  -- Make E / Esc close work by setting opened
  player.opened = frame

  local titlebar = frame.add{type="flow", name=GUI_TITLEBAR_NAME, direction="horizontal"}
  titlebar.drag_target = frame
  titlebar.add{type="label", style="frame_title", caption={"pd-craft-from-chest.title"}}
  titlebar.add{type="empty-widget", style="draggable_space_header", ignored_by_interaction=true}.style.horizontally_stretchable = true
  titlebar.add{type="sprite-button", sprite="utility/refresh", name=GUI_REFRESH_BTN_NAME, style="frame_action_button"}
  titlebar.add{type="sprite-button", sprite="utility/close", name="pd_cfc_close", style="frame_action_button"}

  local content = frame.add{type="flow", direction="horizontal"}
  content.style.horizontal_spacing = 12

  local left = content.add{type="flow", direction="vertical"}
  left.style.minimal_width = 620

  local search_flow = left.add{type="flow", direction="horizontal"}
  search_flow.add{type="label", caption={"pd-craft-from-chest.search"}}
  local tf = search_flow.add{type="textfield", name=GUI_SEARCH_NAME, text=pdata.last_filter or ""}
  tf.style.horizontally_stretchable = true

  local holder = left.add{type="flow", name=GUI_TABS_HOLDER_NAME, direction="vertical"}
  holder.style.vertically_stretchable = true
  holder.style.minimal_height = 560
  holder.style.maximal_height = 560
  holder.style.minimal_width = 620

  local right = content.add{type="flow", name=GUI_DETAIL_FLOW_NAME, direction="vertical"}
  right.style.minimal_width = 460
  right.style.vertically_stretchable = true

  right.add{type="label", caption={"pd-craft-from-chest.label_selected"}}
  local sel_flow = right.add{type="flow", name="pd_cfc_selected_flow", direction="horizontal"}
  sel_flow.style.vertical_align = "center"
  sel_flow.add{type="sprite", name="pd_cfc_selected_sprite", sprite="utility/questionmark"}
  sel_flow.add{type="label", name="pd_cfc_selected_label", caption="—", style="heading_2_label"}
  right.add{type="label", name="pd_cfc_selected_counts", caption="", style="caption_label"}

  right.add{type="label", caption={"pd-craft-from-chest.label_can_craft"}, style="heading_2_label"}
  right.add{type="label", name="pd_cfc_can_craft_label", caption="0"}

  right.add{type="label", caption={"pd-craft-from-chest.label_time"}, style="heading_2_label"}
  right.add{type="label", name="pd_cfc_time_label", caption="0"}

  right.add{type="label", caption={"pd-craft-from-chest.label_total_raw"}, style="heading_2_label"}
  local raw_scroll = right.add{type="scroll-pane", name="pd_cfc_raw_scroll", direction="vertical"}
  raw_scroll.style.vertically_stretchable = false
  raw_scroll.style.minimal_height = 140
  raw_scroll.style.maximal_height = 140
  raw_scroll.style.minimal_width = 460

  right.add{type="label", caption={"pd-craft-from-chest.label_ingredients"}, style="heading_2_label"}
  local ing_scroll = right.add{type="scroll-pane", name="pd_cfc_ing_scroll", direction="vertical"}
  ing_scroll.style.vertically_stretchable = true
  ing_scroll.style.minimal_height = 220
  ing_scroll.style.maximal_height = 220
  ing_scroll.style.minimal_width = 460

  local craft_flow = right.add{type="flow", direction="horizontal"}
  craft_flow.add{type="button", name=GUI_CRAFT_BTN_PREFIX .. "1", caption={"pd-craft-from-chest.craft1"}}
  craft_flow.add{type="button", name=GUI_CRAFT_BTN_PREFIX .. "5", caption={"pd-craft-from-chest.craft5"}}
  craft_flow.add{type="button", name=GUI_CRAFT_BTN_PREFIX .. "10", caption={"pd-craft-from-chest.craft10"}}

  local craft_flow2 = right.add{type="flow", direction="horizontal"}
  craft_flow2.add{type="button", name=GUI_CRAFT_BTN_PREFIX .. "100", caption={"pd-craft-from-chest.craft100"}}
  craft_flow2.add{type="button", name=GUI_CRAFT_BTN_PREFIX .. "1000", caption={"pd-craft-from-chest.craft1000"}}
  craft_flow2.add{type="button", name=GUI_CRAFT_BTN_PREFIX .. "max", caption={"pd-craft-from-chest.craft_max"}}

  local craft_flow3 = right.add{type="flow", direction="horizontal"}
  local amt = craft_flow3.add{type="textfield", name=GUI_CUSTOM_AMOUNT_NAME, text=""}
  amt.style.width = 120
  craft_flow3.add{type="button", name=GUI_CRAFT_BTN_PREFIX .. "custom", caption={"pd-craft-from-chest.craft_custom"}}

  right.add{type="line"}

  -- Current PD crafting (single row: icon + name + remaining)
  right.add{type="label", caption={"pd-craft-from-chest.label_current_job"}, style="heading_2_label"}
  local cur_row = right.add{type="flow", name=GUI_CURRENT_ROW_NAME, direction="horizontal"}
  cur_row.style.horizontal_spacing = 8
  cur_row.style.vertical_align = "center"
  cur_row.add{type="sprite", name="pd_cfc_current_sprite", sprite="utility/questionmark"}
  cur_row.add{type="label", name="pd_cfc_current_label", caption={"pd-craft-from-chest.status_idle"}}
  local cur_sp = cur_row.add{type="empty-widget", style="draggable_space", ignored_by_interaction=true}
  cur_sp.style.horizontally_stretchable = true
  cur_row.add{type="label", name="pd_cfc_current_count", caption=""}

  -- PD job queue (multiple PD requests)
  right.add{type="label", caption={"pd-craft-from-chest.pd_queue_title"}, style="heading_2_label"}
  local job_scroll = right.add{type="scroll-pane", name=GUI_JOB_SCROLL_NAME, direction="vertical"}
  job_scroll.style.vertically_stretchable = false
  job_scroll.style.minimal_height = 110
  job_scroll.style.maximal_height = 110
  job_scroll.style.minimal_width = 460

  right.add{type="button", name=GUI_CANCEL_JOB_BTN_NAME, caption={"pd-craft-from-chest.cancel_job"}}
  right.add{type="button", name=GUI_RESET_STATE_BTN_NAME, caption={"pd-craft-from-chest.reset_state"}}

  frame.add{type="line"}

  local bottom = frame.add{type="flow", direction="horizontal"}
  bottom.add{type="label", name=GUI_STATUS_LABEL_NAME, caption={"pd-craft-from-chest.status_idle"}}
  bottom.add{type="empty-widget", style="draggable_space", ignored_by_interaction=true}.style.horizontally_stretchable = true
  bottom.add{type="label", name=GUI_ENABLED_LABEL_NAME, caption=pdata.enabled and {"pd-craft-from-chest.enabled"} or {"pd-craft-from-chest.disabled"}}

end


local function update_job_panel(player, pdata, right_flow)
  if not (player and player.valid and pdata and right_flow and right_flow.valid) then return end

  -- Current PD crafting row
  local cur_row = (right_flow[GUI_CURRENT_ROW_NAME] or gui_find_by_name(right_flow, GUI_CURRENT_ROW_NAME))
  if cur_row and cur_row.valid then
    local cur_sprite = gui_find_by_name(cur_row, "pd_cfc_current_sprite")
    local cur_label  = gui_find_by_name(cur_row, "pd_cfc_current_label")
    local cur_count  = gui_find_by_name(cur_row, "pd_cfc_current_count")
    if cur_sprite and cur_sprite.valid and cur_label and cur_label.valid and cur_count and cur_count.valid then
      if pdata.craft_job and (pdata.craft_job.final_recipe or pdata.craft_job.target_recipe) and ((pdata.craft_job.remaining or 0) > 0 or (pdata.craft_job.final_target or 0) > 0) then
        local rname = pdata.craft_job.final_recipe or pdata.craft_job.target_recipe
        local rr = player.force.recipes[rname]
        cur_sprite.sprite = recipe_primary_item_sprite(rr)
        cur_label.caption = (rr and rr.valid and rr.prototype and rr.prototype.localised_name) or (pdata.craft_job.final_recipe or pdata.craft_job.target_recipe)
        cur_count.caption = {"", "x ", tostring(pdata.craft_job.remaining)}
      else
        cur_sprite.sprite = "utility/questionmark"
        cur_label.caption = {"pd-craft-from-chest.status_idle"}
        cur_count.caption = ""
      end
    end
  end

  -- PD queued jobs list (always accurate)
  local jscroll = (right_flow[GUI_JOB_SCROLL_NAME] or gui_find_by_name(right_flow, GUI_JOB_SCROLL_NAME))
  if jscroll and jscroll.valid then
    jscroll.clear()
    local jq = pdata.job_queue or {}
    if #jq == 0 then
      jscroll.add{type="label", caption={"pd-craft-from-chest.pd_queue_empty"}}
    else
      for i, spec in ipairs(jq) do
        if i > 50 then
          jscroll.add{type="label", caption={"", "... (", tostring(#jq - 50), " more)"}}
          break
        end
        local rname = spec.final_recipe
        local rr = player.force.recipes[rname]
        local spr = recipe_primary_item_sprite(rr)
        local name_cap = (rr and rr.valid and rr.prototype and rr.prototype.localised_name) or (rname or "—")
        local row = jscroll.add{type="flow", direction="horizontal"}
        row.style.horizontal_spacing = 8
        row.style.vertical_align = "center"
        row.add{type="sprite", sprite=spr}
        row.add{type="label", caption=name_cap}
        local spacer = row.add{type="empty-widget", style="draggable_space", ignored_by_interaction=true}
        spacer.style.horizontally_stretchable = true
        row.add{type="label", caption={"", "x ", tostring(spec.final_count or 0)}}
      end
    end
  end
end


local function return_unused_pulled_items(player, pulled)
  if not (pulled and type(pulled) == "table") then return 0, 0 end
  local inv = player.get_main_inventory()
  if not (inv and inv.valid) then return 0, 0 end
  local trash = player.get_inventory(defines.inventory.character_trash)
  local returned = 0
  local leftover = 0
  for name, cnt in pairs(pulled) do
    if cnt and cnt > 0 then
      local in_inv = inv.get_item_count(name)
      local to_move = math.min(in_inv, cnt)
      if to_move > 0 then
        if trash and trash.valid then
          local ins = trash.insert{name=name, count=to_move}
          if ins and ins > 0 then
            inv.remove{name=name, count=ins}
            returned = returned + ins
          end
          if ins < to_move then
            leftover = leftover + (to_move - ins)
          end
        else
          leftover = leftover + to_move
        end
      end
    end
  end
  return returned, leftover
end

local function cancel_pd_craft_job(player, pdata)
  local job = pdata.craft_job
  if not job then
    return false, "status_no_job"
  end

  -- Cancel any queued crafts for the CURRENT action only (we run actions sequentially).
  if job.current and (job.current.in_progress or 0) > 0 then
    local need = job.current.in_progress

    local q = nil
    pcall(function() q = player.crafting_queue end)
    if (not q or next(q) == nil) and player.character and player.character.valid then
      pcall(function() q = player.character.crafting_queue end)
    end

    local idxs = {}
    if q then
      for k, e in pairs(q) do
        local rname = nil
        if e and e.recipe then
          if type(e.recipe) == "string" then
            rname = e.recipe
          elseif e.recipe.name then
            rname = e.recipe.name
          end
        end
        if rname == job.current.recipe then
          local idx = e.index or tonumber(k)
          if idx then table.insert(idxs, idx) end
        end
      end
    end

    table.sort(idxs, function(a, b) return a > b end)
    for _, idx in ipairs(idxs) do
      if need <= 0 then break end
      local entry = (q and q[idx]) or nil
      local cnt = (entry and entry.count) or need
      local c = math.min(cnt or need, need)
      if c > 0 then
        pcall(function()
          player.cancel_crafting{index=idx, count=c}
        end)
        need = need - c
      end
    end
  end

  local pulled = job.pulled
  pdata.craft_job = nil
  -- Cancel should stop the PD automation entirely (clear queued PD jobs too).
  pdata.job_queue = {}

  local ret, left = return_unused_pulled_items(player, pulled)
  return true, {ret=ret, left=left}
end

local function hard_reset_pd_state(player, pdata)
  -- Hard reset for one player: clears PD job state and caches, and safely returns any unused pulled items.
  local pulled = nil
  if pdata.craft_job and pdata.craft_job.pulled then
    pulled = pdata.craft_job.pulled
  end

  pdata.craft_job = nil
  pdata.job_queue = {}

  -- Clear caches that can become stale after cancellations / research changes.
  pdata._pd_cfc_best_recipe_map = nil
  pdata._pd_cfc_net_counts = nil
  pdata._pd_cfc_net_counts_tick = nil

  pdata.last_job_panel_tick = 0
  pdata.last_refresh_tick = 0

  if pulled then
    pcall(function() return_unused_pulled_items(player, pulled) end)
  end
end

local function build_sorted_recipe_index(player, filter_text)
  local ft = (filter_text or ""):lower()

  local groups = {} -- group_name -> group_entry
  local group_list = {} -- ordered later

  -- Iterate deterministic: collect names then sort.
  local names = {}
  for name, _ in pairs(player.force.recipes) do
    table.insert(names, name)
  end
  table.sort(names)

  for _, name in ipairs(names) do
    local recipe = player.force.recipes[name]
    if recipe and recipe.valid then
      -- Only show unlocked/visible and hand-craftable recipes
      if recipe.enabled ~= false and recipe.hidden ~= true and is_recipe_craftable_by_player(player, recipe) then
        local proto = recipe.prototype
        if proto and not proto.hidden and not recipe_has_fluids(recipe) then
          if ft == "" or name:lower():find(ft, 1, true) then
            local group = proto.group
            local subgroup = proto.subgroup
            local gname = group and group.name or "other"
            local sname = subgroup and subgroup.name or "other"
            local gentry = groups[gname]
            if not gentry then
              gentry = {
                name = gname,
                order = (group and group.order) or "",
                localised_name = (group and group.localised_name) or gname,
                subgroups = {}, -- sname -> {name, order, localised_name, recipes={}}
                subgroup_list = {}
              }
              groups[gname] = gentry
              table.insert(group_list, gentry)
            end

            local sentry = gentry.subgroups[sname]
            if not sentry then
              sentry = {
                name = sname,
                order = (subgroup and subgroup.order) or "",
                localised_name = (subgroup and subgroup.localised_name) or sname,
                recipes = {}
              }
              gentry.subgroups[sname] = sentry
              table.insert(gentry.subgroup_list, sentry)
            end

            table.insert(sentry.recipes, {
              name = name,
              order = proto.order or "",
              localised_name = proto.localised_name or name
            })
          end
        end
      end
    end
  end

  table.sort(group_list, function(a,b)
    if a.order ~= b.order then return a.order < b.order end
    return a.name < b.name
  end)

  for _, g in ipairs(group_list) do
    table.sort(g.subgroup_list, function(a,b)
      if a.order ~= b.order then return a.order < b.order end
      return a.name < b.name
    end)
    for _, sg in ipairs(g.subgroup_list) do
      table.sort(sg.recipes, function(a,b)
        if a.order ~= b.order then return a.order < b.order end
        return a.name < b.name
      end)
    end
  end

  return group_list
end

local function set_tab_selected(player, pdata, group_name)
  pdata.last_tab_name = group_name
  local root = player.gui.screen[GUI_ROOT_NAME]
  if not (root and root.valid) then return end

  local pages = gui_find_by_name(root, GUI_PAGES_NAME)
  local strip = gui_find_by_name(root, GUI_TABSTRIP_NAME)
  if not (pages and pages.valid and strip and strip.valid) then return end

  -- Toggle pages visibility
  for _, child in pairs(pages.children) do
    if child and child.valid then
      child.visible = (child.name == ("pd_cfc_page__" .. group_name))
    end
  end

  -- Toggle tab visuals (sprite-buttons in tab strip)
  for _, child in pairs(strip.children) do
    if child and child.valid and child.type == "sprite-button" then
      local is_sel = (child.name == ("pd_cfc_tabbtn__" .. group_name))
      child.toggled = is_sel
      if is_sel then
        local ok = pcall(function() child.style = "selected_slot_button" end)
        if not ok then
          child.style = "slot_button"
        end
      else
        child.style = "slot_button"
      end
    end
  end
end

local function apply_filter_to_buttons(player, filter_text)
  local root = player.gui.screen[GUI_ROOT_NAME]
  if not (root and root.valid) then return end
  local ft = (filter_text or ""):lower()

  local holder = gui_find_by_name(root, GUI_TABS_HOLDER_NAME)
  if not (holder and holder.valid) then return end

  local stack = { holder }
  while #stack > 0 do
    local el = stack[#stack]
    stack[#stack] = nil
    if el and el.valid then
      local children = el.children
      if children then
        for i = 1, #children do
          local c = children[i]
          if c and c.valid then
            if c.type == "sprite-button" and c.name and c.name:find("^pd_cfc_recipe_btn__") then
              local recipe_name = c.name:sub(#"pd_cfc_recipe_btn__" + 1)
              if ft == "" or recipe_name:lower():find(ft, 1, true) then
                c.visible = true
              else
                c.visible = false
              end
            end
            stack[#stack + 1] = c
          end
        end
      end
    end
  end
end

local function populate_recipe_list(player, pdata)
  local root = player.gui.screen[GUI_ROOT_NAME]
  if not (root and root.valid) then return end
  local holder = gui_find_by_name(root, GUI_TABS_HOLDER_NAME)
  if not (holder and holder.valid) then return end

  local prev_tab = pdata.last_tab_name
  if not prev_tab or prev_tab == "" then
    prev_tab = nil
  end

  holder.clear()

  local group_list = build_sorted_recipe_index(player, "") -- build full list once; filter applied via visibility
  if #group_list == 0 then
    local msg = holder.add{type="label", caption={"pd-craft-from-chest.status_no_recipes"}}
    msg.style.single_line = false
    return
  end

  local tab_area = holder.add{type="frame", name="pd_cfc_tab_area", direction="vertical", style="inside_shallow_frame"}
  tab_area.style.padding = 6
  -- Factorio GUI style property is 'horizontally_stretchable' (not 'horizontal_stretchable')
  tab_area.style.horizontally_stretchable = true

  local tabstrip = tab_area.add{type="flow", name=GUI_TABSTRIP_NAME, direction="horizontal"}
  tabstrip.style.horizontal_spacing = 6

  holder.add{type="line", direction="horizontal"}

  local pages = holder.add{type="flow", name=GUI_PAGES_NAME, direction="vertical"}
  pages.style.vertically_stretchable = true

  local first_group_name = nil

  for _, g in ipairs(group_list) do
    if #g.subgroup_list > 0 then
      if not first_group_name then first_group_name = g.name end

      local btn = tabstrip.add{
        type="sprite-button",
        name="pd_cfc_tabbtn__" .. g.name,
        sprite="item-group/" .. g.name,
        tooltip=g.localised_name,
        style="slot_button"
      }

      -- store group on button
      btn.tags = {group = g.name}
      -- make tab icons a bit larger than default and clearly separated by the divider
      btn.style.width = 56
      btn.style.height = 56

      local page = pages.add{type="flow", name="pd_cfc_page__" .. g.name, direction="vertical"}
      page.style.vertically_stretchable = true

      local scroll = page.add{type="scroll-pane", direction="vertical"}
      scroll.style.vertically_stretchable = true
      scroll.style.minimal_height = 540
      scroll.style.maximal_height = 540
      scroll.style.minimal_width = 620
      scroll.style.extra_padding_when_activated = 0

      for _, sg in ipairs(g.subgroup_list) do
        if #sg.recipes > 0 then
          local t = scroll.add{type="table", column_count=10}
          t.style.horizontal_spacing = 2
          t.style.vertical_spacing = 2

          for _, r in ipairs(sg.recipes) do
            t.add{
              type="sprite-button",
              name="pd_cfc_recipe_btn__" .. r.name,
              sprite="recipe/" .. r.name,
              tooltip={"", r.localised_name},
              style="slot_button"
            }
          end
        end
      end
    end
  end

  -- Choose tab
  local desired = prev_tab
  if not desired then desired = first_group_name end
  if not desired then return end
  set_tab_selected(player, pdata, desired)

  -- Apply filter visibility
  apply_filter_to_buttons(player, pdata.last_filter or "")
end

local function update_details(player, pdata)
  local root = player.gui.screen[GUI_ROOT_NAME]
  if not (root and root.valid) then return end
  local right = gui_find_by_name(root, GUI_DETAIL_FLOW_NAME)
  if not (right and right.valid) then return end

  local selected_label = gui_find_by_name(right, "pd_cfc_selected_label")
  local selected_sprite = gui_find_by_name(right, "pd_cfc_selected_sprite")
  local selected_counts = gui_find_by_name(right, "pd_cfc_selected_counts")
  local can_craft_label = right["pd_cfc_can_craft_label"]
  local time_label = right["pd_cfc_time_label"]
  local raw_scroll = right["pd_cfc_raw_scroll"]
  local ing_scroll = right["pd_cfc_ing_scroll"]
  if not (selected_label and selected_label.valid and selected_sprite and selected_sprite.valid and selected_counts and selected_counts.valid and can_craft_label and can_craft_label.valid and time_label and time_label.valid and raw_scroll and raw_scroll.valid and ing_scroll and ing_scroll.valid) then return end

  raw_scroll.clear()
  ing_scroll.clear()

  if not pdata.selected_recipe then
    selected_label.caption = "—"
    selected_sprite.sprite = "utility/questionmark"
    selected_counts.caption = ""
    can_craft_label.caption = "0"
    time_label.caption = "0"
    update_job_panel(player, pdata, right)
    return
  end

  local recipe = player.force.recipes[pdata.selected_recipe]
  if not (recipe and recipe.valid) then
    pdata.selected_recipe = nil
    selected_label.caption = "—"
    selected_sprite.sprite = "utility/questionmark"
    selected_counts.caption = ""
    can_craft_label.caption = "0"
    time_label.caption = "0"
    update_job_panel(player, pdata, right)
    return
  end

  selected_label.caption = recipe.prototype and recipe.prototype.localised_name or pdata.selected_recipe
  -- Selected output item (show icon and inv/net/total)
  local out_name = nil
  if recipe.prototype and recipe.prototype.main_product then
    out_name = recipe.prototype.main_product.name
  end
  if not out_name then
    -- fall back: first item product
    for _, p in pairs(recipe.products) do
      local t = p.type or "item"
      if t == "item" then
        out_name = p.name or p[1]
        break
      end
    end
  end
  if out_name then
    selected_sprite.sprite = "item/" .. out_name
    local inv_by_name, net_by_name = {}, {}
    local inv = player.get_main_inventory()
    if inv and inv.valid then add_supply_name_from_contents(inv_by_name, inv.get_contents()) end
    local ln = get_logistic_network(player)
    if ln and ln.valid then add_supply_name_from_contents(net_by_name, ln.get_contents()) end
    local have_inv = inv_by_name[out_name] or 0
    local have_net = net_by_name[out_name] or 0
    local have_total = have_inv + have_net
    selected_counts.caption = {"", {"pd-craft-from-chest.label_inv"}, " ", tostring(have_inv), "   ", {"pd-craft-from-chest.label_net"}, " ", tostring(have_net), "   ", {"pd-craft-from-chest.label_total"}, " ", tostring(have_total)}
  else
    selected_sprite.sprite = "utility/questionmark"
    selected_counts.caption = ""
  end

  local craftable = compute_craftable_count(player, recipe)
  can_craft_label.caption = tostring(craftable)

  -- Time and Total raw (like vanilla crafting UI)
  local speed = (player and player.valid and pd_cfc_get_manual_crafting_speed(player)) or 1
  if speed <= 0 then speed = 1 end
  local energy = recipe.energy or (recipe.prototype and recipe.prototype.energy) or 0
  time_label.caption = format_seconds(energy / speed)

  local raw_map = compute_total_raw(player, pdata.selected_recipe, 1)
  local raw_list = {}
  for _, e in pairs(raw_map) do
    table.insert(raw_list, e)
  end
  table.sort(raw_list, function(a,b)
    return item_id_key(a.id) < item_id_key(b.id)
  end)
  for _, e in ipairs(raw_list) do
    local have_inv = inventory_count(player, e.id)
    local have_net = network_count(player, e.id)
    local have_total = have_inv + have_net

    local row = raw_scroll.add{type="flow", direction="horizontal"}
    row.style.horizontal_spacing = 8
    row.style.vertical_align = "center"
    row.add{type="sprite", sprite="item/" .. e.id.name}
    local qtxt = e.id.quality and (" (" .. tostring(e.id.quality) .. ")") or ""
    row.add{type="label", caption={"", e.id.name, qtxt, " x ", tostring(e.count)}}

    row.add{type="empty-widget", style="draggable_space", ignored_by_interaction=true}.style.horizontally_stretchable = true
    row.add{type="label", caption={"", {"pd-craft-from-chest.label_inv"}, " ", tostring(have_inv)}}
    row.add{type="label", caption={"", {"pd-craft-from-chest.label_net"}, " ", tostring(have_net)}}
    row.add{type="label", caption={"", {"pd-craft-from-chest.label_total"}, " ", tostring(have_total)}}
  end

  local ings = sorted_item_ingredients(recipe)
  for _, ing in ipairs(ings) do
    local have_inv = inventory_count(player, ing.item)
    local have_net = network_count(player, ing.item)
    local have_total = have_inv + have_net

    local row = ing_scroll.add{type="flow", direction="horizontal"}
    row.style.horizontal_spacing = 8
    row.style.vertical_align = "center"

    row.add{type="sprite", sprite="item/" .. ing.item.name}

    local need_txt = tostring(ing.amount)
    local qtxt = ing.item.quality and (" (" .. tostring(ing.item.quality) .. ")") or ""
    row.add{type="label", caption={"", ing.item.name, qtxt, " x ", need_txt}}

    row.add{type="empty-widget", style="draggable_space", ignored_by_interaction=true}.style.horizontally_stretchable = true
    row.add{type="label", caption={"", {"pd-craft-from-chest.label_inv"}, " ", tostring(have_inv)}}
    row.add{type="label", caption={"", {"pd-craft-from-chest.label_net"}, " ", tostring(have_net)}}
    row.add{type="label", caption={"", {"pd-craft-from-chest.label_total"}, " ", tostring(have_total)}}
  end
end

local function open_gui(player)
  local pdata = get_pdata(player.index)
  pdata._pd_cfc_best_recipe_map = nil
  pdata._pd_cfc_crafting_categories = nil
  pdata._pd_cfc_crafting_category_set = nil
  build_gui(player, pdata)
  populate_recipe_list(player, pdata)
  update_details(player, pdata)
end

local function toggle(player, value)
  local pdata = get_pdata(player.index)
  pdata.enabled = value
  player.set_shortcut_toggled(SHORTCUT_NAME, value)

  if not value then
    destroy_gui(player)
    if player.opened and player.opened.valid and player.opened.name == GUI_ROOT_NAME then
      player.opened = nil
    end
  else
    open_gui(player)
  end
end

build_best_item_recipe_map = function(player)
  local pdata = get_pdata(player.index)
  if pdata._pd_cfc_best_recipe_map then
    return pdata._pd_cfc_best_recipe_map
  end

  local map = {} -- item_name -> {recipe=recipe_name, out=amount, order=sortkey}

  local names = {}
  for name, _ in pairs(player.force.recipes) do table.insert(names, name) end
  table.sort(names)

  for _, rname in ipairs(names) do
    local r = player.force.recipes[rname]
    if r and r.valid then
      if r.enabled ~= false and r.hidden ~= true and is_recipe_craftable_by_player(player, r) and not recipe_has_fluids(r) then
        local proto = r.prototype
        if proto and proto.hidden ~= true then
          local order_base = tostring(proto.order or "") .. "|" .. rname
          for _, p in pairs(r.products) do
            local t = p.type or "item"
            if t == "item" then
              local item_name = p.name or p[1]
              local amt = p.amount or p[2]
              local prob = p.probability
              local minv = p.amount_min
              local maxv = p.amount_max
              -- Skip variable outputs (min/max/probability)
              if (prob == nil or prob == 1) and (minv == nil and maxv == nil) and amt and amt > 0 then
                local cur = map[item_name]
                if not cur or order_base < cur.order then
                  map[item_name] = { recipe = rname, out = amt, order = order_base }
                end
              end
            end
          end
        end
      end
    end
  end

  pdata._pd_cfc_best_recipe_map = map
  return map
end

simulate_requirements = function(player, recipe_name, craft_count, record_net_usage)
  craft_count = clamp_count(craft_count)

  local recipe = player.force.recipes[recipe_name]
  if not (recipe and recipe.valid) then
    return false, "status_recipe_invalid"
  end
  if recipe_has_fluids(recipe) then
    return false, "status_recipe_fluid_unsupported"
  end

  local ln = get_logistic_network(player)

  -- Supply maps keyed by item_id_key (supports quality-aware keys in Factorio 2.0).
  local inv_supply = {}
  local inv = player.get_main_inventory()
  if inv and inv.valid then
    local invc = inv.get_contents()
    add_supply_from_contents(inv_supply, invc)
  end

  local net_supply = {}
  if ln and ln.valid then
    local netc = ln.get_contents()
    add_supply_from_contents(net_supply, netc)
  end

  local best_map = build_best_item_recipe_map(player)
  local in_stack = {}
  -- net_use keyed by item_id_key -> {id=<ItemWithQualityID>, count=<int>}
  local net_use = {}

  local function base_item_name(id)
    if type(id) == "string" then return id end
    return id.name or id[1]
  end

  local function id_quality(id)
    if type(id) == "string" then return nil end
    return id.quality or id[2]
  end

  local function normalize_id(id)
    if type(id) == "string" then return {name = id} end
    return normalize_item_with_quality(id)
  end

  local function consume_item(id, count)
    if count <= 0 then return true end
    local key = item_id_key(id)

    local a = inv_supply[key] or 0
    local use_inv = math.min(a, count)
    if use_inv > 0 then
      inv_supply[key] = a - use_inv
      count = count - use_inv
    end
    if count <= 0 then return true end

    local b = net_supply[key] or 0
    if b < count then return false end
    net_supply[key] = b - count
    if record_net_usage then
      local entry = net_use[key]
      if entry then
        entry.count = entry.count + count
      else
        net_use[key] = { id = normalize_id(id), count = count }
      end
    end
    return true
  end

  local ensure_recipe -- forward

  local function ensure_item(id, count)
    if count <= 0 then return true end
    local key = item_id_key(id)
    local total = (inv_supply[key] or 0) + (net_supply[key] or 0)
    if total >= count then
      return consume_item(id, count)
    end

    -- consume what we have (of the exact id)
    if total > 0 then
      if not consume_item(id, total) then return false end
    end
    local missing = count - total

    -- For quality-specific items, do not attempt to auto-craft intermediates.
    local q = id_quality(id)
    if q and q ~= "normal" then
      return false
    end

    local name = base_item_name(id)
    local best = best_map[name]
    if not best then
      return false
    end
    if in_stack[best.recipe] then
      return false
    end
    in_stack[best.recipe] = true
    local crafts = math.ceil(missing / best.out)

    local ok = ensure_recipe(best.recipe, crafts)
    in_stack[best.recipe] = nil
    if not ok then return false end

    -- crafted outputs become available (virtual) as NORMAL quality
    local out_id = {name = name}
    local out_key = item_id_key(out_id)
    inv_supply[out_key] = (inv_supply[out_key] or 0) + (crafts * best.out)

    return consume_item(out_id, missing)
  end

  ensure_recipe = function(rname, crafts)
    local r = player.force.recipes[rname]
    if not (r and r.valid) then return false end
    if r.enabled == false or r.hidden == true then return false end
    if not is_recipe_craftable_by_player(player, r) then return false end
    if recipe_has_fluids(r) then return false end

    for _, ing in pairs(r.ingredients) do
      local t = ing.type or "item"
      if t ~= "item" then
        return false
      end
      local ing_id = normalize_item_with_quality(ing)
      local amt = ing.amount or ing[2] or 0
      if amt > 0 then
        if not ensure_item(ing_id, amt * crafts) then return false end
      end
    end
    return true
  end

  local ok = ensure_recipe(recipe_name, craft_count)
  if not ok then
    return false, "status_missing_items"
  end

  -- If we need to pull from network but there is no network, fail clearly.
  local needs_network = false
  for _, entry in pairs(net_use) do
    if entry and entry.count and entry.count > 0 then needs_network = true break end
  end
  if needs_network and not (ln and ln.valid) then
    return false, "status_no_network"
  end

  return true, net_use
end

local function pull_items_map_to_inventory(player, pull_map)
  local ln = get_logistic_network(player)
  if not (ln and ln.valid) then return true, nil end

  local items = {}
  for _, entry in pairs(pull_map or {}) do
    if entry and entry.count and entry.count > 0 and entry.id then
      table.insert(items, {id = entry.id, count = entry.count, key = item_id_key(entry.id)})
    end
  end
  table.sort(items, function(a,b) return a.key < b.key end)

  for _, it in ipairs(items) do
    local req = {name = it.id.name, count = it.count}
    if it.id.quality ~= nil then req.quality = it.id.quality end

    local removed = ln.remove_item(req)
    if removed < it.count then
      if removed > 0 then
        ln.insert({name=req.name, count=removed, quality=req.quality})
      end
      return false, "status_race_condition"
    end

    local inserted = player.insert({name=req.name, count=removed, quality=req.quality})
    if inserted < removed then
      local refund = removed - inserted
      if refund > 0 then
        ln.insert({name=req.name, count=refund, quality=req.quality})
      end
      return false, "status_inventory_full"
    end
  end

  return true, nil
end

local function pull_requirements_to_inventory(player, recipe_name, craft_count)
  local ok, pull_or_err = simulate_requirements(player, recipe_name, craft_count, true)
  if not ok then return false, pull_or_err end
  return pull_items_map_to_inventory(player, pull_or_err)
end


-- Craft job planner/executor: crafts intermediates over time using vanilla manual crafting.
local function plan_crafting_actions(player, recipe_name, craft_count)
  craft_count = clamp_count(craft_count)

  local recipe = player.force.recipes[recipe_name]
  if not (recipe and recipe.valid) then
    return false, "status_recipe_invalid"
  end
  if recipe_has_fluids(recipe) then
    return false, "status_recipe_fluid_unsupported"
  end
  if not is_recipe_craftable_by_player(player, recipe) then
    return false, "status_recipe_not_craftable"
  end

  local ln = get_logistic_network(player)

  -- Supply maps keyed by item_id_key (supports quality-aware keys in Factorio 2.0).
  local inv_supply = {}
  local inv = player.get_main_inventory()
  if inv and inv.valid then
    add_supply_from_contents(inv_supply, inv.get_contents())
  end

  local net_supply = {}
  if ln and ln.valid then
    add_supply_from_contents(net_supply, ln.get_contents())
  end

  local best_map = build_best_item_recipe_map(player)
  local in_stack = {}
  local actions = {} -- post-order list of {recipe=<name>, crafts=<int>}

  local function base_item_name(id)
    if type(id) == "string" then return id end
    return id.name or id[1]
  end

  local function id_quality(id)
    if type(id) == "string" then return nil end
    return id.quality or id[2]
  end

  local function normalize_id(id)
    if type(id) == "string" then return {name = id} end
    return normalize_item_with_quality(id)
  end

  local function consume_supply(id, count)
    if count <= 0 then return true end
    local key = item_id_key(id)
    local a = inv_supply[key] or 0
    local use_inv = math.min(a, count)
    if use_inv > 0 then
      inv_supply[key] = a - use_inv
      count = count - use_inv
    end
    if count <= 0 then return true end
    local b = net_supply[key] or 0
    if b < count then return false end
    net_supply[key] = b - count
    return true
  end

  local ensure_recipe -- forward

  local function ensure_item(id, count)
    if count <= 0 then return true end
    local key = item_id_key(id)
    local total = (inv_supply[key] or 0) + (net_supply[key] or 0)
    if total >= count then
      return consume_supply(id, count)
    end

    if total > 0 then
      if not consume_supply(id, total) then return false end
    end
    local missing = count - total

    -- For quality-specific items, do not attempt to auto-craft intermediates.
    local q = id_quality(id)
    if q and q ~= "normal" then
      return false
    end

    local name = base_item_name(id)
    local best = best_map[name]
    if not best then return false end
    if in_stack[best.recipe] then return false end

    in_stack[best.recipe] = true
    local crafts = math.ceil(missing / best.out)
    local ok = ensure_recipe(best.recipe, crafts, true)
    in_stack[best.recipe] = nil
    if not ok then return false end

    -- Crafted outputs become available (virtual) as NORMAL quality.
    local out_id = {name = name}
    local out_key = item_id_key(out_id)
    inv_supply[out_key] = (inv_supply[out_key] or 0) + (crafts * best.out)

    return consume_supply(out_id, missing)
  end

  ensure_recipe = function(rname, crafts, record_action)
    local r = player.force.recipes[rname]
    if not (r and r.valid) then return false end
    if r.enabled == false or r.hidden == true then return false end
    if not is_recipe_craftable_by_player(player, r) then return false end
    if recipe_has_fluids(r) then return false end

    for _, ing in pairs(r.ingredients) do
      local t = ing.type or "item"
      if t ~= "item" then return false end
      local ing_id = normalize_item_with_quality(ing)
      local amt = ing.amount or ing[2] or 0
      if amt > 0 then
        if not ensure_item(ing_id, amt * crafts) then return false end
      end
    end

    if record_action then
      table.insert(actions, {recipe = rname, crafts = crafts})
    end
    return true
  end

  
  -- Plan in small chunks so intermediates are crafted "just in time" and don't flood the inventory.
  -- This mimics vanilla manual crafting better (craft a bit of intermediate, then the consumer),
  -- while still allowing inv + logistic network to satisfy requirements.
  local FINAL_CHUNK = 50
  local remaining = craft_count
  local ok = true
  while remaining > 0 do
    local chunk = remaining
    if chunk > FINAL_CHUNK then chunk = FINAL_CHUNK end
    ok = ensure_recipe(recipe_name, chunk, true)
    if not ok then break end
    remaining = remaining - chunk
  end
  if not ok then
    return false, "status_missing_items"
  end

  -- If we need network but it's absent, fail clearly.
  local needs_network = false
  for _, v in pairs(net_supply) do
    -- net_supply values are remaining; we can't easily detect consumption. Just trust ln presence when required.
    needs_network = true
    break
  end
  if (not (ln and ln.valid)) then
    -- Still allow if everything came from inventory; quick check: if any action ingredient would require network at runtime, we will fail then.
    -- So do nothing here.
  end

  return true, actions
end

local function pull_ingredients_for_recipe(player, recipe_name, crafts)
  if not can_start_crafting_now(player) then return false, 'paused:map_view' end
  local ln = get_logistic_network(player)
  local inv = player.get_main_inventory()
  if not (inv and inv.valid) then return false, "status_no_character" end

  local r = player.force.recipes[recipe_name]
  if not (r and r.valid) then return false, "status_recipe_invalid" end

  -- Build current inventory supply map (quality-aware).
  local inv_supply = {}
  add_supply_from_contents(inv_supply, inv.get_contents())

  for _, ing in pairs(r.ingredients) do
    local t = ing.type or "item"
    if t ~= "item" then return false, "status_recipe_fluid_unsupported" end
    local ing_id = normalize_item_with_quality(ing)
    local q = ing_id.quality
    if q and q ~= "normal" then
      return false, "status_missing_items"
    end
    local need = (ing.amount or ing[2] or 0) * crafts
    if need > 0 then
      local key = item_id_key(ing_id)
      local have = inv_supply[key] or 0
      local missing = need - have
      if missing > 0 then
        if not (ln and ln.valid) then return false, "status_no_network" end
        local req = {name = ing_id.name, count = missing}
        if ing_id.quality ~= nil then req.quality = ing_id.quality end
        -- Prevent item loss: only remove from network if the player can actually insert the missing items.
        local can = true
        local ok_ci, res_ci = pcall(function() return player.can_insert(req) end)
        if ok_ci and type(res_ci) == 'boolean' then can = res_ci end
        if not can then return false, 'status_inventory_full' end
        local removed = ln.remove_item(req)
        if removed < missing then
          if removed > 0 then
            ln.insert(req) -- put back
          end
          return false, "status_missing_items"
        end
        local inserted = player.insert(req)
        -- Track pulled items for safe return-on-cancel
        local _pdata = get_pdata(player.index)
        if _pdata and _pdata.craft_job and _pdata.craft_job.pulled then
          _pdata.craft_job.pulled[req.name] = (_pdata.craft_job.pulled[req.name] or 0) + missing
        end
        if inserted < missing then
          -- rollback
          if inserted > 0 then
            player.remove_item({name=req.name, count=inserted})
            ln.insert({name=req.name, count=inserted})
          end
          ln.insert({name=req.name, count=missing})
          return false, "status_inventory_full"
        end
        inv_supply[key] = have + missing
      end
    end
  end

  return true, nil
end

local function try_start_more_for_current_action(player)
  local pdata = get_pdata(player.index)
  if not can_start_crafting_now(player) then
    pause_job_map_view(pdata)
    return true
  end
  local job = pdata.craft_job
  if not job or not job.current then return false end
  local cur = job.current

  -- Avoid hammering begin_crafting every tick.
  local tick = (game and game.tick) or 0
  if cur.last_try_tick and tick - cur.last_try_tick < 5 then
    return true
  end
  cur.last_try_tick = tick

  local started_any = false

  while cur.to_start > 0 do
    -- Start in manageable chunks to avoid API limits and huge pulls.
    local chunk = cur.to_start
    if chunk > 100 then chunk = 100 end

    -- Ensure ingredients for this chunk are present by pulling missing from the network.
    local ok, err = pull_ingredients_for_recipe(player, cur.recipe, chunk)
    if not ok then
      if err == 'paused:map_view' then
        pause_job_map_view(pdata)
        return true
      end
      pdata.craft_job = nil
      return false, err
    end

    local started = nil
    local success, res = pcall(function()
      if not can_start_crafting_now(player) then
        if pdata then pdata.paused_reason = 'map_view' end
        return 0
      end
      return player.begin_crafting{recipe=cur.recipe, count=chunk}
    end)
    if success then
      started = res
    else
      local success2, res2 = pcall(function()
        return player.begin_crafting(cur.recipe, chunk)
      end)
      if success2 then started = res2 end
    end

    if not started or started <= 0 then
      -- Could be a full crafting queue. We'll retry later via on_tick.
      break
    end

    started_any = true
    cur.to_start = cur.to_start - started
    cur.in_progress = (cur.in_progress or 0) + started
  end

  -- Mark this job as active so on_tick can continue starting crafts if the queue was full.
  if pdata.craft_job then
    pdata.craft_job._active = true
  end

  return started_any, nil
end

local function start_next_craft_action(player)
  local pdata = get_pdata(player.index)
  local job = pdata.craft_job
  if not job then return false end

  local action = job.actions[job.i]
  if not action then
    pdata.craft_job = nil
    start_next_pd_job(player)
    return false
  end

  job.current = {
    recipe = action.recipe,
    target = action.crafts,
    completed = 0,
    to_start = action.crafts,
    in_progress = 0,
    last_try_tick = game and game.tick or 0
  }

  -- Try to start as many crafts as possible right away.
  return try_start_more_for_current_action(player)
end


local function activate_craft_job(player, pdata, actions, final_recipe, final_count)
  pdata.craft_job = {
    actions = actions,
    i = 1,
    pulled = {},
    final_recipe = final_recipe,
    final_target = final_count or 0,
    final_completed = 0,
    -- Job summary for UI
    target_recipe = final_recipe,
    remaining = final_count or 0
  }
  -- Capture a stable logistic-network anchor at job start so map/remote view camera cannot stall later steps.
  if player and player.valid and player.character and player.character.valid then
    pdata.network_anchor_pos = {x = player.character.position.x, y = player.character.position.y}
    pdata.network_anchor_surface_name = player.character.surface and player.character.surface.name or nil
  else
    pdata.network_anchor_pos = pdata.last_char_position
    pdata.network_anchor_surface_name = pdata.last_char_surface_name
  end
  return start_next_craft_action(player)
end

local function start_next_pd_job(player)
  local pdata = get_pdata(player.index)
  if pdata.craft_job then return false end
  pdata.job_queue = pdata.job_queue or {}
  if #pdata.job_queue == 0 then return false end
  local spec = table.remove(pdata.job_queue, 1)
  if not spec then return false end
  return activate_craft_job(player, pdata, spec.actions, spec.final_recipe, spec.final_count)
end

local function start_craft_job(player, actions, final_recipe, final_count)
  local pdata = get_pdata(player.index)
  pdata.job_queue = pdata.job_queue or {}

  if pdata.craft_job then
    -- Already running a PD job: enqueue this one.
    table.insert(pdata.job_queue, {
      actions = actions,
      final_recipe = final_recipe,
      final_count = final_count or 0
    })
    return true, nil, true -- queued
  end

  local started = activate_craft_job(player, pdata, actions, final_recipe, final_count)
  return started, nil, false
end

local function begin_crafting_vanilla(player, recipe_name, craft_count)
  -- Queue crafts into the vanilla manual crafting queue, including intermediates.
  -- Missing ingredients are pulled from the current logistic network into player inventory just-in-time.
  craft_count = clamp_count(craft_count)

  local recipe = player.force.recipes[recipe_name]
  if not (recipe and recipe.valid) then
    return false, "status_recipe_invalid"
  end

  if not has_character(player) then
    return false, "status_no_character"
  end

  if not is_recipe_craftable_by_player(player, recipe) then
    return false, "status_recipe_not_craftable"
  end

  if recipe_has_fluids(recipe) then
    return false, "status_recipe_fluid_unsupported"
  end
  if recipe_produces_fluids(recipe) then
    return false, "status_product_fluid_unsupported"
  end
  if recipe_has_random_or_variable_products(recipe) then
    return false, "status_product_random_unsupported"
  end

  -- Plan the dependency chain using (inventory + network) as available supply.
  local ok, actions_or_err = plan_crafting_actions(player, recipe_name, craft_count)
  if not ok then
    return false, actions_or_err
  end
  local actions = actions_or_err or {}
  if #actions == 0 then
    return false, "status_missing_items"
  end

  -- Start or enqueue the craft job (intermediates first, final recipe last).
  local started, err, queued = start_craft_job(player, actions, recipe_name, craft_count)
  if not started then
    return false, err or "status_queue_failed"
  end
  return true, craft_count, queued
end

-- Events

script.on_init(function()
  storage.pd_cfc = storage.pd_cfc or {players = {}}
end)

script.on_configuration_changed(function()
  storage.pd_cfc = storage.pd_cfc or {players = {}}
end)

script.on_event(defines.events.on_research_finished, function(event)
  -- Invalidate best-recipe cache when new recipes are unlocked.
  if not (event and event.research and event.research.valid) then return end
  local force = event.research.force
  if not (force and force.valid) then return end
  if not (storage.pd_cfc and storage.pd_cfc.players) then return end
  for _, p in pairs(game.players) do
    if p and p.valid and p.force == force then
      local pdata = storage.pd_cfc.players[p.index]
      if pdata then
        pdata._pd_cfc_best_recipe_map = nil
      end
    end
  end
end)


local function get_player(event)
  if not (event and event.player_index) then return nil end
  local p = game.get_player(event.player_index)
  if p and p.valid then return p end
  return nil
end

script.on_event(defines.events.on_lua_shortcut, function(event)
  if event.prototype_name ~= SHORTCUT_NAME then return end
  local player = get_player(event)
  if not player then return end
  local pdata = get_pdata(player.index)
  toggle(player, not pdata.enabled)
end)

script.on_event(defines.events.on_player_joined_game, function(event)
  local player = get_player(event)
  if not player then return end
  local pdata = get_pdata(player.index)
  player.set_shortcut_available(SHORTCUT_NAME, true)
  player.set_shortcut_toggled(SHORTCUT_NAME, pdata.enabled)
end)

script.on_event(defines.events.on_player_crafted_item, function(event)
  local player = get_player(event)
  if not player then return end
  local pdata = get_pdata(player.index)

-- Advance craft job steps (for intermediate crafting chains)
local job = pdata.craft_job
if job and job.current and event.recipe and event.recipe.name == job.current.recipe then
  local cur = job.current
  cur.completed = (cur.completed or 0) + 1
  if job.final_recipe and event.recipe.name == job.final_recipe then
    job.final_completed = (job.final_completed or 0) + 1
    -- Keep remaining count for UI
    local tgt = job.final_target or 0
    local done = job.final_completed or 0
    if tgt > 0 then job.remaining = math.max(0, tgt - done) end
  end
  cur.in_progress = (cur.in_progress or 0) - 1
  if cur.in_progress < 0 then cur.in_progress = 0 end

  if cur.completed >= (cur.target or 0) then
    -- Move to next planned action
    job.i = (job.i or 1) + 1
    job.current = nil
    if (not job.actions) or job.i > #job.actions then
      pdata.craft_job = nil
      start_next_pd_job(player)
    else
      start_next_craft_action(player)
    end
  else
    -- If we couldn't start everything due to queue limits, try starting more once queue has space.
    if cur.to_start and cur.to_start > 0 and (cur.in_progress or 0) == 0 then
      try_start_more_for_current_action(player)
    end
  end
end

-- Refresh UI totals after every craft while UI is open (inventory + network counts)
  local root = player.gui.screen[GUI_ROOT_NAME]
  if root and root.valid and pdata.enabled then
    update_details(player, pdata)
  end
end)

script.on_event(defines.events.on_tick, function(event)
  -- Retry starting crafts for any active craft jobs that couldn't fully queue due to crafting queue limits.
  -- Also refresh the PD "Current crafting" panel while the UI is open.
  if not (storage and storage.pd_cfc and storage.pd_cfc.players) then return end
  local tick = event.tick or 0

  -- Run lightly every 10 ticks
  if (tick % 10) ~= 0 then return end

  for player_index, pdata in pairs(storage.pd_cfc.players) do
    local player = game.get_player(player_index)

    if pdata and pdata.paused_reason and can_start_crafting_now(player) then

      pdata.paused_reason = nil

    end
      if pdata and pdata.craft_job and pdata.pause_until_render_mode_game and can_start_crafting_now(player) then
        pdata.pause_until_render_mode_game = nil
        pdata.paused_reason = nil
        try_start_more_for_current_action(player)
      end
    if player and player.valid and pdata then
      -- Track last known character position so map/remote view camera movement doesn't break logistics checks
      if player.character and player.character.valid then
        pdata.last_char_position = {x = player.character.position.x, y = player.character.position.y}
        pdata.last_char_surface_name = player.character.surface and player.character.surface.name or nil
      end
      -- Continue any pending craft starts
      if pdata.craft_job and pdata.craft_job.current and pdata.craft_job.current.to_start and pdata.craft_job.current.to_start > 0 then
        try_start_more_for_current_action(player)
      end

      -- If no active PD job but queued jobs exist, start the next one.
      if (not pdata.craft_job) and pdata.job_queue and #pdata.job_queue > 0 then
        start_next_pd_job(player)
      end

      -- Refresh current-job panel without rebuilding the whole GUI (keeps tab + search focus stable)
      if pdata.enabled then
        local root = player.gui.screen[GUI_ROOT_NAME]
        if root and root.valid then
          local last = pdata.last_job_panel_tick or 0
          if (tick - last) >= 10 then
            pdata.last_job_panel_tick = tick
            local right = gui_find_by_name(root, GUI_DETAIL_FLOW_NAME)
            if right and right.valid then
              update_job_panel(player, pdata, right)
            end
          end
        end
      end
    end
  end
end)



script.on_event(defines.events.on_gui_closed, function(event)
  local player = get_player(event)
  if not player then return end
  if event.element and event.element.valid and event.element.name == GUI_ROOT_NAME then
    toggle(player, false)
  end
end)

script.on_event(defines.events.on_gui_click, function(event)
  local player = get_player(event)
  if not player then return end
  local element = event.element
  if not (element and element.valid) then return end

  local pdata = get_pdata(player.index)
  if not pdata.enabled then return end

  local name = element.name or ""

  if name == "pd_cfc_close" then
    toggle(player, false)
    return
  end

  if name == GUI_REFRESH_BTN_NAME then
    pdata.last_refresh_tick = 0
    populate_recipe_list(player, pdata)
    update_details(player, pdata)
    set_status(player, "status_idle")
    return
  end

  if name:find("^pd_cfc_tabbtn__") then
    local gname = name:sub(#"pd_cfc_tabbtn__" + 1)
    set_tab_selected(player, pdata, gname)
    return
  end


  if name:find("^pd_cfc_recipe_btn__") then
    local recipe_name = name:sub(#"pd_cfc_recipe_btn__" + 1)
    pdata.selected_recipe = recipe_name
    update_details(player, pdata)
    set_status(player, "status_idle")
    return
  end

  if name == GUI_RESET_STATE_BTN_NAME then
  hard_reset_pd_state(player, pdata)
  set_status(player, "status_reset")
  update_details(player, pdata)
  return
end

if name == GUI_CANCEL_JOB_BTN_NAME then
    local ok, res = cancel_pd_craft_job(player, pdata)
    if ok then
      if type(res) == "table" then
        if (res.left or 0) > 0 then
          set_status(player, "status_cancelled", "(returned " .. tostring(res.ret or 0) .. ", left " .. tostring(res.left or 0) .. ")")
        else
          set_status(player, "status_cancelled", "(returned " .. tostring(res.ret or 0) .. ")")
        end
      else
        set_status(player, "status_cancelled")
      end
    else
      set_status(player, res or "status_failed")
    end
    update_details(player, pdata)
    return
  end

  if name:find("^" .. GUI_CRAFT_BTN_PREFIX) then
    if not pdata.selected_recipe then
      set_status(player, "status_select_recipe")
      return
    end

    local suffix = name:sub(#GUI_CRAFT_BTN_PREFIX + 1)
    local recipe = player.force.recipes[pdata.selected_recipe]
    if not (recipe and recipe.valid) then
      set_status(player, "status_recipe_invalid")
      return
    end

    local count = 1
    if suffix == "max" then
      count = compute_craftable_count(player, recipe)
      if count <= 0 then
        set_status(player, "status_missing_items")
        return
      end
    elseif suffix == "custom" then
      local root = player.gui.screen[GUI_ROOT_NAME]
      local amt_el = root and root.valid and gui_find_by_name(root, GUI_CUSTOM_AMOUNT_NAME) or nil
      local txt = (amt_el and amt_el.valid and amt_el.text) or ""
      local n = tonumber(txt)
      if not n then
        set_status(player, "status_bad_amount")
        return
      end
      count = math.floor(n)
      if count < 1 then
        set_status(player, "status_bad_amount")
        return
      end
      if count > MAX_CRAFT_BATCH then count = MAX_CRAFT_BATCH end
    else
      count = tonumber(suffix) or 1
    end

    local ok, crafted_or_err, queued = begin_crafting_vanilla(player, pdata.selected_recipe, count)
    if ok then
      if queued then
        set_status(player, "status_crafted", tostring(crafted_or_err) .. " (queued)")
      else
        set_status(player, "status_crafted", tostring(crafted_or_err))
      end
    else
      set_status(player, crafted_or_err or "status_failed")
    end

    -- Keep UI stable; do not rebuild list on craft.
    pdata.last_refresh_tick = game.tick
    update_details(player, pdata)
    if pdata.last_tab_name and pdata.last_tab_name ~= "" then
      set_tab_selected(player, pdata, pdata.last_tab_name)
    end
    return
  end
end)

script.on_event(defines.events.on_gui_text_changed, function(event)
  local player = get_player(event)
  if not player then return end
  local element = event.element
  if not (element and element.valid) then return end
  if element.name ~= GUI_SEARCH_NAME then return end

  local pdata = get_pdata(player.index)
  if not pdata.enabled then return end

  pdata.last_filter = element.text or ""
  apply_filter_to_buttons(player, pdata.last_filter)
  -- Keep details in sync
  update_details(player, pdata)
  -- Keep focus while typing (some builds drop focus when other GUI elements change)
  pcall(function() element.focus() end)
end)




script.on_event(defines.events.on_player_left_game, function(event)
  local player = get_player(event)
  if not player then return end
  destroy_gui(player)
end)
