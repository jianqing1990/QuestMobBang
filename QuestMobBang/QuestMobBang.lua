local ADDON_NAME = ...
---@diagnostic disable: undefined-global, undefined-field

--[[
    QuestMobBang 核心逻辑说明
    1) 监听名称板与任务相关事件。
    2) 基于 API-only 规则判断单位是否为“疑似任务怪”。
    3) 命中规则后，在名称板顶部显示感叹号图标。
    4) 提供 /qmob 命令用于开关、调试与样式调节。
]]

-- WoW 全局 API 本地化，降低 Lua 诊断噪音并减少全局查找开销。
local CreateFrame = _G.CreateFrame
local C_NamePlate = _G.C_NamePlate
local C_QuestLog = _G.C_QuestLog
local C_Timer = _G.C_Timer
local DEFAULT_CHAT_FRAME = _G.DEFAULT_CHAT_FRAME
local GetTime = _G.GetTime
local SlashCmdList = _G.SlashCmdList
local strsplit = _G.strsplit
local UnitCanAttack = _G.UnitCanAttack
local UnitExists = _G.UnitExists
local UnitGUID = _G.UnitGUID
local UnitIsDead = _G.UnitIsDead
local UnitIsDeadOrGhost = _G.UnitIsDeadOrGhost
local UnitIsFriend = _G.UnitIsFriend
local UnitIsQuestBoss = _G.UnitIsQuestBoss

local DEFAULT_DB = {
    enabled = true,
    debug = false,
    iconSize = 20,
    yOffset = 16,
}

--[[
    运行时状态说明
    db:               SavedVariables 运行引用
    questCache:       任务缓存，避免高频全量扫描
    refreshQueued:    节流开关，防止短时间重复刷新
    plates:           已处理过的名称板集合，用于批量重布局
]]
local STATE = {
    db = nil,
    questCache = {
        hasIncompleteObjectives = false,
        trackedQuestCount = 0,
        incompleteObjectiveCount = 0,
        lastUpdatedAt = 0,
    },
    refreshQueued = false,
    plates = {},
}

local EVENT_FRAME = CreateFrame("Frame")

--- 向聊天框输出插件消息。
--- @param msg any 输出内容
local function Print(msg)
    if DEFAULT_CHAT_FRAME and DEFAULT_CHAT_FRAME.AddMessage then
        DEFAULT_CHAT_FRAME:AddMessage("|cff33ff99QuestMobBang|r: " .. tostring(msg))
        return
    end
    print("|cff33ff99QuestMobBang|r: " .. tostring(msg))
end

--- 在调试模式下输出日志。
--- @param msg any 日志内容
local function DebugPrint(msg)
    if STATE.db and STATE.db.debug then
        Print("[DEBUG] " .. tostring(msg))
    end
end

--- 初始化 SavedVariables，并合并默认配置。
--- 仅填充缺失字段，不覆盖玩家已有配置。
local function EnsureDB()
    if type(QuestMobBangDB) ~= "table" then
        QuestMobBangDB = {}
    end

    for key, value in pairs(DEFAULT_DB) do
        if QuestMobBangDB[key] == nil then
            QuestMobBangDB[key] = value
        end
    end

    STATE.db = QuestMobBangDB
end

--- 从 UnitGUID 中解析 NPC ID。
--- @param guid string|nil 单位 GUID
--- @return number|nil npcID NPC 模板 ID，解析失败返回 nil
local function ParseNpcID(guid)
    if type(guid) ~= "string" then
        return nil
    end

    local unitType, _, _, _, _, npcID = strsplit("-", guid)
    if unitType ~= "Creature" and unitType ~= "Vehicle" then
        return nil
    end

    return tonumber(npcID)
end

--- 读取暴雪名称板内部任务图标纹理。
--- @param plate table 名称板 frame
--- @return any|nil questIcon 暴雪任务图标纹理
local function GetQuestIconTexture(plate)
    if not plate or not plate.UnitFrame then
        return nil
    end

    return plate.UnitFrame.QuestIcon
