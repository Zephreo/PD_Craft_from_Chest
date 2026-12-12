local shortcut_name = "pd-craft-from-chest-toggle"

data:extend({
  {
    type = "shortcut",
    name = shortcut_name,
    order = "c[pd-craft-from-chest]",
    action = "lua",
    toggleable = true,
    icon = "__PD_Craft_from_Chest__/graphics/icon.png",
    icon_size = 64,
    small_icon = "__PD_Craft_from_Chest__/graphics/icon.png",
    small_icon_size = 64
  }
})
