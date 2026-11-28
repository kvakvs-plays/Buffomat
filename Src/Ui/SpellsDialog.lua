---@diagnostic disable: invisible
--
-- Module implements AceGUI dialog for choosing spells and spell settings.
-- Replaces the classic Buffomat spells tab.
--
-- The window is a scrolling list: the profile selector, the raid group selector, then one block per buff
-- category. A category is a heading with a show/hide checkbox and a table of buffs with the columns
-- icon | on/off | name | extra text | buttons. The text columns are as wide as their longest text, but the
-- name never takes more than NAME_MAX_SHARE and the extra text never more than EXTRA_MAX_SHARE of the list
-- width; longer text is cut with an ellipsis and shown in full in a tooltip.
--

---@class SpellsDialogContext
---@field playerIsHorde boolean

---One buff table: the cells which decide the widths of its text columns
---@class SpellsDialogColumns
---@field nameCells AceGUIWidget[] Name labels, one per row
---@field extraCells AceGUIWidget[] Extra text labels, only of the rows which have extra text
---@field controlsWidth number Width of the widest row of buttons

---@class SpellsDialogModule
---@field dialog AceGUIWidget|nil AceGUI frame containing the spells list
---@field scrollFrame AceGUIWidget|nil AceGUI scroll frame containing the spells list
---@field context SpellsDialogContext|nil
---@field useProfileName ProfileName The profile whose choices are shown
---@field frameStatus table Size and position of the window, kept until reload
---@field generation number Incremented on every rebuild; a text which arrives late for an old list is dropped
---@field filling boolean|nil True while the list is being built: one layout is done at the end
---@field layoutQueued boolean|nil
---@field rebuildQueued boolean|nil

local module = LibStub("Buffomat-SpellsDialog") --[[@as SpellsDialogModule]]

local _t = LibStub("Buffomat-Languages") --[[@as LanguagesModule]]
local allBuffsModule = LibStub("Buffomat-AllBuffs") --[[@as AllBuffsModule]]
local buffomatModule = LibStub("Buffomat-Buffomat") --[[@as BuffomatModule]]
local constModule = LibStub("Buffomat-Const") --[[@as ConstModule]]
local envModule = LibStub("KvLibShared-Env") --[[@as KvSharedEnvModule]]
local forceTargetDialogModule = LibStub("Buffomat-ForceTargetDialog") --[[@as ForceTargetDialogModule]]
local libGUI = LibStub("AceGUI-3.0")
local ngStringsModule = LibStub("Buffomat-NgStrings") --[[@as NgStringsModule]]
local ngToolboxModule = LibStub("Buffomat-NgToolbox") --[[@as NgToolboxModule]]
local profileModule = LibStub("Buffomat-Profile") --[[@as ProfileModule]]
local texturesModule = LibStub("Buffomat-Textures") --[[@as TexturesModule]]
local scanSchedulerModule = LibStub("Buffomat-ScanScheduler") --[[@as ScanSchedulerModule]]
local characterSettingsModule = LibStub("Buffomat-CharacterSettings") --[[@as CharacterSettingsModule]]

local math_ceil, math_max, math_min = math.ceil, math.max, math.min

local NAME_MAX_SHARE = 0.5 -- of the list width
local EXTRA_MAX_SHARE = 0.4 -- of the list width
local MIN_TEXT_WIDTH = 40 -- a text column is never squeezed below this
local ICON_COLUMN_WIDTH = 24
local CHECK_COLUMN_WIDTH = 24
local TOGGLE_WIDTH = 24
local TOGGLE_HEIGHT = 20
local COLUMN_SPACING = 4
local COLUMN_COUNT = 5
local FIXED_WIDTH = ICON_COLUMN_WIDTH + CHECK_COLUMN_WIDTH + COLUMN_SPACING * (COLUMN_COUNT - 1)
local TABLE_LAYOUT = "BuffomatSpellTable"
local COLUMNS_KEY = "bomColumns"
local INSET_GROUP = "BuffomatInsetGroup"
local INSET_PADDING = 6 -- between the border and the buffs
local INSET_MARGIN_BOTTOM = 6 -- below the border, before the next category
local HEADING_CHECKBOX_WIDTH = 32

