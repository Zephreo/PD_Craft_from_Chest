PD Craft from Chest
===================

This is a Factorio 2.1 fork of Playerdog's PD Craft from Chest, based on the
original 0.3.54 release.

Original mod on the Factorio Mod Portal
https://mods.factorio.com/mod/PD_Craft_from_Chest

What it does
- Adds a toggle shortcut ("PD Craft from Chest").
- When enabled, it opens a helper crafting UI.
- Pick a recipe and craft count. The mod will:
  1) calculate missing item ingredients,
  2) temporarily set personal logistic requests for missing ingredients,
  3) wait for bots to deliver items to your character,
  4) queue the craft using vanilla crafting,
  5) restore your previous logistic request slots.

Notes / limitations
- This uses *personal logistics*. You need:
  - a character (not god/editor controller),
  - logistic network coverage,
  - at least one personal logistic request slot.
- This does not (and cannot) make vanilla crafting show recipes as craftable before you have ingredients.
  It provides a helper UI to trigger the request+craft workflow instead.
- Fluid ingredients are shown but ignored, because character crafting can't use fluids directly.

Multiplayer / desync safety
- Only deterministic operations are used (no random, no LuaEntity references stored in global).
- Per-player state is stored in global and rebuilt as needed.