end

--- 去除字符串首尾空白。
--- @param text string 输入文本
--- @return string trimmed 去空白后的文本
local function TrimText(text)
    return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

--- 为名称板创建并缓存“感叹号”纹理。
--- 该函数保证每个 plate 只创建一次纹理对象。
--- @param plate table 名称板 frame
local function SetupBangTexture(plate)
    if not plate then
        return
    end

    if plate.QuestMobBangTexture then
        return
    end

    local texture = plate:CreateTexture(nil, "OVERLAY", nil, 10)
    local atlasApplied = false
    if texture.SetAtlas then
        atlasApplied = texture:SetAtlas("QuestNormal")
    end
    if not atlasApplied then
        texture:SetTexture("Interface\\GossipFrame\\AvailableQuestIcon")
    end
    texture:SetSize(STATE.db.iconSize, STATE.db.iconSize)
    texture:SetPoint("BOTTOM", plate, "TOP", 0, STATE.db.yOffset)
    texture:Hide()

    plate.QuestMobBangTexture = texture
    STATE.plates[plate] = true
end

--- 根据当前配置重设感叹号布局。
--- @param plate table 名称板 frame
local function ApplyTextureLayout(plate)
    if not plate or not plate.QuestMobBangTexture then
        return
    end

    plate.QuestMobBangTexture:ClearAllPoints()
    plate.QuestMobBangTexture:SetPoint("BOTTOM", plate, "TOP", 0, STATE.db.yOffset)
    plate.QuestMobBangTexture:SetSize(STATE.db.iconSize, STATE.db.iconSize)
end

--- 判断单位是否应显示感叹号。
--- 设计原则：
--- 1) 先做快速短路（插件关闭、无任务、单位无效等）。
--- 2) 再做“保守命中”规则（QuestBoss / 暴雪任务图标）。
--- @param unitToken string 单位令牌（如 nameplate1）
--- @param plate table 名称板 frame
--- @return boolean shouldShow 是否显示
--- @return string reason 判定原因，用于调试
local function ShouldMarkUnit(unitToken, plate)
    if not STATE.db.enabled then
        return false, "addon_disabled"
    end

    if not STATE.questCache.hasIncompleteObjectives then
        return false, "no_active_objective"
    end

    if not unitToken or not UnitExists(unitToken) then
        return false, "unit_missing"
    end

    if UnitIsFriend("player", unitToken) then
        return false, "friendly_unit"
    end

    if not UnitCanAttack("player", unitToken) then
        return false, "cannot_attack"
    end

    if UnitIsDead(unitToken) or UnitIsDeadOrGhost(unitToken) then
        return false, "unit_dead"
    end

    -- 优先使用官方提供的任务首领标记，命中率和稳定性最高。
    if UnitIsQuestBoss and UnitIsQuestBoss(unitToken) then
        return true, "unit_is_quest_boss"
    end

    -- 复用暴雪名称板已有的任务图标状态，作为 API-only 的补充规则。
    local questIcon = GetQuestIconTexture(plate)
    if questIcon and questIcon:IsShown() then
        return true, "blizzard_quest_icon_visible"
    end

    return false, "rule_not_matched"
end

--- 刷新单个单位对应名称板上的感叹号显示状态。
--- @param unitToken string 单位令牌
local function UpdatePlate(unitToken)
    local plate = C_NamePlate.GetNamePlateForUnit(unitToken)
    if not plate then
        return
    end

    SetupBangTexture(plate)
    ApplyTextureLayout(plate)

    if not plate.QuestMobBangTexture then
        return
    end

    local shouldShow, reason = ShouldMarkUnit(unitToken, plate)
    if shouldShow then
        plate.QuestMobBangTexture:Show()
    else
        plate.QuestMobBangTexture:Hide()
    end

    if STATE.db.debug then
        local npcID = ParseNpcID(UnitGUID(unitToken))
        DebugPrint(string.format("unit=%s npcID=%s result=%s reason=%s", unitToken, tostring(npcID), tostring(shouldShow), reason))
    end
