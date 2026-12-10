# Sell by Quality

A client-side Barotrauma mod that lets you choose how many copies of each quality to sell at an outpost store, on both the **Sell** (character inventory) tab and the **Submarine** (sell from sub) tab.

## Requirements

- Barotrauma **1.15.38.1**.
- **Lua For Barotrauma (LuaCs)**, Workshop id 2559634234, installed and enabled. Lua only; "Enable CSharp" can stay off.

## How it behaves

- **Quality selector lines.** Whenever the sellable copies of an item on the **Sell** or **Submarine** tab (including the **Requested Goods** section) span two or more quality levels, one line per quality present appears directly under that item's row, lowest quality first:
  `<quality name>  <sellable copies>   [-]  <chosen>  [+]`
  Quality names come from the game's localized text (`itemname.quality0..3`). Items with only one quality level look identical to vanilla. The **Buy** tab is never changed.
- **Vanilla sell crate stays the source of truth.** `[+]` and `[-]` add or remove one copy through the store's own methods (`ModifySellQuantity` / `ModifySellFromSubQuantity`), so permissions, merchant balance limits, totals and the shopping crate list work exactly as in vanilla. When the crate quantity changes any other way (the row's add button, the crate's number input, remove, clear all, or items vanishing), your per-quality choice reconciles automatically: increases take the lowest free quality first, and decreases drop the highest quality first.
- **Choice lifetime.** Choices are kept per tab, store and item type, and are dropped when the crate quantity reaches 0, after a sale, and between rounds.
- **Exact item pick.** Selling removes the exact number chosen of each quality, picking the lowest condition copy first within each quality. Single-quality items also sell lowest condition first. In single player, the mod only reorders vanilla's sellable list and never removes items from it. Sell prices and money paid are unchanged from vanilla.
- **Owned breakdown.** On sell tabs, whenever you own at least one copy above Normal quality, the row's owned text shows the quality split (for example, `Owned: 7 (5 Normal, 2 Masterwork)`), where Normal is the vanilla total minus the higher-quality copies. If the text is too wide for the row it shortens automatically, with the full breakdown in the row tooltip.
- **Fail-safe fallback.** If any patch or game member fails to register on a future game version, the mod rolls back all patches, logs one clear line to the console, and leaves the store pure vanilla.

## Multiplayer

- Client-side only: on a dedicated server the mod does nothing.
- Works in single player and as a multiplayer client or host.
- On both sell tabs in multiplayer, item IDs this client has just sent as sold are withheld from the sellable lists for 10 seconds (cleared on round end and `cl_reloadlua`), so vanilla's row counts, quality lines and sales always agree while waiting for the server, and a rejected sale becomes sellable again after 10 seconds. The same ID is never placed into two `SoldItem` entries of one sale.
- On the **Submarine** sell tab in multiplayer, the client assigns the chosen item IDs to the newly created `SoldItem` and `SoldEntity` entries before sending the campaign state to the server, falling back to vanilla (`ID = 0`) if no valid item can be chosen.

## Limits

- Sell prices ignore quality (vanilla pricing; higher prices for higher quality are out of scope).
- No settings menu, no XML content, and no server-side component.

## Development

- `SellByQuality/` is the mod package: `filelist.xml`, `Lua/Autorun/init.lua` (client gate, startup and round-end hook), `Lua/core.lua` (pure logic, no game globals) and `Lua/store.lua` (LuaCs registrations, patches and store UI).
- Offline tests (Lua 5.2+): `lua tests/run_tests.lua`
- Offline tests on MoonSharp (the interpreter LuaCs uses): `pwsh -NoProfile -File tools/run_moonsharp.ps1`
- Lint: `luacheck SellByQuality/Lua tests/run_tests.lua` (config in `.luacheckrc`)
- Coding standards: [STANDARDS.md](STANDARDS.md)
- In-game boot-test checklist: [TESTING.md](TESTING.md)

## License

MIT, see [LICENSE](LICENSE).
