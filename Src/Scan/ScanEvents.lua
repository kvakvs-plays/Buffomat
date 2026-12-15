local addonName, ns = ...

-- Game events which change what a scan would find. A handler only marks the domain it
-- affects as dirty in the scheduler; it never scans. See .agents/scan-plan.md section 4.

---@class ScanEventsModule
---@field dispatcher KvEventDispatcher
---@field isPlayerInGroup boolean Group membership at the last roster event
---@field outsiderName string? Name of the targeted player outside the group, with BuffTarget on
---@field aurasForGroup boolean? UNIT_AURA is registered for all units, not only the player and pet
---@field modifierWatch boolean? A task waits for a modifier key; set by the pass
---@field inCombat boolean? Between the combat start and end events
local module = LibStub("Buffomat-ScanEvents") --[[@as ScanEventsModule]]

local constModule = LibStub("Buffomat-Const") --[[@as ConstModule]]
local envModule = LibStub("KvLibShared-Env") --[[@as KvSharedEnvModule]]
local kvEventsModule = LibStub("KvLibShared-Events") --[[@as KvEventsModule]]
local kvPlayerModule = LibStub("KvLibShared-Player") --[[@as KvPlayerModule]]
local kvUnitModule = LibStub("KvLibShared-Unit") --[[@as KvUnitModule]]
local playerStateModule = LibStub("Buffomat-PlayerStateScan") --[[@as PlayerStateScanModule]]
local rosterScanModule = LibStub("Buffomat-RosterScan") --[[@as RosterScanModule]]
local scheduler = LibStub("Buffomat-ScanScheduler") --[[@as ScanSchedulerModule]]
local taskListModule = LibStub("Buffomat-TaskList") --[[@as TaskListModule]]
local scanEffectsModule = LibStub("Buffomat-ScanEffects") --[[@as ScanEffectsModule]]

module.isPlayerInGroup = false

---Whether the scan reads this unit. Unit events also fire for nameplates, the focus
---and strangers; those must cost one table lookup and nothing else.
---@param unitId string?
---@return boolean
local function isScannedUnit(unitId)
  return unitId ~= nil and rosterScanModule.roster.byUnitId[unitId] ~= nil
end

local function onRosterChanged()
  scheduler:MarkDirty("roster")
  module:RegisterAuraEvent()

  local inGroup = kvUnitModule.IsInGroup()
  if module.isPlayerInGroup ~= inGroup then
    module.isPlayerInGroup = inGroup
    if not inGroup then
      scanEffectsModule:MaybeResetWatchGroups()
    end
  end
end

---Raid pets are not scanned, so only the player's and the party's pets matter.
---@param unitId string Owner of the pet
local function onUnitPet(_event, unitId)
  if isScannedUnit(unitId) and not rosterScanModule.roster.isRaid or unitId == "player" then
    scheduler:MarkDirty("roster")
  end
  if unitId == "player" then
    scheduler:MarkDirty("player") -- some buffs depend on which pet is out
  end
end

---@param unitId string
---@param updateInfo table? What changed, on clients which say
local function onUnitAura(_event, unitId, updateInfo)
  if not isScannedUnit(unitId) or not kvUnitModule.AuraUpdateTouchesBuffs(updateInfo) then
    return
  end
  scheduler:MarkUnit(unitId)
  if unitId == "player" then
    scheduler:MarkDirty("player") -- mounts, stealth and forms are auras too
  end
end

---A member's name and class can arrive after the member: the roster was built with a
---placeholder and has to be built again.
---@param unitId string
local function onUnitName(_event, unitId)
  if isScannedUnit(unitId) then
    scheduler:MarkDirty("roster")
  end
end

---@param unitId string
local function onUnitStatus(_event, unitId)
  if isScannedUnit(unitId) then
    scheduler:MarkDirty("status", unitId)
  end
end

local function onPlayerLifeChanged()
  scheduler:MarkUnit("player")
  scheduler:MarkDirty("player")
end

local function onReadyCheck()
  scheduler:MarkDirty("auras")
  scheduler:MarkDirty("status")
end

local function onBagsChanged()
  scheduler:MarkDirty("bags")
  scheduler:MarkDirty("bagCooldowns")
end

local function onBagCooldown()
  scheduler:MarkDirty("bagCooldowns")
end

local function onEquipmentChanged()
  scheduler:MarkDirty("weapon")
end

local function onPlayerStateChanged()
  scheduler:MarkDirty("player")
end

---Members are compared with the player's zone, so every status is stale in a new zone.
local function onZoneChanged()
  scheduler:MarkDirty("player")
  scheduler:MarkDirty("status")