end

--- 刷新当前屏幕内所有可见名称板。
--- 用于任务缓存更新后的一次性同步。
local function RefreshAllVisiblePlates()
    local plates = C_NamePlate.GetNamePlates() or {}
    for i = 1, #plates do
        local plate = plates[i]
        if plate and plate.namePlateUnitToken then
            UpdatePlate(plate.namePlateUnitToken)
        end
    end
end

--- 构建任务缓存。
--- 当前缓存只关心“是否存在未完成目标”，
--- 作为名称板判断的前置短路条件，减少不必要计算。
local function BuildQuestCache()
    local trackedQuestCount = 0
    local incompleteObjectiveCount = 0

    -- 扫描任务日志中的未完成目标，用于快速短路不必要的名称板判断。
    local entryCount = C_QuestLog.GetNumQuestLogEntries()
    for index = 1, entryCount do
        local info = C_QuestLog.GetInfo(index)
        if info and not info.isHeader and info.questID then
            trackedQuestCount = trackedQuestCount + 1

            local objectives = C_QuestLog.GetQuestObjectives(info.questID)
            if objectives then
                for _, objective in ipairs(objectives) do
                    if objective and not objective.finished then
                        incompleteObjectiveCount = incompleteObjectiveCount + 1
                    end
                end
            end
        end
    end

    STATE.questCache.trackedQuestCount = trackedQuestCount
    STATE.questCache.incompleteObjectiveCount = incompleteObjectiveCount
    STATE.questCache.hasIncompleteObjectives = incompleteObjectiveCount > 0
    STATE.questCache.lastUpdatedAt = GetTime()

    DebugPrint(string.format("quest_cache tracked=%d incomplete=%d", trackedQuestCount, incompleteObjectiveCount))
end

--- 将任务刷新请求放入节流队列。
--- 通过短延迟合并多个事件触发，降低频繁刷新开销。
local function QueueQuestRefresh()
    if STATE.refreshQueued then
        return
    end

    STATE.refreshQueued = true
    C_Timer.After(0.2, function()
        STATE.refreshQueued = false
        BuildQuestCache()
        RefreshAllVisiblePlates()
    end)
end

--- 名称板新增时触发单板刷新。
--- @param unitToken string 单位令牌
local function OnNamePlateAdded(unitToken)
    UpdatePlate(unitToken)
end

--- 名称板移除时隐藏自定义纹理，避免残留显示。
--- @param unitToken string 单位令牌
local function OnNamePlateRemoved(unitToken)
    local plate = C_NamePlate.GetNamePlateForUnit(unitToken)
    if plate and plate.QuestMobBangTexture then
        plate.QuestMobBangTexture:Hide()
    end
end

--- 将最新配置应用到所有已注册名称板。
local function ApplyConfigToPlates()
    for plate in pairs(STATE.plates) do
        if plate and plate.QuestMobBangTexture then
            ApplyTextureLayout(plate)
        end
    end

    RefreshAllVisiblePlates()
end

--- 输出命令帮助。
local function ShowHelp()
    Print("命令: /qmob on|off|toggle|debug|size <数字>|offset <数字>|refresh")
end

