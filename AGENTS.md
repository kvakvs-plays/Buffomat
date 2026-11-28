# Agent Instructions for BuffomatClassic

This codebase is yours: what it's for and how it's built are your call, and you'll keep building on it.

## Project Context

- This repository contains Buffomat, a Lua addon for World of Warcraft Classic.
- The addon is written in Lua with type specs. Specify types wherever they can be known.
- Suggest documentation comments for functions and parameters when adding or changing public or non-obvious functions.
- Use Ace3 libraries where possible for user interface, addon state, options windows, game events, timers, console integration, and the minimap icon.
- Supported clients include Classic Era / Anniversary, The Burning Crusade Classic, Wrath of the Lich King Classic, and Cataclysm Classic. Do not assume Retail-only APIs exist.

**IMPORTANT** When committing do not use "Co-Authored By" line.

## Required Reference Files

- Read `.agents/AGENTS.md` for additional project instructions.
- Read `.agents/wow-classic.md` before making non-trivial Lua addon changes (for Classic and TBC Classic).
- Read `.agents/wow-forever.md` before making non-trivial Lua addon changes (for WoW Forever).
- Use `.agents/code-index.md` to find relevant modules and functions before broad code searches.
- The downloaded Blizzard UI source for Classic (not Forever) is available at `F:\Projects\WowAddons\BlizzardInterfaceCode\` and should be used when checking WoW UI behavior or API details.

## WoW Group And Buff Semantics

- A World of Warcraft party has up to 5 players.
- A raid contains up to 8 parties, for a maximum of 40 players.
- "Group Buffs" are mass versions of regular single-target buffs. They apply to the target player's party.
- Paladin mass buffs are different: they apply to all players of the targeted class. For example, mass buffing a warrior blesses all warriors.
- On WotLK and WoW: Forever, group buffs (Prayers, Gift of the Wild, Arcane Brilliance, Battle Shout) cover the
  whole raid; check `envModule.groupBuffsRaidWide`, not the expansion. On Forever all blessings last 60 minutes.
- Forever-only or Forever-hidden buff definitions use `:RequireForever()` / `:HideInForever()`; scalar differences
  use `allBuffsModule.ForeverOr(foreverValue, otherValue)`.

## Target Runtime

- Target clients: WoW Classic Anniversary / Era 1.15.x / The Burning Crusade Classic 2.5.x / Lich King Classic and WoW Forever (with pre-existing support for WotLK and Cataclysm Classic flavors).
- Lua runtime: Lua 5.1 plus WoW additions.
- Do not use `goto`, `bit32`, or integer division `//`.
- The WoW `bit` library is available.
- Lua and luacheck are available on the development host.

## Client And API Versioning

- Use separate TOC files for flavors:
  - `BuffomatClassic.toc`
  - `BuffomatClassic-Classic.toc`
  - `BuffomatClassic-BCC.toc`
  - `BuffomatClassic-WOTLKC.toc`
  - `BuffomatClassic-Cata.toc`
- Detect flavor at runtime with `WOW_PROJECT_ID` and the project constants, except for WoW: Forever.
- Detect WoW: Forever only with `envModule.isForever`, which checks for interface `16xxx` from `select(4, GetBuildInfo())` and `LE_EXPANSION_LEVEL_CURRENT == 0`. `WOW_PROJECT_ID` has changed between Forever builds: it was `1` (Mainline) on beta 69913 and `18` on 1.60.1.70205. `envModule.isClassic` is also true on Forever because the game content is Classic.
- Forever bag IDs, as dumped in 1.60.1.70205: bags `0`-`4`, reagent bag `5`, `CharacterBankTab_1..9` = `6`-`14`, `AccountBankTab_1..9` = `15`-`23`. `Keyring` is `-1`, and there is no `Bank` container. Iterate player bags with `envModule.playerBagIds`, not `BACKPACK_CONTAINER..NUM_BAG_SLOTS`, which misses the Mainline/Forever reagent bag.
- The Warband (account) bank is unusable on Forever: at a banker `C_Bank.CanUseBank(Enum.BankType.Account)` is false. `PLAYERBANKBAGSLOTS_CHANGED` does not exist there, and registering an unknown event throws, so check uncertain events with `C_EventUtils.IsEventValid`.
- Never assume Retail APIs exist. Check for globals or namespaces such as `_G["C_Spell"]`, `C_Timer`, and `GetSpellInfo` before use.
- Spell IDs can differ by flavor. Do not hardcode spell IDs without verifying them for the target flavor.

## Combat Lockdown And Taint

- Protected functions cannot be called while `InCombatLockdown()` is true.
- Do not call protected frame show/hide, `SetAttribute`, `RegisterUnitWatch`, action button reassignment, macro edits, or secure frame parent changes in combat.
- Defer risky setup to `PLAYER_REGEN_ENABLED` when needed.
- Avoid tainting Blizzard frames. Prefer `hooksecurefunc` for post-hooks when hooking is necessary.

## Event Handling

