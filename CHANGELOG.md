# Changelog

## 0.1.0: Unreleased

First version of Sell by Quality, for Barotrauma 1.15.38.1. Requires Lua For Barotrauma (LuaCs).

- Added per-quality selector lines (`<quality> <available> [-] <chosen> [+]`) under multi-quality item rows on the store's **Sell** and **Submarine** tabs, including **Requested Goods** groups, using the game's localized quality names (`itemname.quality0..3`).
- Wired `[+]` and `[-]` through the store's vanilla crate methods (`ModifySellQuantity` / `ModifySellFromSubQuantity`) and reconciled per-quality choices whenever the crate changes externally (increases take lowest free quality first; decreases drop highest quality first).
- Steered sales in single player, multiplayer inventory sell, and multiplayer sell-from-sub so the exact chosen qualities (lowest condition first within each quality, and lowest condition first for single-quality items) are sold without altering vanilla counts or pricing. In single player, vanilla's sellable list is only reordered with no ID exclusion.
- Withheld recently sent item IDs from multiplayer sellable lists on both tabs for 10 seconds (cleared on round end and reload) so row counts, quality lines and sales always agree, duplicate IDs never enter two `SoldItem` entries of one sale, and server-rejected sales recover after 10 seconds; kept `SoldEntity.SetItem` on the multiplayer sub tab with vanilla `ID = 0` fallback.
- Added owned-count quality splits on sell tabs whenever owned copies above Normal exist, rescanning only when vanilla's owned totals change or a sell list rebuilds, shortening automatically to stay readable and keeping the full breakdown in tooltips.
- Added all-or-nothing startup rollback so any missing member or failed patch leaves the store pure vanilla with one clear console log line; server side does nothing.
- Not yet tested in game; see [TESTING.md](TESTING.md) for the boot-test checklist.
