PrefabFiles = { "automatic_collector", "ac_upgrade_kit" }

local G = GLOBAL
local Upgrades = require("ac_upgrades")
local Controls = require("ac_controls")
G.TUNING.AUTOMATIC_COLLECTOR = {
    radius = GetModConfigData("work_radius") or 12,
    new_navigation = GetModConfigData("new_navigation") ~= false,
    matching_only = GetModConfigData("matching_only") == true,
    pick_plants = GetModConfigData("pick_plants") ~= false,
    hammer_giants = GetModConfigData("hammer_giants") ~= false,
    walkspeed = 3,
    action_timeout = 20,
    retry_delay = 10,
}

Assets = {
    Asset("SOUND", "sound/ac_collector.fsb"),
    Asset("SOUNDPACKAGE", "sound/ac_collector.fev"),
    Asset("ATLAS", "images/inventoryimages/automatic_collector.xml"),
    Asset("IMAGE", "images/inventoryimages/automatic_collector.tex"),
    Asset("ATLAS", "images/map_icons/automatic_collector.xml"),
    Asset("IMAGE", "images/map_icons/automatic_collector.tex"),
    Asset("ATLAS", "images/inventoryimages/automatic_collector_mk2.xml"),
    Asset("IMAGE", "images/inventoryimages/automatic_collector_mk2.tex"),
    Asset("ATLAS", "images/map_icons/automatic_collector_mk2.xml"),
    Asset("IMAGE", "images/map_icons/automatic_collector_mk2.tex"),
    Asset("ATLAS", "images/inventoryimages/ac_upgrade_kit.xml"),
    Asset("IMAGE", "images/inventoryimages/ac_upgrade_kit.tex"),
}
AddMinimapAtlas("images/map_icons/automatic_collector.xml")
AddMinimapAtlas("images/map_icons/automatic_collector_mk2.xml")
RegisterInventoryItemAtlas("images/inventoryimages/ac_upgrade_kit.xml", "ac_upgrade_kit.tex")
RegisterInventoryItemAtlas("images/inventoryimages/automatic_collector_mk2.xml", "automatic_collector_mk2.tex")

local strings = G.STRINGS
local base_name = Upgrades.TIERS[1].name
strings.NAMES.AUTOMATIC_COLLECTOR = base_name
strings.NAMES.AUTOMATIC_COLLECTOR_MK2 = Upgrades.TIERS[2].name
strings.NAMES.AC_UPGRADE_KIT = base_name .. "升级套件"
strings.RECIPE_DESC.AC_UPGRADE_KIT = "铥矿加固，步履更快。"
strings.CHARACTERS.GENERIC.DESCRIBE.AC_UPGRADE_KIT = "给" .. base_name .. "装上这块机芯。"
strings.CHARACTERS.GENERIC.ACTIONFAIL.AC_UPGRADE = {
    ALREADY_UPGRADED = "这辆车已经升级了。",
    INVALID_TARGET = "拿好套件，靠近地上的" .. base_name .. "。",
    BUSY = "有人正在安装套件。",
    INSTALL_FAILED = "套件没有装好，再试一次吧。",
}
strings.RECIPE_DESC.AUTOMATIC_COLLECTOR = "逐个收集，凑组运送。"
strings.CHARACTERS.GENERIC.DESCRIBE.AUTOMATIC_COLLECTOR = {
    GENERIC = "它有自己的工作节奏。",
    PAUSED = "让它歇一会儿吧。",
    BLOCKED = "这批货暂时运不出去。",
    HELD = "放在地上，就能开始工作。",
}
strings.CHARACTERS.GENERIC.DESCRIBE.AUTOMATIC_COLLECTOR_MK2 =
    strings.CHARACTERS.GENERIC.DESCRIBE.AUTOMATIC_COLLECTOR

AddRecipe2("automatic_collector", {
    G.Ingredient("boards", 2), G.Ingredient("cutstone", 2), G.Ingredient("gears", 1),
}, G.TECH.SCIENCE_TWO, {
    atlas = "images/inventoryimages/automatic_collector.xml",
    image = "automatic_collector.tex",
}, { "TOOLS" })

AddRecipe2("ac_upgrade_kit", {
    G.Ingredient("thulecite", 10), G.Ingredient("wagpunk_bits", 3), G.Ingredient("moonrocknugget", 5),
}, G.TECH.SCIENCE_TWO, {
    atlas = "images/inventoryimages/ac_upgrade_kit.xml",
    image = "ac_upgrade_kit.tex",
}, { "TOOLS" })