end

---@param powerType string
local function onPlayerPower(_event, _unitId, powerType)
  if powerType ~= "MANA" then
    return
  end
  -- Only interesting once there is enough mana for the cheapest spell that was too expensive
  local limit = playerStateModule.manaWakeLimit
  local mana = envModule.UnitPower("player", 0)
  if limit ~= nil and mana ~= nil and limit <= mana then
    scheduler:MarkDirty("player")
  end
end

---@param event string
local function onCastStart(event)
  playerStateModule.casting = event == "UNIT_SPELLCAST_CHANNEL_START" and "channel" or "cast"
  if not InCombatLockdown() then
    -- Keeps the same macro from casting again when the player mashes the key
    taskListModule:WipeMacro(nil)
  end
  scheduler:MarkDirty("settings")
end

local function onCastStop()
  playerStateModule.casting = nil
  BuffomatAddon.checkForError = false
  scheduler:MarkDirty("settings")
  scheduler:MarkDirty("player") -- mana was spent
end

local function onCastResult()
  BuffomatAddon.checkForError = false
  scheduler:MarkDirty("settings")
  scheduler:MarkDirty("player")
end

---With the BuffTarget option a targeted player outside the group is scanned like a member.
local function onTargetChanged()
  if not BuffomatShared.BuffTarget then
    return
  end
  local name
  if kvUnitModule.IsBuffableOutsider("target") then
    name = kvUnitModule.GetName("target")
  end
  if name ~= module.outsiderName then
    module.outsiderName = name
    scheduler:MarkDirty("roster")
    scheduler:MarkUnit("target")
  end
end

---Tasks which wait for a held modifier key change with the key. Alt also means
---"try again": the pass forgets skipped members and declined resurrections.
local function onModifierChanged()
  if kvPlayerModule.IsAltKeyDown() then
    rosterScanModule:ForgetResurrections()
    scanEffectsModule:ClearSkip()
    scheduler:MarkAllDirty("altKey")
  elseif module.modifierWatch then
    scheduler:Request("modifierKey")
  end
end

local function onCombatStart()
  scheduler:OnCombatStart()
  -- Auras change constantly in combat and nothing is read until it ends
  module.inCombat = true
  module.dispatcher:Off("UNIT_AURA")
end

local function onCombatEnd()
  module.inCombat = false
  module:RegisterAuraEvent()
  scheduler:OnCombatEnd()
end

local function onLoadingStart()
  scheduler:OnLoadingStart()
end

local function onLoadingEnd()
  scheduler:OnLoadingEnd(constModule.LOADING_SCREEN_TIMEOUT)
end

local function onRestrictionChanged()
  -- Nothing is read here: during this event the restriction which is about to begin
  -- still reports inactive. The pass runs from the scheduler timer.
  scheduler:MarkAllDirty("restrictionChanged")
end

---Alone, only the player and pet matter and the client can filter for them. In a group,
---or when a target outside the group is buffed, every unit event arrives and is filtered
---by the roster.
function module:RegisterAuraEvent()
  if self.inCombat then
    return -- a roster change in combat must not bring the event back; the end of combat does
  end
  local forGroup = kvUnitModule.IsInGroup() or BuffomatShared.BuffTarget == true
  if forGroup == self.aurasForGroup and self.dispatcher:IsRegistered("UNIT_AURA") then
    return
  end
  self.aurasForGroup = forGroup
  if forGroup then
    self.dispatcher:On("UNIT_AURA", onUnitAura)
  else
    self.dispatcher:OnUnit("UNIT_AURA", onUnitAura, "player", "pet")
  end
end

---Take mana events only while a task waits for mana.
---@param watch boolean
function module:SetManaWatch(watch)
  if watch == self.dispatcher:IsRegistered("UNIT_POWER_UPDATE") then
    return
  end
  if watch then
    self.dispatcher:OnUnit("UNIT_POWER_UPDATE", onPlayerPower, "player")
  else
    self.dispatcher:Off("UNIT_POWER_UPDATE")
  end
end

