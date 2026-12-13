local API = require("ac_api")
-- Vehicle tiers start at 1. Saved chassis upgrade levels still start at 0.
local tiers = {
    [1] = { name = "物拾机", prefab = "automatic_collector" },
    [2] = { name = "万收机", prefab = "automatic_collector_mk2" },
    [3] = { name = "万事机", prefab = "automatic_collector_mk3", reserved = true },
}
local Upgrades = {
    TIERS = tiers,
    CHASSIS = "ac_chassis_mk2",
    BASE_PREFAB = tiers[1].prefab,
    ADVANCED_PREFAB = tiers[2].prefab,
}

function Upgrades.IsAdvanced(inst)
    return inst._ac_mk2 ~= nil and inst._ac_mk2:value()
end

-- Runs on both hosts and clients; it never reads server-only components.
function Upgrades.RefreshVisual(inst)
    local advanced = Upgrades.IsAdvanced(inst)
    local name = advanced and Upgrades.ADVANCED_PREFAB or Upgrades.BASE_PREFAB
    local previous_name = inst.prefab ~= nil and STRINGS.NAMES[string.upper(inst.prefab)] or nil
    local named = inst.replica ~= nil and inst.replica.named or nil
    -- Native named may retain its author after clearing the name.
    local custom_name = named ~= nil and named._name:value() ~= ""
        or named == nil and inst.name_author_netid ~= nil
    -- Refresh only the native default; named input can equal a default name.
    if not custom_name and (inst.name == nil or inst.name == previous_name) then
        inst.name = STRINGS.NAMES[string.upper(name)]
    end
    -- Keep the Lua identity, engine spawn identity and save records in sync.
    if inst.prefab ~= name then inst:SetPrefabName(name) end
    -- Preserve native character masks, mass and capsule height on every peer.
    inst.Physics:SetCapsule(.25, 1)
    inst.AnimState:SetBank(name)
    inst.AnimState:SetBuild(name)
    inst.MiniMapEntity:SetIcon(name .. ".tex")
end

function Upgrades.Apply(inst, level)
    local advanced = level > 0
    local worker = inst.components.ac_worker
    worker:SetMoveSpeed(advanced and 2 or 1)
    worker:SetActionSpeed(1)
    worker.radius = advanced and 20 or worker.config.radius
    worker._containercache = nil
    worker:SyncHome()
    inst._ac_mk2:set(advanced)
    Upgrades.RefreshVisual(inst)
    local name = advanced and Upgrades.ADVANCED_PREFAB or Upgrades.BASE_PREFAB
    inst.components.inventoryitem.atlasname = "images/inventoryimages/" .. name .. ".xml"
    inst.components.inventoryitem:ChangeImageName(name)
end

function Upgrades.Register()
    API.RegisterUpgrade(Upgrades.CHASSIS, { maxlevel = 1, apply = Upgrades.Apply })
end

return Upgrades