--- 处理 `/qmob` 斜杠命令。
--- 支持插件开关、调试开关、图标大小与偏移调整。
--- @param msg string 用户输入参数
local function HandleSlashCommand(msg)
    msg = TrimText(msg or "")
    if msg == "" or msg == "help" then
        ShowHelp()
        return
    end

    local cmd, arg = strsplit(" ", msg, 2)
    cmd = cmd and cmd:lower() or ""

    if cmd == "on" then
        STATE.db.enabled = true
        Print("已启用")
        RefreshAllVisiblePlates()
        return
    end

    if cmd == "off" then
        STATE.db.enabled = false
        Print("已禁用")
        RefreshAllVisiblePlates()
        return
    end

    if cmd == "toggle" then
        STATE.db.enabled = not STATE.db.enabled
        Print(STATE.db.enabled and "已启用" or "已禁用")
        RefreshAllVisiblePlates()
        return
    end

    if cmd == "debug" then
        STATE.db.debug = not STATE.db.debug
        Print(STATE.db.debug and "调试日志已开启" or "调试日志已关闭")
        return
    end

    if cmd == "size" then
        local size = tonumber(arg)
        if not size or size < 10 or size > 64 then
            Print("size 取值范围: 10 - 64")
            return
        end
        STATE.db.iconSize = size
        Print("图标大小: " .. size)
        ApplyConfigToPlates()
        return
    end

    if cmd == "offset" then
        local offset = tonumber(arg)
        if not offset or offset < -20 or offset > 60 then
            Print("offset 取值范围: -20 - 60")
            return
        end
        STATE.db.yOffset = offset
        Print("图标偏移: " .. offset)
        ApplyConfigToPlates()
        return
    end

    if cmd == "refresh" then
        QueueQuestRefresh()
        Print("已刷新任务缓存和名称板")
        return
    end

    ShowHelp()
end

--- 注册插件斜杠命令入口。
local function RegisterSlashCommand()
    SLASH_QUESTMOBBANG1 = "/qmob"
    SlashCmdList.QUESTMOBBANG = HandleSlashCommand
end

--- 插件加载完成回调。
--- @param loadedName string 当前触发 ADDON_LOADED 的插件名
local function OnAddonLoaded(loadedName)
    if loadedName ~= ADDON_NAME then
        return
    end

    EnsureDB()
    RegisterSlashCommand()
    BuildQuestCache()
    Print("加载完成，输入 /qmob help 查看命令")
end

-- 统一事件分发入口，集中处理所有注册事件。
EVENT_FRAME:SetScript("OnEvent", function(_, event, ...)
    if event == "ADDON_LOADED" then
        OnAddonLoaded(...)
        return
    end

    if event == "NAME_PLATE_UNIT_ADDED" then
        OnNamePlateAdded(...)
        return
    end

    if event == "NAME_PLATE_UNIT_REMOVED" then
        OnNamePlateRemoved(...)
        return
    end

    if event == "QUEST_LOG_UPDATE"
        or event == "QUEST_ACCEPTED"
        or event == "QUEST_REMOVED"
        or event == "QUEST_WATCH_LIST_CHANGED"
        or event == "PLAYER_ENTERING_WORLD"
        or event == "ZONE_CHANGED_NEW_AREA"
    then
        QueueQuestRefresh()
        return
    end

    if event == "PLAYER_TARGET_CHANGED" then
        local targetUnit = "target"
        if UnitExists(targetUnit) then
            UpdatePlate(targetUnit)
        end
    end
end)

-- 注册插件运行所需事件。
EVENT_FRAME:RegisterEvent("ADDON_LOADED")
EVENT_FRAME:RegisterEvent("NAME_PLATE_UNIT_ADDED")
EVENT_FRAME:RegisterEvent("NAME_PLATE_UNIT_REMOVED")
EVENT_FRAME:RegisterEvent("QUEST_LOG_UPDATE")
EVENT_FRAME:RegisterEvent("QUEST_ACCEPTED")
EVENT_FRAME:RegisterEvent("QUEST_REMOVED")
EVENT_FRAME:RegisterEvent("QUEST_WATCH_LIST_CHANGED")
EVENT_FRAME:RegisterEvent("PLAYER_ENTERING_WORLD")
EVENT_FRAME:RegisterEvent("ZONE_CHANGED_NEW_AREA")
EVENT_FRAME:RegisterEvent("PLAYER_TARGET_CHANGED")