---Register the scan events. Called once, when the addon is enabled.
function module:Init()
  local dispatcher = kvEventsModule.NewDispatcher()
  self.dispatcher = dispatcher
  self.isPlayerInGroup = kvUnitModule.IsInGroup()
  self.inCombat = InCombatLockdown() == true

  -- Roster
  for _, event in ipairs({ "GROUP_ROSTER_UPDATE", "GROUP_JOINED", "GROUP_LEFT", "RAID_ROSTER_UPDATE",
    "PLAYER_ROLES_ASSIGNED" }) do
    dispatcher:On(event, onRosterChanged)
  end
  dispatcher:On("UNIT_PET", onUnitPet)
  dispatcher:On("UNIT_NAME_UPDATE", onUnitName)

  -- Auras and member status
  self:RegisterAuraEvent()
  dispatcher:On("UNIT_CONNECTION", onUnitStatus)
  dispatcher:On("INCOMING_RESURRECT_CHANGED", onUnitStatus)
  for _, event in ipairs({ "PLAYER_DEAD", "PLAYER_ALIVE", "PLAYER_UNGHOST" }) do
    dispatcher:On(event, onPlayerLifeChanged)
  end
  dispatcher:On("READY_CHECK", onReadyCheck)

  -- Bags. Whether BAG_UPDATE_DELAYED follows every change differs between clients, so both
  -- are taken; a burst of BAG_UPDATE still becomes one pass.
  dispatcher:On("BAG_UPDATE_DELAYED", onBagsChanged)
  dispatcher:On("BAG_UPDATE", onBagsChanged)
  dispatcher:On("TRADE_CLOSED", onBagsChanged)
  dispatcher:On("BAG_UPDATE_COOLDOWN", onBagCooldown)

  -- Equipped gear, durability and temporary weapon enchants
  dispatcher:OnUnit("UNIT_INVENTORY_CHANGED", onEquipmentChanged, "player")
  dispatcher:On("PLAYER_EQUIPMENT_CHANGED", onEquipmentChanged)
  dispatcher:On("UPDATE_INVENTORY_DURABILITY", onEquipmentChanged)
  dispatcher:On("WEAPON_ENCHANT_CHANGED", onEquipmentChanged)

  -- Player state
  for _, event in ipairs({ "UPDATE_SHAPESHIFT_FORM", "PLAYER_UPDATE_RESTING", "ZONE_CHANGED_INDOORS",
    "MINIMAP_UPDATE_TRACKING", "PLAYER_MOUNT_DISPLAY_CHANGED", "UPDATE_STEALTH",
    "MINIMAP_UPDATE_ZOOM",                                -- the only sign of walking indoors or outdoors
    "PLAYER_CONTROL_LOST", "PLAYER_CONTROL_GAINED" }) do -- control is lost and gained with a taxi ride
    dispatcher:On(event, onPlayerStateChanged)
  end
  dispatcher:On("ZONE_CHANGED", onZoneChanged)
  dispatcher:On("ZONE_CHANGED_NEW_AREA", onZoneChanged)
  dispatcher:OnUnit("UNIT_ENTERED_VEHICLE", onPlayerStateChanged, "player")
  dispatcher:OnUnit("UNIT_EXITED_VEHICLE", onPlayerStateChanged, "player")
  dispatcher:OnUnit("UNIT_FACTION", onPlayerStateChanged, "player") -- the PvP flag

  -- Casting
  dispatcher:OnUnit("UNIT_SPELLCAST_START", onCastStart, "player")
  dispatcher:OnUnit("UNIT_SPELLCAST_CHANNEL_START", onCastStart, "player")
  dispatcher:OnUnit("UNIT_SPELLCAST_STOP", onCastStop, "player")
  dispatcher:OnUnit("UNIT_SPELLCAST_CHANNEL_STOP", onCastStop, "player")
  for _, event in ipairs({ "UNIT_SPELLCAST_SUCCEEDED", "UNIT_SPELLCAST_INTERRUPTED", "UNIT_SPELLCAST_FAILED" }) do
    dispatcher:OnUnit(event, onCastResult, "player")
  end

  dispatcher:On("PLAYER_TARGET_CHANGED", onTargetChanged)
  dispatcher:On("MODIFIER_STATE_CHANGED", onModifierChanged)

  -- Gates
  dispatcher:On("PLAYER_REGEN_DISABLED", onCombatStart)
  dispatcher:On("PLAYER_REGEN_ENABLED", onCombatEnd)
  dispatcher:On("LOADING_SCREEN_ENABLED", onLoadingStart)
  dispatcher:On("PLAYER_LEAVING_WORLD", onLoadingStart)
  dispatcher:On("PLAYER_ENTERING_WORLD", onLoadingEnd)
  dispatcher:On("LOADING_SCREEN_DISABLED", onLoadingEnd)
  if envModule.supportsAuraRestrictions then
    dispatcher:On("ADDON_RESTRICTION_STATE_CHANGED", onRestrictionChanged)
  end
end
