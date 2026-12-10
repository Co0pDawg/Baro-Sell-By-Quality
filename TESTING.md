# In-game test checklist

Offline tests cannot launch Barotrauma, so every check below must be verified in game on Barotrauma **1.15.38.1** with **Lua For Barotrauma (LuaCs)** enabled.

## Setup

1. Copy (or link) `SellByQuality` into `<Barotrauma install>\LocalMods\SellByQuality`.
2. In **Settings → Mods**, enable **Lua For Barotrauma** and **Sell by Quality**.
3. Open a campaign at an outpost with a merchant. Use `enablecheats` + `spawnitem divingknife cursor` (and edit quality or craft/spawn items of quality 0–3, plus a non-quality item such as `bandage`) to prepare mixed-quality test stacks on both your character and the submarine.
4. Open the console with **F3** to watch for `[SellByQuality]` messages and confirm zero `[LUA ERROR]` lines.

## Boot & safety

- [ ] **Load:** Start a campaign round at an outpost. Console shows `[SellByQuality] loaded (v0.1.0).` with zero `[LUA ERROR]` or Harmony patch warnings.
- [ ] **Reload (`cl_reloadlua`):** Run `cl_reloadlua` while at an outpost (both with the store closed and with the store open). No errors, no duplicate quality lines, and selling still honours choices.
- [ ] **Buy tab untouched:** Open the **Buy** tab (including Daily Specials and Buy Crate). No quality lines appear and owned text matches vanilla.
- [ ] **Single-quality row untouched:** Have multiple copies of an item with only one quality (e.g. 3 Normal `bandage`, or 2 Masterwork `divingknife` with no other quality). The row has no quality lines and looks identical to vanilla.

## Quality lines & UI (Sell and Sell from Sub)

- [ ] **Multi-quality rows:** Have 2+ qualities of `divingknife` (e.g. Normal, Good, Masterwork) in inventory and on the submarine. On both **Sell** and **Submarine** tabs, one line per quality present appears directly under the row, lowest quality first, with localized quality names and colours.
- [ ] **Requested goods group:** Have a multi-quality item that is listed under **Requested Goods**. Quality lines appear under it without clipping or overlapping the divider or items below.
- [ ] **Sort, filter, search, scroll, tooltips:** Change sort order (alphabetical, price asc/desc), switch category filters, type in the search box, scroll up and down, and hover rows for tooltips. Quality lines move, hide, show, clip and scroll cleanly with their rows.
- [ ] **Owned text split:** Own 5 Normal and 2 Masterwork copies of an item (including at least one copy on the sub or in a crewmate's inventory). The sell-tab row shows `Owned: 7 (5 Normal, 2 Masterwork)` (or shortened compact form when narrow, never clipped off-row) and the tooltip includes the full split.

## Crate controls & reconciliation

- [ ] **`[+]` and `[-]` buttons:** Click `[+]` on Masterwork; crate quantity increases by 1, total updates, and `[-]` becomes enabled. Click `[+]` up to the available count of that quality; `[+]` disables. Click `[-]` back to 0; crate clears and `[-]` disables.
- [ ] **Permissions & merchant balance:** Without sell permissions (multiplayer), `[+]` and `[-]` are disabled. When crate total exceeds merchant balance, the total turns red and the Sell button disables, matching vanilla.
- [ ] **External increase (lowest free first):** With 1 Masterwork chosen, click the row's vanilla add button (or increase the crate number input). The added copy takes the lowest quality still free (Normal).
- [ ] **External decrease (highest first):** With 1 Normal and 1 Masterwork chosen, decrease the crate number input by 1. Masterwork drops first, leaving Normal chosen.
- [ ] **Remove / Clear All / vanish:** Click the crate remove button or **Clear All**, or drop a chosen item on the floor before selling. Choices drop at 0 or reconcile cleanly when items vanish.
- [ ] **Per-tab, per-store & round-end lifetime:** Set different choices on **Sell** vs **Submarine** and at two different merchants; switching tabs/merchants preserves each choice. After leaving the outpost (round end), choices are cleared.
- [ ] **Every copy chosen:** Put all copies of a mixed item in the crate. Vanilla hides the row, so its quality lines go with it; lowering the crate number brings the row and lines back.

## Selling & money safety

- [ ] **Singleplayer Sell (inventory):** Choose 1 Normal and 1 Masterwork from a mixed `divingknife` stack with differing sellable conditions in 90–100% (e.g. 100% and 92% each; copies below 90% are unsellable in vanilla). Confirm sale: the 92% Normal and 92% Masterwork are removed; the 100% copies remain; money paid matches vanilla.
- [ ] **Singleplayer Sell (single-quality lowest condition):** Sell 1 of 3 `bandage` with different sellable conditions in 90–100% (e.g. 100%, 91%, 96%). The 91% copy is removed.
- [ ] **Singleplayer Sell from Sub:** Choose 1 Excellent from mixed sub items (conditions in 90–100%, e.g. 100% and 92%) and sell. The 92% Excellent copy is removed from the sub; money paid matches vanilla.
- [ ] **Multiplayer Sell (inventory):** As a multiplayer client (and as host), choose a specific quality from inventory and sell. The exact chosen copy is removed and the wallet payout matches vanilla.
- [ ] **Multiplayer Sell from Sub:** As a multiplayer client, choose 1 Masterwork from mixed sub items (conditions in 90–100%) and sell. The server removes that exact Masterwork copy from the sub and pays the exact vanilla amount.
- [ ] **Multiplayer back-to-back sub sales & rejection window:** On a multiplayer client with 2+ Masterwork copies on the sub (conditions in 90–100%), sell 1 Masterwork and immediately sell another Masterwork before the server reply (or test under latency). Both distinct copies are removed, no item is paid twice, and no `SoldEntity.Item already set` error appears in the console. If a sale is rejected by the server, that copy stays hidden from the sell list and quality lines for 10 seconds and becomes sellable again after 10 seconds.
- [ ] **Dedicated server:** Run a dedicated server with Sell by Quality in the mod list. Server logs no errors from Sell by Quality and changes nothing on the server.