module.frameStatus = module.frameStatus or { width = 650, height = 400 }
module.generation = module.generation or 0

---A choice in this dialog changes what the next scan decides; nothing else tells the scanner.
local function settingChanged()
  scanSchedulerModule:Request("spellsDialog")
end

--region Text columns

---@param fontString FontString
---@return number Width of the whole text on one line, whatever width the font string has now
local function naturalTextWidth(fontString)
  local width
  if fontString.GetUnboundedStringWidth then
    width = fontString:GetUnboundedStringWidth()
  else
    fontString:SetWidth(0) -- unbounded; the label widget sets the width again in the next layout
    width = fontString:GetStringWidth()
  end
  -- A little room, or rounding cuts a text which fits exactly
  return math_ceil(width or 0) + 2
end

---@param cell AceGUIWidget A text cell made by createTextCell
---@param text string
local function setCellText(cell, text)
  cell:SetText(text)
  cell:SetUserData("fullText", text)
  cell:SetUserData("naturalWidth", naturalTextWidth(cell.label))
  cell:SetUserData("shownWidth", nil) -- the next layout sets the width again
end

---@param cell AceGUIWidget
local function showCellTooltip(cell)
  local isCut = (cell:GetUserData("naturalWidth") or 0) > (cell:GetUserData("shownWidth") or 0)
  local description = cell:GetUserData("description")
  if not (isCut or description) then
    return
  end

  GameTooltip:SetOwner(cell.frame, "ANCHOR_RIGHT")
  if isCut then
    GameTooltip:AddLine(cell:GetUserData("fullText"))
  end
  if description then
    GameTooltip:AddLine(description, 1, 1, 1, true)
  end
  GameTooltip:Show()
end

---The label widgets are pooled and shared with other addons: give the wrapping back
---@param cell AceGUIWidget
local function restoreWordWrap(cell)
  cell.label:SetWordWrap(true)
end

---A one-line label which cuts a text wider than its column and shows the whole text in a tooltip.
---@param cells AceGUIWidget[] The column which the cell is added to
---@return AceGUIWidget
local function createTextCell(cells)
  local cell = libGUI:Create("InteractiveLabel")
  cell:SetFontObject(GameFontHighlight)
  cell.label:SetWordWrap(false)
  cell:SetCallback("OnRelease", restoreWordWrap)
  cell:SetCallback("OnEnter", showCellTooltip)
  cell:SetCallback("OnLeave", function() GameTooltip:Hide() end)
  setCellText(cell, "")
  tinsert(cells, cell)
  return cell
end

---Fills a table cell which has nothing to show; the table layout places children by their order.
---@return AceGUIWidget
local function createEmptyCell()
  local cell = libGUI:Create("Label")
  cell:SetWidth(1)
  return cell
end

---@param cells AceGUIWidget[]
---@return number
local function widestText(cells)
  local widest = 0
  for _, cell in ipairs(cells) do
    widest = math_max(widest, cell:GetUserData("naturalWidth") or 0)
  end
  return widest
end

---@param cells AceGUIWidget[]
---@param maxWidth number
local function limitCellWidths(cells, maxWidth)
  for _, cell in ipairs(cells) do
    local width = math_max(1, math_min(cell:GetUserData("naturalWidth") or 0, maxWidth))
    if cell:GetUserData("shownWidth") ~= width then
      cell:SetUserData("shownWidth", width)
      cell:SetWidth(width)
    end
  end
end

---Sets the widths of the text cells of one table. The table layout then makes each column as wide as its
---widest cell.
---@param columns SpellsDialogColumns
---@param listWidth number
local function fitTextColumns(columns, listWidth)
  local nameWidth = math_min(widestText(columns.nameCells), listWidth * NAME_MAX_SHARE)
  local extraWidth = math_min(widestText(columns.extraCells), listWidth * EXTRA_MAX_SHARE)

  -- The buttons keep their width so they stay in one line; the texts share what is left
  local freeWidth = math_max(0, listWidth - FIXED_WIDTH - columns.controlsWidth)
  if nameWidth + extraWidth > freeWidth then
    local scale = freeWidth / (nameWidth + extraWidth)
    nameWidth = nameWidth * scale
    extraWidth = extraWidth * scale
  end

  limitCellWidths(columns.nameCells, math_max(MIN_TEXT_WIDTH, nameWidth))
  limitCellWidths(columns.extraCells, math_max(MIN_TEXT_WIDTH, extraWidth))
