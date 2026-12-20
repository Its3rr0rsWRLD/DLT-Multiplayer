-- How a partner's avatar holds each kind of item. Read by puppets.lua: local G = require("grips"); G.forClass(cls)
--
-- Per category (all in RightHandSocket space, applied by puppets.lua buildItem):
--   grip  = "origin": the item actor's pivot is the reference point, "center": the middle of its bounds
--   loc   = cm offset of that reference point from the socket (already includes the shift that puts the
--           handle / top seam / edge into the palm, measured from the item's bounds, see evidence\grips)
--   rot   = { Pitch, Yaw, Roll } degrees, the item's rotation in socket space
--   scale = uniform scale (1 = the game's own world size)
--   pose  = "carry_low" (arm down, hanging at the side) | "carry_front" (in front of the stomach) | "two_hand"
local G = {
    version = 1,
    -- loc/rot were computed by DLT_GripTest (dlt_grip_shoot) from the measured RightHandSocket transform of
    -- each pose in puppets.lua P.POSES (2026-12-18). If those poses change, re-run dlt_grip_shoot all and copy
    -- the "GRIP" log lines here. hands = where the hands go (for the IK): under | sides | handle(at = item cm) |
    -- pinch_top | palm. With the IK (puppets.lua placeWithHands) only `hands` is used: hands.rot is the item's rotation in BODY space
    -- (0,0,0 = upright, item X across the body; yaw 90 = item X forward), hands.off a cm offset; loc/rot/pose are the old socket fallback.
    categories = {
        -- bag pinched at the top seam, hanging in front of the stomach, face (strain colour) toward the viewer
        baggie       = { grip = "origin", loc = { -27.4, 3.9, 7.1 }, rot = { 66.8, -58.0, 132.3 }, scale = 0.8, pose = "carry_front",
                         hands = { mode = "pinch_top", rot = { 90, 90, 0 } } },    -- 10 g bag, 38x12x30 cm: finger ends on the top seam, hanging straight down beside the leg (0,90,0 lay flat at the hip)
        baggie_5g    = { grip = "origin", loc = { -23.0, 3.2, 6.4 }, rot = { 66.8, -58.0, 132.3 }, scale = 0.8, pose = "carry_front",
                         hands = { mode = "pinch_top", rot = { 90, 90, 0 } } },    -- 17x8x25 cm
        baggie_1g    = { grip = "origin", loc = { -18.1, 2.6, 5.0 }, rot = { 66.8, -58.0, 132.3 }, scale = 0.8, pose = "carry_front",
                         hands = { mode = "pinch_top", rot = { 90, 90, 0 } } },    -- 16x3x20 cm
        -- 100 g / 1 kg brick lying flat on the right palm, long side pointing forward
        package      = { grip = "origin", loc = { 0.0, 0.1, -0.3 }, rot = { -16.9, -102.7, 106.2 }, scale = 1, pose = "carry_front",
                         hands = { mode = "side", rot = { 0, 0, 90 } } },   -- standing up, gripped on its right side front to back
        -- 1 kg brick: two hands under it at the waist
        package_big  = { grip = "origin", loc = { 0.0, 0.1, -0.3 }, rot = { -16.9, -102.7, 106.2 }, scale = 1, pose = "two_hand",
                         hands = { mode = "under", spread = 0.9, off = { 0, 4, -8 } } },
        -- box of empty baggies / foil roll holder: on both palms, label facing out
        baggie_box   = { grip = "origin", loc = { -0.5, -3.5, -1.9 }, rot = { 59.7, -83.7, 103.4 }, scale = 1, pose = "two_hand",
                         hands = { mode = "sides", hz = -6, hy = -6, off = { 0, 2, -10 } } },   -- gripped on its sides near the bottom, at the waist
        -- seed pack upright on the palm, printed face toward the viewer
        seeds        = { grip = "origin", loc = { -8.4, 1.2, 2.4 }, rot = { -16.9, -102.7, 106.3 }, scale = 1, pose = "carry_front",
                         hands = { mode = "side", rot = { 0, 90, 0 } } },   -- standing up, gripped on its right side front to back
        -- top handle in the fist, spout forward, can hanging at the right side
        watering_can = { grip = "origin", loc = { -10.1, -43.0, -5.9 }, rot = { -14.5, -16.5, 91.2 }, scale = 1, pose = "carry_low",
                         hands = { mode = "handle", at = { -4, 0, 44 }, rot = { 0, 90, 0 }, off = { 0, 0, -5 } } },
        -- sledge hammer carried hanging at the side: fist on the handle ~25 cm from its end, handle vertical, head down
        tool         = { grip = "origin", loc = { -12.4, 3.6, -0.8 }, rot = { 75.6, -11.8, 94.6 }, scale = 1, pose = "carry_low",
                         hands = { mode = "handle", at = { 0, 26, 0 }, rot = { 0, 0, 125 } } },   -- by the neck, head under the fist, handle angled up in front of the arm
        -- harvested / dried plant held by the stem (mesh pivot), leaves hanging down at the side
        weed         = { grip = "origin", loc = { -1.5, 0.3, -5.8 }, rot = { 1.2, -106.2, 14.4 }, scale = 1, pose = "carry_low",
                         hands = { mode = "handle", at = { 0, 0, 0 }, rot = { -90, 0, 0 }, off = { -16, 4, 0 } } },   -- by the stem, leaves hanging down   -- out from the thigh
        -- untreated meth jar (30x30x42): both hands on its sides
        meth_jar     = { grip = "origin", loc = { -19.9, -3.4, -0.7 }, rot = { 59.7, -83.7, 103.4 }, scale = 1, pose = "two_hand",
                         hands = { mode = "sides", hz = -10, off = { 0, 2, -6 } } },   -- hands on the jar body, not its top
        -- finished meth tray (41x68 pan): flat on both palms, long side across the body
        meth_tray    = { grip = "origin", loc = { -0.6, -3.4, -2.0 }, rot = { -29.4, -99.1, 97.7 }, scale = 1, pose = "two_hand",
                         hands = { mode = "under", spread = 1.0 } },
        -- propane tank by its top collar, hanging at the right side
        propane      = { grip = "origin", loc = { -15.3, -45.5, -6.8 }, rot = { -14.4, -16.5, 91.2 }, scale = 1, pose = "carry_low",
                         hands = { mode = "handle", at = { 0, 0, 46 } } },
        -- 50 cm cardboard boxes: bottom face resting on both palms
        big_box      = { grip = "origin", loc = { -0.8, -5.2, -2.9 }, rot = { 59.7, -83.7, 103.5 }, scale = 1, pose = "two_hand",
                         hands = { mode = "sides", hz = -14, hy = -12, off = { 0, 2, -12 } } },   -- arms down, hands on the lower sides
        -- anything else (bomb, unknown): middle of the item on the right palm
        small        = { grip = "origin", loc = { -18.5, -2.5, 4.1 }, rot = { -16.9, -102.7, 106.2 }, scale = 1, pose = "carry_front",
                         hands = { mode = "palm", off = { 0, 10, 0 } } },
    },
    fallback = "small",
    classes = {
        Item_1gBaggie_C = "baggie_1g", Item_5gBaggie_C = "baggie_5g", Item_10gBaggie_C = "baggie",
        Item_100gPackage_C = "package", Item_1000gPackage_C = "package_big", Item_DrugPackage_C = "package",
        PickupItem_PackagedDrugs_C = "package", PickupItem_PackagedWeed_C = "package", Item_DistributorPackage_C = "package",
        Item_1gBaggieBox_C = "baggie_box", Item_5gBaggieBox_C = "baggie_box", Item_10gBaggieBox_C = "baggie_box",
        Item_100gPackageBox_C = "baggie_box", Item_1000gPackageBox_C = "baggie_box",
        BP_Item_WeedSeeds_C = "seeds", BP_Item_WeedSeeds_BlueDream_C = "seeds", BP_Item_WeedSeeds_PurpleGranddaddy_C = "seeds",
        BP_Item_WeedSeeds_YellowFog_C = "seeds", BP_Item_CustomSeeds_C = "seeds",
        PickupItem_WateringCan_C = "watering_can",
        PickupItem_Hammer_C = "tool",
        BP_Item_HarvestWeed_C = "weed", BP_Item_DriedWeed_C = "weed", PickupItem_Cannabis_Base_C = "weed",
        PickupItem_Cannabis_Dried_C = "weed", PickupItem_Cannabis_PurpleKush_C = "weed", PickupItem_Cannabis_SilverHaze_C = "weed",
        PickupItem_UntreatedMeth_C = "meth_jar", PickupItem_UntreatedMeth_MediumQuality_C = "meth_jar",
        PickupItem_UntreatedMeth_HighQuality_C = "meth_jar", PickupItem_CooledUntreatedMeth_C = "meth_jar",
        PickupItem_Meth_Base_C = "meth_tray", PickupItem_Meth_MediumQuality_C = "meth_tray", PickupItem_Meth_HighQuality_C = "meth_tray",
        PickupItem_Propane_C = "propane",
        PickupItem_BuildingBox_C = "big_box", PickupItem_ChemicalBox_C = "big_box", Item_SmugglingBox_C = "big_box",
        Item_Bomb_C = "small",
    },
    -- unknown classes: first substring found in the class name wins, else fallback
    match = {
        { "BaggieBox", "baggie_box" }, { "PackageBox", "baggie_box" }, { "Baggie", "baggie" }, { "Package", "package" },
        { "Seeds", "seeds" }, { "WateringCan", "watering_can" }, { "Cannabis", "weed" }, { "Weed", "weed" },
        { "UntreatedMeth", "meth_jar" }, { "Meth", "meth_tray" }, { "Box", "big_box" }, { "Propane", "propane" }, { "Hammer", "tool" },
    },
}

function G.categoryOf(cls)
    cls = tostring(cls or "")
    if G.classes[cls] then return G.classes[cls] end
    for _, m in ipairs(G.match) do if cls:find(m[1], 1, true) then return m[2] end end
    return G.fallback
end

-- Dev only: ue4ss/Mods/DLT_Data/grips_dev.lua (written by DLT_GripTest) may return { category = {...} }
-- overrides; the file never exists in a normal install.
function G.forClass(cls)
    local cat = G.categoryOf(cls)
    local ok, dev = pcall(dofile, "ue4ss/Mods/DLT_Data/grips_dev.lua")
    if ok and type(dev) == "table" and dev[cat] then return dev[cat] end
    return G.categories[cat] or G.categories[G.fallback]
end

return G