- Prefer one frame per addon for events and dispatch by event name.
- Use `COMBAT_LOG_EVENT_UNFILTERED` with `CombatLogGetCurrentEventInfo()`.
- Prefer `RegisterUnitEvent` for unit events when the relevant unit set is known.
- Unregister events that are no longer needed.
- Avoid `OnUpdate` unless throttled.

## Performance Rules

- Throttle `OnUpdate` work with an accumulator.
- Avoid table allocation in hot paths such as combat log handlers and `OnUpdate`; reuse tables and `wipe(t)`.
- Cache frequently used globals as locals at chunk top.
- Avoid string concatenation in hot loops; prefer prebuilt strings or `table.concat`.
- Avoid `pairs` over large tables every frame.

## Scanning

Design: `.agents/scan-plan.md`. The modules are in `Src/Scan/`.

- Events never scan. A handler in `Src/Scan/ScanEvents.lua` marks the domain it affects with
  `scanSchedulerModule:MarkDirty(domain, unitId)`; UI and settings code calls `scanSchedulerModule:Request(reason)`.
  Nothing rescans by itself: a setting which is changed without a `Request` has no effect until some event.
- Only the readers (`RosterScan`, `AuraScan`, `BagScan`, `PlayerStateScan`, `RangeScan`) read the game state, and
  only through `Src/KvLib/` (`KvEnv`, `KvUnit`, `KvPlayer`, `KvEvents`). Evaluation (`ScanEvaluate`, `BuffChecks`)
  and the task builders (`Src/Task/`) read the snapshots. luacheck reports a raw WoW API call in these files as an
  undefined global; add a wrapper to `Src/KvLib/` instead of the global to the allowed list.
- A wrapper in `Src/KvLib/` returns plain values or says the value is unreadable. Callers do not test for secret
  values themselves.
- A condition which becomes true with time (a buff running out, a cooldown ending) calls
  `scanSchedulerModule:WakeAt(time, domain)`. Do not add repeating timers or polling.
- A reader increments its snapshot `version` only when the data changed; the pass skips evaluation when no version
  moved. Reuse tables in readers; no table per aura, per bag slot or per pass.
- Scan results go into `BomScanResult` (`Src/Scan/ScanResult.lua`), never onto a `BomBuffDefinition`.
- Side effects decided by a scan (cancel a buff, switch tracking on) are listed in the result and carried out by
  `ScanEffects:Run`, not during evaluation.

## Saved Variables

- Declare saved variables in TOC metadata.
- Saved variable globals are populated after `ADDON_LOADED`; do not read them at file scope.
- Migrate saved variable schemas by version field. Do not silently overwrite user data.

## Frame And XML Conventions

- Source for Blizzard Interface LUA sources of WoW Camelot (Forever) is at 
  `F:\Projects\WowAddons\WowInterface\Camelot\BlizzardInterfaceCode\`
- Name frames only when external code needs `_G["FrameName"]` access.
- Use templates such as `UIPanelButtonTemplate` and `BackdropTemplate` as appropriate. TBC 2.5.x requires explicit `BackdropTemplate` for backdrop support.
- Do not use `TOOLTIP` strata for normal UI.

## Library Usage

- Access libraries through LibStub, for example `local AceGUI = LibStub("AceGUI-3.0")`.
- Prefer libraries known to support Classic Era and TBC Classic, including Ace3, LibSharedMedia-3.0, LibDataBroker-1.1, LibDBIcon-1.0, and CallbackHandler-1.0.
- Embed libraries unless the TOC explicitly declares dependencies or optional dependencies.

## Lua Style

- Local by default.
- Start Lua files with `local addonName, ns = ...` when adding new files that follow the addon pattern.
- Export through `ns`; avoid globals unless required for external addon integration.
- Use 2-space indentation and no tabs in Lua.
- Use standard function signature spacing: `function foo(a, b, c)`.
- Comments should explain non-obvious why: combat lockdown workarounds, version quirks, taint avoidance, or tricky compatibility behavior.

## Build And Repo Notes

- `wowaddon.py` is the Python build/install tool. It writes flavor TOCs, installs addon files, and builds release zips.
- `toc_template.toc` is the authoritative load-order template for generated TOC files.
- When adding a module, update `Src/EarlyBoot.lua` and ensure the module is included in the TOC load order.
- `CHANGELOG.md` is shown in the game by the What's new window (`Src/Ui/WhatsNew.lua`). `wowaddon.py` writes it
  into the git-ignored `Src/Changelog.lua` on every install or zip. Write each point as
  `- **Short title phrase.** What changed.`; the window shows the title phrase in red and `` `code` `` as a
  command. Only the first top-level section is shown, not the legacy changelog.
- `luacheck Src Tests` must report 0 warnings with the committed `.luacheckrc`. Prefix intentionally unused
  values with `_`, and add new WoW API globals to `stds.wow` there. On Windows there is no launcher:
  run `lua "%APPDATA%\luarocks\bin\luacheck"` with `LUA_PATH` set (see `.agents/luacheck-plan.md`).
- Run the tests with `lua Tests/<name>.lua` from the repository root.
- Tests check behaviour, not text: do not add tests for task wording, labels, translations or other UI text.