end

local tableLayout = libGUI:GetLayout("Table")

-- The AceGUI table layout with the text columns limited first. It runs on every resize of the window.
libGUI:RegisterLayout(TABLE_LAYOUT, function(content, children)
  local columns = content.obj:GetUserData(COLUMNS_KEY) --[[@as SpellsDialogColumns|nil]]
  if columns then
    fitTextColumns(columns, content:GetWidth() or content.width or 0)
  end
  tableLayout(content, children)
end)

--endregion

--region Inset group

-- A container with an inset border and a dark background around its children. Unlike the AceGUI
-- InlineGroup it has no title and so no empty line above the border.

local function insetWidthSet(self, width)
  local content = self.content
  local contentWidth = math_max(0, width - INSET_PADDING * 2)
  content:SetWidth(contentWidth)
  content.width = contentWidth
end

local function insetHeightSet(self, height)
  local content = self.content
  local contentHeight = math_max(0, height - INSET_PADDING * 2 - INSET_MARGIN_BOTTOM)
  content:SetHeight(contentHeight)
  content.height = contentHeight
end

local function insetLayoutFinished(self, _width, height)
  if self.noAutoHeight then
    return
  end
  self:SetHeight((height or 0) + INSET_PADDING * 2 + INSET_MARGIN_BOTTOM)
end

local function insetAcquire(self)
  self:SetWidth(300)
  self:SetHeight(100)
end

local insetBackdrop = {
  bgFile = "Interface\\ChatFrame\\ChatFrameBackground",
  edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
  tile = true,
  tileSize = 16,
  edgeSize = 12,
  insets = { left = 2, right = 2, top = 2, bottom = 2 },
}

libGUI:RegisterWidgetType(INSET_GROUP, function()
  local frame = CreateFrame("Frame", nil, UIParent)
  frame:SetFrameStrata("FULLSCREEN_DIALOG")

  -- TBC 2.5.x has no backdrop without the template
  local border = CreateFrame("Frame", nil, frame, "BackdropTemplate")
  border:SetPoint("TOPLEFT", 0, 0)
  border:SetPoint("BOTTOMRIGHT", 0, INSET_MARGIN_BOTTOM)
  border:SetBackdrop(insetBackdrop)
  border:SetBackdropColor(0, 0, 0, 0.4)
  border:SetBackdropBorderColor(0.4, 0.4, 0.4)

  local content = CreateFrame("Frame", nil, border)
  content:SetPoint("TOPLEFT", INSET_PADDING, -INSET_PADDING)
  content:SetPoint("BOTTOMRIGHT", -INSET_PADDING, INSET_PADDING)

  return libGUI:RegisterAsContainer({
    frame = frame,
    content = content,
    type = INSET_GROUP,
    OnAcquire = insetAcquire,
    OnWidthSet = insetWidthSet,
    OnHeightSet = insetHeightSet,
    LayoutFinished = insetLayoutFinished,
  })
end, 1)

--endregion

--region Window

---@param profileName ProfileName|nil The profile to show; the current profile if nil
---@return boolean shown
function module:Show(profileName)
  if allBuffsModule.selectedBuffs == nil then
    return false
  end

  if InCombatLockdown() then
    return false
  end

  self:Hide()
  self.useProfileName = profileName or buffomatModule.currentProfileName

  local dialog = libGUI:Create("Frame")
  self.dialog = dialog
  dialog:SetLayout("Fill")
  dialog:SetStatusTable(self.frameStatus) -- size and position as the player left them
  dialog:SetCallback("OnClose", function() module:Hide() end)
  dialog:Show()

  local scrollFrame = libGUI:Create("ScrollFrame")
  self.scrollFrame = scrollFrame
  scrollFrame:SetLayout("List")
  dialog:AddChild(scrollFrame)

  self:Fill()
  return true
end