-- Mouse-only scene action. Native action-button scans require canbepickedup.
local pickup = AddAction("AC_PICKUP", "捡起", function(act)
    local target, doer = act.target, act.doer
    local item = target ~= nil and target.components.inventoryitem or nil
    local inventory = doer ~= nil and doer.components.inventory or nil
    if item == nil or inventory == nil or not target:IsValid() or not doer:IsValid()
        or not target:HasTag("automatic_collector") or target:IsInLimbo() or item:IsHeld()
        or not doer:HasTag("player") or doer:HasTag("playerghost")
        or target:HasTag("fire") then
        return false
    end
    if doer.components.itemtyperestrictions ~= nil
        and not doer.components.itemtyperestrictions:IsAllowed(target) then
        return false, "restriction"
    end
    doer:PushEvent("onpickupitem", { item = target })
    inventory:GiveItem(target, nil, target:GetPosition())
    return true
end)
pickup.priority = G.ACTIONS.PICKUP.priority
pickup.mount_valid = G.ACTIONS.PICKUP.mount_valid
pickup.extra_arrive_dist = G.ACTIONS.PICKUP.extra_arrive_dist
strings.CHARACTERS.GENERIC.ACTIONFAIL.AC_PICKUP = strings.CHARACTERS.GENERIC.ACTIONFAIL.PICKUP
AddComponentAction("SCENE", "inventoryitem", function(inst, doer, actions, right)
    local inventory = doer ~= nil and doer.replica ~= nil and doer.replica.inventory or nil
    if not right and inst:HasTag("automatic_collector") and not inst:HasTag("INLIMBO")
        and not inst:HasTag("fire") and inventory ~= nil and inventory:GetNumSlots() > 0
        and doer:HasTag("player") and not doer:HasTag("playerghost") then
        table.insert(actions, pickup)
    end
end)
AddStategraphActionHandler("wilson", G.ActionHandler(pickup, "doshortaction"))
AddStategraphActionHandler("wilson_client", G.ActionHandler(pickup, "doshortaction"))

local upgrade = AddAction("AC_UPGRADE", "升级" .. base_name, function(act)
    local installer = act.invobject ~= nil and act.invobject.components.ac_upgradeitem or nil
    if installer == nil then return false, "INVALID_TARGET" end
    return installer:Install(act.doer, act.target)
end)
upgrade.priority = 3
upgrade.rmb = true
upgrade.mount_valid = true
upgrade.distance = 2
AddComponentAction("USEITEM", "ac_upgradeitem", function(inst, doer, target, actions, right)
    -- Keep the action on upgraded cars so failure explains why and never toggles harvesting.
    if right and target ~= nil and target:HasTag("automatic_collector")
        and not target:HasTag("INLIMBO") then
        table.insert(actions, upgrade)
    end
end)
AddStategraphActionHandler("wilson", G.ActionHandler(upgrade, "doshortaction"))
AddStategraphActionHandler("wilson_client", G.ActionHandler(upgrade, "doshortaction"))

AddModRPCHandler(Controls.NAMESPACE, "SetFeature", Controls.SetFeature)
AddModRPCHandler(Controls.NAMESPACE, "ClosePanel", Controls.EndSession)
AddClientModRPCHandler(Controls.NAMESPACE, "OpenPanel", Controls.OpenPanel)
AddClientModRPCHandler(Controls.NAMESPACE, "FeatureResult", Controls.FeatureResult)

local panel = AddAction("AC_CONTROL_PANEL", "控制面板", function(act)
    return Controls.BeginSession(act.doer, act.target)
end)
panel.priority = 2
panel.rmb = true
panel.mount_valid = true
panel.distance = 2
AddComponentAction("SCENE", "inspectable", function(inst, doer, actions, right)
    local inventory = doer ~= nil and doer.replica ~= nil and doer.replica.inventory or nil
    local active = inventory ~= nil and inventory:GetActiveItem() or nil
    if active ~= nil and active:HasTag("ac_upgrade_kit") then return end
    if right and doer ~= nil and doer:HasTag("player") and not doer:HasTag("playerghost")
        and inst:HasTag("automatic_collector") and Upgrades.IsAdvanced(inst)
        and not inst:HasTag("INLIMBO") and not inst:HasTag("fire") then
        table.insert(actions, panel)
    end
end)
AddStategraphActionHandler("wilson", G.ActionHandler(panel, "doshortaction"))
AddStategraphActionHandler("wilson_client", G.ActionHandler(panel, "doshortaction"))

-- Internal action: no player handler/tool; one ram applies one native work unit.
local hammer = AddAction("AC_HAMMER", "撞开巨大作物", function(act)
    local worker = act.doer ~= nil and act.doer.components.ac_worker or nil
    if worker == nil or not worker:ValidateAction(act) then
        return false
    end
    act.target.components.workable:WorkedBy(act.doer, 1)
    return true
end)
hammer.distance = 1.5

-- Public registry: other mods can register adapters without changing base components.
-- Built-in handlers use the same component methods exposed to integrations.
G.AUTOMATIC_COLLECTOR_API = require("ac_api")
Upgrades.Register()

-- Insight loads at a lower priority. Register once all modmain files have run,
-- on both clients and servers, without requiring any third-party script.
local insight_compat = require("ac_insight")
AddSimPostInit(function() insight_compat.Register(G, modname) end)