function module:Hide()
  forceTargetDialogModule:Hide()

  local dialog = self.dialog
  if dialog then
    self.generation = self.generation + 1
    self.dialog = nil
    self.scrollFrame = nil
    self.context = nil
    dialog:Release() -- releases all children too
  end
end

---Builds the content of the window for `self.useProfileName`.
function module:Fill()
  local scrollFrame = self.scrollFrame
  if not (self.dialog and scrollFrame) then
    return
  end

  self.generation = self.generation + 1
  self.context = {
    playerIsHorde = UnitFactionGroup("player") == "Horde",
  } ---@type SpellsDialogContext

  self.dialog:SetTitle(string.format(_t("title.SpellsWindow"),
    characterSettingsModule:LocalizedProfileName(self.useProfileName)))

  -- One layout at the end, not one per added widget
  self.filling = true
  scrollFrame:PauseLayout()

  self:AddProfileSelector()
  self:AddGroupScanSelector()
  self:AddCategories()

  self.filling = nil
  scrollFrame:ResumeLayout()
  scrollFrame:DoLayout()
end

---Builds the list again in the same window, after a choice which changes what is listed.
---Waits for the next frame: the caller is a callback of a widget which the rebuild releases.
function module:QueueRebuild()
  if self.rebuildQueued then
    return
  end
  self.rebuildQueued = true

  C_Timer.After(0, function()
    module.rebuildQueued = nil
    -- The dialog can be closed meanwhile; widgets may not be created in combat
    if module.scrollFrame and not InCombatLockdown() then
      forceTargetDialogModule:Hide()
      module.scrollFrame:ReleaseChildren()
      module:Fill()
    end
  end)
end

---A text which arrived from the server after the list was built changes the column widths.
function module:QueueLayout()
  if self.filling or self.layoutQueued then
    return
  end
  self.layoutQueued = true

  C_Timer.After(0, function()
    module.layoutQueued = nil
    if module.scrollFrame then
      module.scrollFrame:DoLayout()
    end
  end)
end

--endregion

--region Window header: profile and raid groups

function module:AddProfileSelector()
  local profileSelector = libGUI:Create("Dropdown")
  profileSelector:SetWidth(250)
  profileSelector:SetLabel(_t("label.SpellsDialog.ProfileSelector"))

  for _, profileName in ipairs(characterSettingsModule.profileNames) do
    profileSelector:AddItem(profileName, characterSettingsModule:LocalizedProfileName(profileName))
  end

  profileSelector:SetValue(self.useProfileName)

  profileSelector:SetCallback("OnValueChanged", function(_control, _callbackName, value)
    module.useProfileName = value
    module:QueueRebuild()
  end)

  self.scrollFrame:AddChild(profileSelector)
end

function module:AddGroupScanSelector()
  local frame = libGUI:Create("SimpleGroup")
  frame:SetLayout("Flow")
  frame:SetFullWidth(true)
  self.scrollFrame:AddChild(frame)

  local label = libGUI:Create("Label")
  label:SetText(buffomatModule:Color("aaaaaa", _t("label.SpellsDialog.GroupScanSelector")))
  label:SetWidth(naturalTextWidth(label.label) + COLUMN_SPACING)
  frame:AddChild(label)

  -- Add "Watch Group #" buttons
  for i = 1, 8 do
    local toggle = ngToolboxModule:CreateToggle(
      string.format(_t("tooltip.SpellsDialog.watchGroup"), i),
      TOGGLE_WIDTH, TOGGLE_HEIGHT,
      texturesModule.ICON_SETTING_ON,
      texturesModule.ICON_SETTING_OFF,
      function() return BuffomatCharacter.WatchGroup[i] end,
      function(value)
        BuffomatCharacter.WatchGroup[i] = value
        settingChanged()
      end
    )
    frame:AddChild(toggle)
  end
end

--endregion

--region Categories

function module:CategoryLabel(catId)
  if not catId then
    return _t("Category_none")
  end
  return _t("Category_" .. catId)
end

---@param category BuffCategoryName
---@return boolean
function module:CategoryIsHidden(category)
  return BuffomatCharacter.BuffCategoriesHidden[category] == true
end

---Adds a block for every category which has buffs: the heading, and the buffs unless the category is hidden.
function module:AddCategories()
  local buffsByCategory = {} ---@type {[BuffCategoryName]: BomBuffDefinition[]}
  for _, buffDef in ipairs(allBuffsModule.selectedBuffs) do
    local buffs = buffsByCategory[buffDef.category]
    if not buffs then
      buffs = {}
      buffsByCategory[buffDef.category] = buffs
    end
    tinsert(buffs, buffDef)
  end

  for _, cat in ipairs(allBuffsModule.buffCategories) do
    local buffs = buffsByCategory[cat]
    if buffs then
      self:AddCategoryHeading(cat)
      if not self:CategoryIsHidden(cat) then
        self:AddBuffTable(buffs)
      end
    end
  end
end

---The category name and the checkbox which shows or hides the buffs of the category
---@param cat BuffCategoryName
function module:AddCategoryHeading(cat)
  local headingPanel = libGUI:Create("SimpleGroup")
  headingPanel:SetLayout("Flow")
  headingPanel:SetFullWidth(true)
  self.scrollFrame:AddChild(headingPanel)

  local label = libGUI:Create("Label")
  -- The game fonts have no bold variant; the thick outline makes the letters heavier
  label:SetFont("Fonts\\FRIZQT__.TTF", 16, "THICKOUTLINE")
  label:SetText(buffomatModule:Color("ffffff", self:CategoryLabel(cat)))
  label:SetWidth(naturalTextWidth(label.label) + COLUMN_SPACING)
  headingPanel:AddChild(label)

  local showCategoryCheckbox = libGUI:Create("CheckBox")
  showCategoryCheckbox:SetWidth(HEADING_CHECKBOX_WIDTH)
  showCategoryCheckbox:SetValue(not self:CategoryIsHidden(cat))
  showCategoryCheckbox:SetLabel("")
  showCategoryCheckbox:SetCallback("OnValueChanged", function(_control, _callbackName, value)
    BuffomatCharacter.BuffCategoriesHidden[cat] = not value
    module:QueueRebuild()
  end)
  headingPanel:AddChild(showCategoryCheckbox)
end

---The buffs of one category as a table in an inset border: icon | on/off | name | extra text | buttons
---@param buffs BomBuffDefinition[]
function module:AddBuffTable(buffs)
  local columns = { nameCells = {}, extraCells = {}, controlsWidth = 0 } ---@type SpellsDialogColumns

  local buffTable = libGUI:Create(INSET_GROUP)
  buffTable:SetFullWidth(true)
  buffTable:SetUserData(COLUMNS_KEY, columns)
  buffTable:SetUserData("table", {
    -- The text columns are as wide as their content, see fitTextColumns; the buttons get the rest
    columns = { ICON_COLUMN_WIDTH, CHECK_COLUMN_WIDTH, { width = 0 }, { width = 0 }, { weight = 1 } },
    spaceH = COLUMN_SPACING,
    spaceV = 0,
  })
  buffTable:SetLayout(TABLE_LAYOUT)
  buffTable:PauseLayout() -- laid out by the parent when the list is complete

  for _, buffDef in ipairs(buffs) do
    local profileBuff = profileModule:GetProfileBuff(buffDef.buffId, self.useProfileName)
    if profileBuff ~= nil then
      self:AddBuffRow(buffTable, columns, buffDef, profileBuff)
    end
  end

  buffTable:ResumeLayout()
  self.scrollFrame:AddChild(buffTable)
end

--endregion

--region Buff row

-- From a buff definition, create an icon button. For consumable buffs, the icon is
-- calculated differently. Clicking the consumable icon will print all items which
-- provide this buff from the smallest to largest value.
---@param buffDef BomBuffDefinition
---@return AceGUIWidget
function module:CreateInfoIcon(buffDef)
  local iconButton = libGUI:Create("Button")
  iconButton:SetWidth(20)
  iconButton:SetHeight(20)

  if buffDef.consumeGroupIcon then
    ngToolboxModule:SetButtonTextures(iconButton.frame, buffDef.consumeGroupIcon)
    ngToolboxModule:TooltipWithTranslationKey(iconButton, "Click to print all items which provide this buff")
    iconButton:SetCallback("OnClick", function()
      buffDef:ShowItemsProvidingBuff()
    end)
  else
    if buffDef.isConsumable then
      ngToolboxModule:TooltipLink(iconButton, "item:" .. buffDef:GetFirstItem())
    else
      ngToolboxModule:TooltipLink(iconButton, "spell:" .. buffDef.highestRankSingleId)
    end

    -- Set texture when ready, might load with a delay. The button is pooled: after a rebuild it can
    -- belong to another row or another addon.
    local generation = self.generation
    buffDef:GetIcon(function(texture)
      if generation == module.generation then
        ngToolboxModule:SetButtonTextures(iconButton.frame, texture)
      end
    end)
  end

  return iconButton
end

---The checkbox which enables the buff. For a reminder it is the account option from the Scan options page;
---for the other buffs it is the choice in the shown profile.
---@param buffDef BomBuffDefinition
---@param profileBuff PlayerBuffChoice
---@return AceGUIWidget
function module:CreateEnableCheckbox(buffDef, profileBuff)
  local checkEnabled = libGUI:Create("CheckBox")
  checkEnabled:SetLabel("")
  checkEnabled:SetWidth(CHECK_COLUMN_WIDTH)

  local settingKey = buffDef.settingKey
  if settingKey then
    checkEnabled:SetValue(BuffomatShared[settingKey] == true)
    checkEnabled:SetCallback("OnValueChanged", function(_control, _callbackName, value)
      BuffomatShared[settingKey] = value
      scanSchedulerModule:Request("spellsDialog:" .. settingKey)
    end)
    ngToolboxModule:TooltipWithTranslationKey(checkEnabled, "options.long." .. settingKey)
  else
    checkEnabled:SetValue(profileBuff.Enable)
    checkEnabled:SetCallback("OnValueChanged", function(_control, _callbackName, value)
      profileBuff.Enable = value
      settingChanged()
    end)
  end

  return checkEnabled
end

---Adds one table row, that is one widget per column. Player choices are stored separately in their profile.
---@param buffTable AceGUIWidget
---@param columns SpellsDialogColumns
---@param buffDef BomBuffDefinition
---@param profileBuff PlayerBuffChoice
function module:AddBuffRow(buffTable, columns, buffDef, profileBuff)
  buffTable:AddChild(self:CreateInfoIcon(buffDef))

  local checkEnabled = self:CreateEnableCheckbox(buffDef, profileBuff)
  buffTable:AddChild(checkEnabled)

  -- The name; a click on it is a click on the checkbox
  local nameCell = createTextCell(columns.nameCells)
  nameCell:SetCallback("OnClick", function()
    checkEnabled:ToggleChecked()
    checkEnabled:Fire("OnValueChanged", checkEnabled:GetValue())
  end)
  buffTable:AddChild(nameCell)

  if buffDef.settingKey then
    -- A reminder is named by its option and has no extra text
    setCellText(nameCell, _t("options.short." .. buffDef.settingKey))
    nameCell:SetUserData("description", _t("options.long." .. buffDef.settingKey))
    buffTable:AddChild(createEmptyCell())
  else
    setCellText(nameCell, "-")
    local generation = self.generation

    -- Called at once when the name is cached, otherwise later, when the server answers
    buffDef:GetSpellListName(function(name)
      if generation ~= module.generation then
        return -- the list was rebuilt or closed, the cell belongs to somebody else now
      end
      setCellText(nameCell, name)
      module:QueueLayout()
    end)

    local extraText = buffDef:SpellListExtraText()
    if extraText then
      local extraCell = createTextCell(columns.extraCells)
      setCellText(extraCell, buffomatModule:Color("bbbbee", extraText))
      buffTable:AddChild(extraCell)
    else
      buffTable:AddChild(createEmptyCell())
    end
  end

  self:AddControls(buffTable, columns, buffDef, profileBuff)
end

---Adds the last cell of a row: the buttons for the targets of a buff or the hands of a weapon enchantment.
---@param buffTable AceGUIWidget
---@param columns SpellsDialogColumns
---@param buffDef BomBuffDefinition
---@param profileBuff PlayerBuffChoice
function module:AddControls(buffTable, columns, buffDef, profileBuff)
  local hasClasses = buffDef:HasClasses()
  local isWeapon = buffDef.type == "weapon"

  if not (hasClasses or isWeapon) then
    buffTable:AddChild(createEmptyCell())
    return
  end

  local controls = libGUI:Create("SimpleGroup")
  controls:SetLayout("Flow")
  controls:SetFullWidth(true) -- fills the table cell
  controls:PauseLayout()

  if hasClasses then
    self:AddSelfCastToggle(controls, profileBuff)
    self:AddClassRoleToggles(controls, profileBuff)
    self:AddForceTargets(controls, buffDef, profileBuff)
  end

  if isWeapon then
    self:AddMainhandToggle(controls, profileBuff)

    -- Only warriors, rogues, dk can enchant offhand. Shamans can enchant offhand in TBC. Other classes -
    -- only mainhand/2h.
    local canEnchantOffhand = tContains({ "ROGUE", "WARRIOR", "DEATHKNIGHT" }, envModule.playerClass)
        and UnitLevel("player") >= 10
    if envModule.haveTBC and envModule.playerClass == "SHAMAN" then
      canEnchantOffhand = true
    end

    if canEnchantOffhand then
      self:AddOffhandToggle(controls, profileBuff)
    end
  end

  -- All the buttons have the same width. A little room, or rounding wraps the last button.
  columns.controlsWidth = math_max(columns.controlsWidth, #controls.children * TOGGLE_WIDTH + 4)

  controls:ResumeLayout()
  buffTable:AddChild(controls)
end

function module:AddMainhandToggle(row, profileBuff)
  local mainhandToggle = ngToolboxModule:CreateToggle(
    _t("tooltip.mainhand"),
    TOGGLE_WIDTH, TOGGLE_HEIGHT, texturesModule.ICON_MAINHAND_ON, texturesModule.ICON_MAINHAND_OFF,
    function() return profileBuff.MainHandEnable end,
    function(value)
      profileBuff.MainHandEnable = value
      settingChanged()
    end
  )
  row:AddChild(mainhandToggle)
end

function module:AddOffhandToggle(row, profileBuff)
  local offhandToggle = ngToolboxModule:CreateToggle(
    _t("tooltip.offhand"),
    TOGGLE_WIDTH, TOGGLE_HEIGHT, texturesModule.ICON_OFFHAND_ON, texturesModule.ICON_OFFHAND_OFF,
    function() return profileBuff.OffHandEnable end,
    function(value)
      profileBuff.OffHandEnable = value
      settingChanged()
    end
  )
  row:AddChild(offhandToggle)
end

---Add the toggle between casting on the player only and on the party.
---@param row AceGUIWidget The GUI panel where controls are added
---@param profileBuff PlayerBuffChoice The profile buff currently being displayed
function module:AddSelfCastToggle(row, profileBuff)
  local selfCastTooltip = ngStringsModule:FormatTexture(texturesModule.ICON_SELF_CAST_ON)
      .. " - " .. _t("TooltipSelfCastCheckbox_Self") .. "|n"
      .. ngStringsModule:FormatTexture(texturesModule.ICON_SELF_CAST_OFF)
      .. " - " .. _t("TooltipSelfCastCheckbox_Party")

  local selfcastToggle = ngToolboxModule:CreateToggle(
    selfCastTooltip,
    TOGGLE_WIDTH, TOGGLE_HEIGHT,
    texturesModule.ICON_SELF_CAST_ON,
    texturesModule.ICON_SELF_CAST_OFF,
    function() return profileBuff.SelfCast end,
    function(value)
      profileBuff.SelfCast = value
      settingChanged()
    end
  )
  row:AddChild(selfcastToggle)
end

---Add Cast-on-class checkboxes one per class, and for 2 extra roles (tank, pet)
---@param row AceGUIWidget The GUI panel where controls are added
---@param profileBuff PlayerBuffChoice The profile buff currently being displayed
function module:AddClassRoleToggles(row, profileBuff)
  for _, class in ipairs(constModule.CLASSES) do
    self:AddClassRoleToggle(row, profileBuff, class)
  end

  self:AddClassRoleToggle(row, profileBuff, "tank")
  self:AddClassRoleToggle(row, profileBuff, "pet")
end

---Creates one toggle for one class or role (call in loop)
---@param row AceGUIWidget The GUI panel where controls are added
---@param profileBuff PlayerBuffChoice The profile buff currently being displayed
---@param classOrRole ClassName
function module:AddClassRoleToggle(row, profileBuff, classOrRole)
  local hordePaladin = self.context.playerIsHorde and classOrRole == "PALADIN"
  local allianceShaman = not self.context.playerIsHorde and classOrRole == "SHAMAN"
  -- if not TBC hide paladin for horde, hide shaman for alliance
  if not (envModule.haveTBC or envModule.isForever) and (hordePaladin or allianceShaman) then
    return
  end

  local className = constModule.CLASS_NAME[ classOrRole --[[@as ClassName]] ]
  local tooltip = constModule.CLASS_ICONS[classOrRole]
      .. " - " .. _t("TooltipCastOnClass") .. ": " .. className .. "|n"
      .. ngStringsModule:FormatTexture(texturesModule.ICON_EMPTY) .. " - " .. _t("TabDoNotBuff")
      .. ": " .. className .. "|n"
      .. ngStringsModule:FormatTexture(texturesModule.ICON_DISABLED) .. " - " .. _t("TabBuffOnlySelf")

  local classToggle = ngToolboxModule:CreateToggle(
    tooltip,
    TOGGLE_WIDTH, TOGGLE_HEIGHT,
    texturesModule.CLASS_ICONS_BUNDLED[classOrRole],
    texturesModule.ICON_EMPTY,
    function() return profileBuff.Class[classOrRole] == true end,
    function(value)
      profileBuff.Class[classOrRole] = value
      settingChanged()
    end
  )
  row:AddChild(classToggle)
end

---Add two buttons: for force cast and exclude target. Clicking each button pops up a dialog
---with a list of units to choose from, add (add target) and remove (remove target) buttons.
---@param row AceGUIWidget The GUI panel where controls are added
---@param buffDef BomBuffDefinition
---@param profileBuff PlayerBuffChoice The profile buff currently being displayed
function module:AddForceTargets(row, buffDef, profileBuff)
  -- Force Cast Button (+)
  local forceToggle = ngToolboxModule:CreateButton(
    nil,
    _t("TooltipForceCastOnTarget"),
    TOGGLE_WIDTH, TOGGLE_HEIGHT, texturesModule.ICON_TARGET_ON,
    function()
      local dialog = forceTargetDialogModule:Show(
        buffDef,
        function() return profileBuff.ForceTarget end,
        function(dictionary)
          profileBuff.ForceTarget = dictionary
          settingChanged()
        end,
        _t("title.ForceTarget"),
        self.dialog
      )
      module:AttachDialog(dialog)
    end)
  row:AddChild(forceToggle)

  -- Exclude/Ignore Buff Target Button (X)
  local excludeToggle = ngToolboxModule:CreateButton(
    nil,
    _t("TooltipExcludeTarget"),
    TOGGLE_WIDTH, TOGGLE_HEIGHT, texturesModule.ICON_TARGET_EXCLUDE,
    function()
      local dialog = forceTargetDialogModule:Show(
        buffDef,
        function() return profileBuff.ExcludeTarget end,
        function(dictionary)
          profileBuff.ExcludeTarget = dictionary
          settingChanged()
        end,
        _t("title.ExcludeTarget"),
        self.dialog
      )
      module:AttachDialog(dialog)
    end)
  row:AddChild(excludeToggle)
end

---Attach the floating dialog 'dialog' to our main 'self.dialog' right side.
function module:AttachDialog(attachDialog)
  -- Instead of adding as a child, set the parent directly
  attachDialog.frame:SetParent(self.dialog.frame)

  -- Attach to the right side of the parent frame
  attachDialog.frame:ClearAllPoints()
  attachDialog.frame:SetPoint("TOPLEFT", self.dialog.frame, "TOPRIGHT", 0, 0)

  -- Make it non-movable since it should follow the parent
  attachDialog.frame:SetMovable(false)
  attachDialog.frame:SetResizable(false)
end

--endregion
