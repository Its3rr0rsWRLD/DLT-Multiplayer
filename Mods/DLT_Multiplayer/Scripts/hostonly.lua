-- hostonly.lua — host-only world events for DLT_Multiplayer (loaded by main.lua as module "hostonly").
--
-- Problem: every joiner runs the game's own GameManager event loop on its copy of the host's save, so police raids,
-- landlord visits, haste-order customers, dealer/smuggle/distributor payouts and bills also fire on joiners.
-- Joiner money changes are forwarded to the host (main.lua), so a joiner-side event would count twice.
--
-- Model:
--  * Host: runs everything as in single player (it is the only real simulation of these systems).
--    Raids at the host's property are broadcast ({t="ho_ev", k="raid", kind, lvl, st}) so joiners in the same
--    property see the same thing (full raid: banner + siren; quick raid: police tape). Consequences (police taking
--    objects, fines) happen on the host only; removed objects reach joiners through world.lua, money through the
--    normal money sync. Bill payments are mirrored ({t="ho_paid", loc}) so both bill lists stay equal.
--  * Joiner: the triggers are suppressed:
--     - RaidManager QuickRaid/FullRaid/DistributorRaid/SpawnPolice/SpawnPoliceTape: undone at once (banner removed,
--       siren stopped, police/goons/tape destroyed, the raid manager destroyed so its pending Delay steps never run).
--     - Landlord visits, police, goons and haste-order customers spawned during the session are destroyed.
--     - HasteOrderCooldown is pushed a day ahead when it is due (KNOWN GAP: in a test a request still appeared on the
--       joiner at day rollover; its customers are destroyed on the joiner, so it cannot pay out twice).
--     - The joiner is a CLIENT: every system that ticks or spawns is host-only unless allowlisted (evidence\systems.md).
--     - Money gate: a joiner AddMoney/SpendMoney/AddEXP reaches the host only if its caller is a player action
--       (UI/object world context, the player's Interface*Money/EXP, or a player GameManager function). Host-only
--       producers (dealers, smuggling, remote distributors, bills, raids, passive product, objectives) are dropped.
--       Classification is by caller, never by time.
--     - NPC gate: any Character spawned mid-session that is not an ambient customer is removed; dealer/police/goon/
--       haste NPCs are removed on sight; workers and the WorkerManager are frozen.
--     - Paying a bill on the joiner is forwarded to the host, which pays it once with the game's own PayBill.
--     - Phone lists: the host sends dealers / smuggle routes / passive drug totals / bills ({t="ho_lists"}, on change
--       and every 5 s); the joiner overwrites its copy field by field in place (and again after its own clock edits
--       them). Per-list checksums are logged on both sides ("LISTS ..."). No whole-array writes of complex structs.
--     - XP gate: InterfaceAddEXP (GameManager overrides it) is a player action unless a host-only producer returns in
--       the same frame/call stack (then dropped). Money through Interface* is decided at once as before.
--     - Haste request on the joiner: HasteOrders entry removed, and phone changes made in its frame are undone
--       (haste-app order/notification, messages, PhoneUI notification, pop-ups, new Notif/Haste/Message widgets).
--  * NPC stand-ins: the host sends dealer/police/goon/landlord/haste-customer positions at 5/s ({t="ho_npc"}); a joiner
--    in the same level shows puppets.lua walking characters (keys "npc:<id>", tagged "Dealer"/"Police"...).
--  * Kill switch: ue4ss/Mods/DLT_Data/hostonly_off.txt
local Core = require("DLT.core")
local json = Core.json
local log = Core.logger("DLT_MP.ho")

local HO = { counts = {}, dropped = 0, cancelled = 0, destroyed = 0 }
local MP, S

local GM_CLASS = "/Game/BP/Player/GameManager/GameManager.GameManager_C"
local RAID_PKG = "/Game/BP/Player/Raid/RaidManager"
local RAID_CLASS = RAID_PKG .. ".RaidManager_C"
local WIDGET_CLASS = "/Game/UI/ComputerUI/Bills/RaidInProgressWIdget.RaidInProgressWIdget_C"
local SIREN = "/Game/Sounds/FX/Sound_FX_Siren.Sound_FX_Siren"
local SETTLE = 15            -- s after a level loads before spawns count as events (placed NPCs load first)
local DAY_TICKS = 864000000000
local RAID_FNS = { "QuickRaid", "FullRaid", "DistributorRaid", "SpawnPolice", "SpawnPoliceTape" }
-- characters a joiner may spawn by itself (LOCAL): ambient customers around the player. Every other Character
-- spawned mid-session on a joiner is a host-only system (police, landlord, goons, dealers, haste customers,
-- hired workers, anything unknown) and is removed.
local LOCAL_CHARS = { "^NPC_Customer_Base_C$", "^NPC_Customer_%w*_C$" }
local NEVER_LOCAL = { "HasteOrder" }
-- host-only actors that are part of the level (loaded from the save): frozen on joiners instead of removed
local FREEZE_CLASSES = { "Worker_base_New_C", "WorkerManager_C" }

-- actor classes that only appear because of a host-only event (destroyed on joiners when spawned mid-session)
local EVENT_ACTORS = {
    "/Game/BP/Player/Raid/Char_Police.Char_Police_C",
    "/Game/BP/Player/Raid/Char_DistrGoon.Char_DistrGoon_C",
    "/Game/BP/Player/Raid/Char_Landlord.Char_Landlord_C",
    "/Game/BP/SelfDealing/HasteOrder/NPC_Customer_HasteOrder.NPC_Customer_HasteOrder_C",
}
local EVENT_SHORT = { "Char_Police_C", "Char_DistrGoon_C", "BP_PoliceTape_C" }

-- bill struct member names (Struct_LocationBill / Struct_Bills)
local LB_LOC = "Location_2_5BEC036C4AF16AF3D01C499D2A3F12AD"
local LB_DUE = "Duedate_5_6F4A3CBA40B08EBE9E0DE39A615B17BE"
local LB_BILLS = "Bills_9_78368F3F445E1A8EA5D680A34523FEE1"
local B_NAME = "Billname_6_34E1D4D4426B6E1FA344CBB2FA1055B8"
local B_AMT = "Amount_5_139FDFAA4B86A024CAD5E9AEA9494D78"

----------------------------------------------------------------- helpers
local function now() return os.clock() end
local function valid(o) return o ~= nil and type(o) == "userdata" and o:IsValid() end
local function isHost() return MP and MP.role == "host" and MP.net ~= nil end
local function isJoiner() return MP and MP.role == "client" and MP.inWorld end
local function area() local a = ""; if MP and MP.myArea then pcall(function() a = MP.myArea() end) end; return a end
local function classPath(c)
    local s; pcall(function() s = c:GetFullName() end)
    if not s then return nil end
    return s:match("^%S+%s+(.+)$") or s
end
local function count(k) HO.counts[k] = (HO.counts[k] or 0) + 1 end
-- engine frame number: hooks that return in the same frame belong to the same call stack (or the same tick)
local frameBroken = false
local function frameNo()
    if frameBroken then return nil end
    local f
    local ok = pcall(function() f = Core.ksl():GetFrameCount() end)
    if not ok or f == nil then frameBroken = true; log("GetFrameCount unavailable: interface calls are always treated as player actions") end
    return f
end

local levelAt = now()        -- when the current world appeared (spawns before SETTLE are level contents)
local function settled() return now() - levelAt > SETTLE end

local function destroy(a, why)
    if not valid(a) then return end
    local n = "?"; pcall(function() n = a:GetFName():ToString() end)
    if pcall(function() a:K2_DestroyActor() end) then
        HO.destroyed = HO.destroyed + 1
        log("joiner: removed %s (%s)", n, why)
    end
end

----------------------------------------------------------------- joiner: money gate (deterministic, no timing)
-- main.lua forwards every joiner AddMoney/SpendMoney/AddEXP to the host. Each call is classified by WHO made it:
--  * world context is not the player/GameManager (shop UI, slot machine...): a player action -> forwarded.
--  * world context is the player (GameManager_C). UE4SS Blueprint hooks run when a function returns, so the
--    next of these hooks to return after the money call names its caller:
--      Interface{Add,Spend}Money / InterfaceAddEXP: customers, persistent NPCs, stations, plots -> player action
--      player-initiated GameManager functions (bribe, hire/fire/bail dealer, distributor/haste accept...) -> player
--      host-only producers (dealers, smuggling, remote distributor orders, passive product, bills, raids,
--      objectives/story, the clock) -> dropped
--      none before the call stack ends (next game-thread tick): income/XP dropped (host-only by default),
--      spending forwarded.
local LIB = "/Game/BP/Player/GameManager/GameManagerFunctions.GameManagerFunctions_C"
local PLAYER_FNS = {
    "BribePolice", "OnHireDealer", "OnFireDealer?", "OnBailDealer", "AcceptDistributorOrder", "PickupDistributorOrder",
    "DistributorTakeOrder", "PickupOrderBeforeTime", "InstantDistributorOrder", "AcceptHasteOrder", "DefeatDistributor",
}
local PRODUCER_FNS = {
    "Dealer Finish Deal", "CheckDealers", "DealerPickUpOrder", "OnDealerPickupOrder", "SpawnDealerForPickup", "ArrestDealer",
    "CheckSmuggleRoutes", "FailSmuggleRoute", "CheckRemoteDistributorRequests", "DistributorTakeRemoteOrder",
    "CheckDistributorRequests", "Check current distributor requests", "CheckDistributorWaiting",
    "AddPassiveProduct", "AddPassiveBills", "UpdateDailyBills", "AddOutStandingBills", "CheckDueBills", "PayBill",
    "RaidPropertyInValue", "UnpaidBillRaid", "CheckRemoteRaid", "CreateHasteOrderRequest", "RemoveHasteOrder",
    "CompleteStoryStep", "FuncProgressObjective", "FinishObjectiveTree", "InterfaceProgressObjective",
    "TimeCheck", "ProgressTime",
}
local calls = {}             -- { kind, ctxGM, n, v, send = fn|nil, info = bool, verdict = nil|true|false, by }
HO.gate = { kept = 0, dropped = 0 }

-- Joiner spends wait HOLD_SPEND s before they go to the host, so a dealer hire/bail (paid by the dialogue/UI around
-- OnHireDealer/OnBailDealer) can claim its price: the host then charges it only when the hire actually happens, and a
-- refused hire costs nothing (the joiner's local deduction is overwritten by the host's money in the next state sync).
local HOLD_SPEND = 0.45
HO.heldSpends = {}
local function finish(e)
    if e.done or e.verdict == nil or not e.send or not e.info then return end
    e.done = true
    -- only spends that may belong to a dealer hire/bail wait (dialogue around OnHireDealer/OnBailDealer); a shop or
    -- phone purchase goes to the host at once (the host's money lagged ~1 s behind every joiner purchase, user 21:08)
    local by = tostring(e.by or "")
    local mayBeHire = by:find("Dealer") or by:find("Hire") or by:find("Bail") or by:find("Dialog") or by:find("NPC")
    if e.verdict and e.kind == "spend" and mayBeHire then
        HO.heldSpends[#HO.heldSpends + 1] = { e = e, at = os.clock() }
        return
    elseif e.verdict then
        HO.gate.kept = HO.gate.kept + 1
        pcall(e.send)
    else
        HO.gate.dropped = HO.gate.dropped + 1
        -- never reaches the host: main.lua stops predicting it on top of the host's balance
        if MP and MP.moneyDropped then pcall(MP.moneyDropped, e.ms) end
    end
    -- routine: every one in dev builds, the first 20 in release (then counted only)
    if (MP and MP.dev) or HO.gate.kept + HO.gate.dropped <= 20 then
        log("joiner money: %s %s %s '%s' (%s)", e.verdict and "forwarded" or "DROPPED", e.kind, tostring(e.v), tostring(e.n), e.by)
    end
end
-- held spends nobody claimed go to the host now (called from the 50 ms joiner loop)
function HO.flushSpends(all)
    local keep = {}
    for _, h in ipairs(HO.heldSpends) do
        if all or os.clock() - h.at >= HOLD_SPEND then
            HO.gate.kept = HO.gate.kept + 1
            pcall(h.e.send)
            if (MP and MP.dev) or HO.gate.kept <= 20 then
                log("joiner money: forwarded spend %s '%s' (%s)", tostring(h.e.v), tostring(h.e.n), h.e.by)
            end
        else keep[#keep + 1] = h end
    end
    HO.heldSpends = keep
end
-- a dealer hire/bail takes the spends made around it (window in seconds before/after its hook)
function HO.claimSpends(t0, t1)
    local sum, names, keep = 0, {}, {}
    for _, h in ipairs(HO.heldSpends) do
        if h.at >= t0 and h.at <= t1 then
            sum = sum + (tonumber(h.e.v) or 0); names[#names + 1] = tostring(h.e.n)
            -- the hire/bail pays it on the host instead (its own action): no separate prediction for it
            if MP and MP.moneyDropped then pcall(MP.moneyDropped, h.e.ms) end
        else keep[#keep + 1] = h end
    end
    HO.heldSpends = keep
    return sum, table.concat(names, ", ")
end
local function sweep()
    local keep = {}
    for _, e in ipairs(calls) do if not e.done then keep[#keep + 1] = e end end
    calls = keep
end
-- a marker hook returned. Interface* functions wrap exactly one library call, so they decide only the newest open
-- call of their kind (the one they just made); producers decide every open player-context call.
local function decide(verdict, by, kind)
    if kind then
        for i = #calls, 1, -1 do
            local e = calls[i]
            if not e.done and e.verdict == nil and e.ctxGM and e.kind == kind then e.verdict, e.by = verdict, by; finish(e); break end
        end
    else
        local f = (not verdict) and frameNo() or nil
        -- the clock itself (TimeCheck/ProgressTime) returns every game minute (every frame at high TimeSpeed); only the
        -- producers inside it claim an interface call, so an unrelated tick in the same frame doesn't
        local root = by == "host-only TimeCheck" or by == "host-only ProgressTime"
        for _, e in ipairs(calls) do
            if not e.done and e.verdict == nil and e.ctxGM and not (e.tent and root) then
                if e.tent and not verdict then
                    -- the player's Interface* function was called BY this host-only producer (same call stack, so
                    -- the same frame): it is the producer's income/XP. From an earlier frame: a real player action.
                    if f and e.tentFrame == f then e.verdict, e.by = false, by .. " via " .. e.tent
                    else e.verdict, e.by = true, e.tent end
                else
                    e.verdict, e.by = verdict, by
                end
                finish(e)
            end
        end
    end
    sweep()
end
HO.decide = decide
-- Interface{Add,Spend}Money / InterfaceAddEXP returned: a player action UNLESS a host-only producer that called it
-- returns in the same call stack. Kept open until then (decided by decide() or at the end of the frame).
local function tentative(kind, by, src)
    local f = frameNo()
    for i = #calls, 1, -1 do
        local e = calls[i]
        if not e.done and e.ctxGM and e.kind == kind and e.tent and e.tentSrc ~= src and e.tentFrame == f and f then
            return -- GameManager's override and the base PlayerCharacter function both returned: one call
        end
        if not e.done and e.verdict == nil and e.ctxGM and e.kind == kind and not e.tent then
            e.tent, e.tentFrame, e.tentSrc = by, f, src
            if not e.tentFrame then e.verdict, e.by = true, by; finish(e); sweep() end
            return
        end
    end
end
-- (a request never touches HasteOrders - only accepting does - so a joiner-side request is undone on the phone only;
-- the old "remove HasteOrders[n]" here would have dropped a mirrored, accepted order. See "co-managed phone".)

-- Phone state before a joiner-side haste request (refreshed every second), so the request's phone message,
-- notification and haste-app order can be put back exactly. Struct members: Struct_HasteOrder / ContactInfo.
local HO_NAME = "Customername_3_F1D8087A41EFA78E343DD09CA91646FC"
local HO_ID = "ID_12_941A93BD46D35D4A4906CEAD9CEF0ED0"
local CI_NUM = "Number_2_2C0140DE445197F93250D9B1430E6B95"
local CI_NAME = "Contactname_5_4469784647A3B6348B9E2DB941A8D382"
local CI_MSGS = "Messages_9_C896ED364EE517CB21B93FB034FA91D0"
local phoneSnap = nil
local function str(v) local s = ""; pcall(function() s = type(v) == "string" and v or v:ToString() end); return s end
local function readPhone(gm)
    local s = { contacts = {}, popups = {} }
    pcall(function()
        local c = gm.PhoneAppComponent_HasteOrder
        s.hNotif = c["Notification?"]
        s.hName = str(c.HasteOrder[HO_NAME])
        s.hId = c.HasteOrder[HO_ID]
    end)
    pcall(function()
        local m = gm.PhoneAppComponent_Messages
        s.mNotif = m["Notification?"]
        Core.forEach(m.Contacts, function(_, e)
            local ci = e:get()
            local msgs = {}
            pcall(function() Core.forEach(ci[CI_MSGS], function(_, x) msgs[#msgs + 1] = str(x:get()) end) end)
            s.contacts[#s.contacts + 1] = { num = ci[CI_NUM], name = str(ci[CI_NAME]), msgs = msgs }
        end)
    end)
    pcall(function()
        for _, w in ipairs(FindAllOf("PhoneUI_C") or {}) do
            if valid(w) then s.uiNotif = w["Notif?"]; s.uiText = str(w.NotifText:GetText()) end
        end
    end)
    for _, w in ipairs(FindAllOf("UI_popupNotif_C") or {}) do
        pcall(function() if valid(w) and w:IsInViewport() then s.popups[w:GetAddress()] = true end end)
    end
    return s
end
HO.readPhone = readPhone
local function phoneSummary(s)
    if not s then return "none" end
    local c = {}
    for _, x in ipairs(s.contacts) do c[#c + 1] = x.name .. ":" .. #x.msgs end
    local np = 0; for _ in pairs(s.popups) do np = np + 1 end
    return string.format("haste{'%s' #%s notif=%s} msgs{notif=%s %s} phoneUI{notif=%s '%s'} popups=%d", tostring(s.hName), tostring(s.hId),
        tostring(s.hNotif), tostring(s.mNotif), table.concat(c, ","), tostring(s.uiNotif), tostring(s.uiText), np)
end
-- what the phone did recently (hooks + new widgets), by frame: the haste request's own effects share its frame
local recentPhone = {}
local function phoneEvent(desc, obj)
    recentPhone[#recentPhone + 1] = { f = frameNo(), t = now(), d = desc, o = obj }
    if #recentPhone > 40 then table.remove(recentPhone, 1) end
    HO.phoneLogs = (HO.phoneLogs or 0) + 1
    if HO.phoneLogs <= 60 and not desc:find("^widget") then log("PHONE %s: %s", tostring(MP and MP.role), desc) end
end
local phoneHooked = {}
local function hookPhone()
    local function h(cls, fn, cb)
        local path = cls .. ":" .. fn
        if phoneHooked[path] or not StaticFindObject(cls) then return end
        phoneHooked[path] = pcall(RegisterHook, path, cb)
    end
    h(GM_CLASS, "SendTextMessage", function(_, ci, msg)
        local who, text = "?", "?"
        pcall(function() who = str(ci:get()[CI_NAME]) end)
        pcall(function() text = msg:get():ToString() end)
        phoneEvent(string.format("SendTextMessage %s: %s", who, text))
    end)
    h("/Game/BP/Player/GameManager/Phone/PhoneAppComponent.PhoneAppComponent_C", "SendNotification", function(self, text)
        local c, t = "?", "?"
        pcall(function() c = self:get():GetClass():GetFName():ToString() end)
        pcall(function() t = text:get():ToString() end)
        phoneEvent(string.format("SendNotification %s: %s", c, t))
    end)
    h("/Game/BP/Player/GameManager/Phone/PhoneAppComponent_Messages.PhoneAppComponent_Messages_C", "SendMessage", function(_, ci, msg)
        local who, text = "?", "?"
        pcall(function() who = str(ci:get()[CI_NAME]) end)
        pcall(function() text = msg:get():ToString() end)
        phoneEvent(string.format("Messages.SendMessage %s: %s", who, text))
    end)
    h("/Game/UI/PhoneUI/PhoneUI.PhoneUI_C", "SetNotifInfo", function(_, text)
        local t = "?"; pcall(function() t = text:get():ToString() end)
        phoneEvent("PhoneUI.SetNotifInfo: " .. t)
    end)
    -- new phone pop-ups / haste-app widgets (only these classes; a watch on every UserWidget was too broad)
    for _, wc in ipairs({ "/Game/UI/Objectives/UI_popupNotif.UI_popupNotif_C", "/Game/UI/PhoneUI/HasteOrder/UI_App_HasteOrder.UI_App_HasteOrder_C" }) do
        if not phoneHooked[wc] and StaticFindObject(wc) then
            phoneHooked[wc] = Core.onNew(wc, function(w)
                local cn = "?"; pcall(function() cn = w:GetClass():GetFName():ToString() end)
                phoneEvent("widget " .. cn, w)
            end)
        end
    end
end
local function msgTexts(list) local t = {}; for i, m in ipairs(list) do t[i] = FText(m) end; return t end
local function undoHastePhone(gm)
    -- the request's pop-ups exist now; onNew polls, so look for them before matching this frame's phone events
    Core.pollNew("/Game/UI/Objectives/UI_popupNotif.UI_popupNotif_C"); Core.pollNew("/Game/UI/PhoneUI/HasteOrder/UI_App_HasteOrder.UI_App_HasteOrder_C")
    local before = phoneSnap
    if not before then log("joiner: haste request, no phone snapshot yet"); return end
    local after = readPhone(gm)
    local undone = {}
    -- what the request itself did (hooks/widgets in this frame); its on-screen widgets are taken off
    local f, ev = frameNo(), {}
    for _, e in ipairs(recentPhone) do
        if (f and e.f == f) or now() - e.t < 0.05 then
            ev[#ev + 1] = e.d
            if e.o and valid(e.o) then
                pcall(function()
                    if e.o:IsInViewport() then e.o:RemoveFromParent(); undone[#undone + 1] = "removed " .. e.d
                    else
                        e.o:SetVisibility(1) -- collapsed (it sits in some panel of the phone)
                        undone[#undone + 1] = "hid " .. e.d
                    end
                end)
            end
        end
    end
    log("joiner: haste request: events {%s} | before %s | after %s", table.concat(ev, "; "), phoneSummary(before), phoneSummary(after))
    -- haste app: the pending request (order + notification dot)
    if after.hName ~= before.hName or after.hId ~= before.hId then
        pcall(function()
            local c = gm.PhoneAppComponent_HasteOrder
            c.HasteOrder[HO_NAME] = before.hName or ""
            c.HasteOrder[HO_ID] = before.hId or 0
        end)
        undone[#undone + 1] = string.format("haste app order '%s'#%s -> '%s'#%s", after.hName or "", tostring(after.hId), before.hName or "", tostring(before.hId))
    end
    if after.hNotif and not before.hNotif then
        pcall(function() gm.PhoneAppComponent_HasteOrder["Notification?"] = false end)
        undone[#undone + 1] = "haste app notification"
    end
    if after.mNotif and not before.mNotif then
        pcall(function() gm.PhoneAppComponent_Messages["Notification?"] = false end)
        undone[#undone + 1] = "messages app notification"
    end
    -- text messages: new contact (the haste customer) or a new message in a thread
    local okC, errC = pcall(function()
        local m = gm.PhoneAppComponent_Messages
        if #after.contacts ~= #before.contacts then
            -- a new contact (the haste customer): its messages are emptied in place. The Contacts array itself is not
            -- reassigned: whole-array writes of structs from Lua crash UE4SS (LocationBills test, 2026-12-18).
            local known = {}
            for _, c in ipairs(before.contacts) do known[tostring(c.num) .. "|" .. c.name] = c end
            for i, c in ipairs(after.contacts) do
                local b = known[tostring(c.num) .. "|" .. c.name]
                if not b and #c.msgs > 0 then
                    m.Contacts[i][CI_MSGS] = {}
                    undone[#undone + 1] = string.format("new contact '%s': %d messages cleared", c.name, #c.msgs)
                elseif b and #c.msgs ~= #b.msgs then
                    m.Contacts[i][CI_MSGS] = msgTexts(b.msgs)
                    undone[#undone + 1] = string.format("'%s' messages %d -> %d", c.name, #c.msgs, #b.msgs)
                end
            end
        else
            for i, c in ipairs(after.contacts) do
                local b = before.contacts[i]
                if b and #c.msgs ~= #b.msgs then
                    m.Contacts[i][CI_MSGS] = msgTexts(b.msgs)
                    undone[#undone + 1] = string.format("'%s' messages %d -> %d (new: %s)", c.name, #c.msgs, #b.msgs, tostring(c.msgs[#c.msgs]))
                end
            end
        end
    end)
    if not okC then log("joiner: phone message undo failed: %s", tostring(errC)) end
    -- the phone's pop-up notification
    pcall(function()
        for _, w in ipairs(FindAllOf("PhoneUI_C") or {}) do
            if valid(w) and w["Notif?"] and not before.uiNotif then
                w["Notif?"] = false
                pcall(function() w:PlayAnimation(w.NotifDissapear, 0, 1, 0, 1.0, false) end)
                undone[#undone + 1] = "phone notification '" .. str(w.NotifText:GetText()) .. "'"
            end
        end
    end)
    for _, w in ipairs(FindAllOf("UI_popupNotif_C") or {}) do
        pcall(function()
            if valid(w) and w:IsInViewport() and not before.popups[w:GetAddress()] then
                undone[#undone + 1] = "popup '" .. str(w.Message) .. "'"
                w:RemoveFromParent()
            end
        end)
    end
    HO.hasteUndone = (HO.hasteUndone or 0) + 1
    log("joiner: haste request undone (#%d): %s", HO.hasteUndone, #undone > 0 and table.concat(undone, "; ") or "nothing changed on the phone")
    phoneSnap = readPhone(gm)
end
local listsChanged     -- defined in the lists section
-- the joiner's own dealer events (undone at once there, see systemRan)
local DEALER_FNS = { ["Dealer Finish Deal"] = true, ArrestDealer = true, DealerPickUpOrder = true, OnDealerPickupOrder = true,
    SpawnDealerForPickup = true }
local function systemRan(fn)
    count(fn)
    if listsChanged then listsChanged(fn) end
    if fn == "CreateHasteOrderRequest" and isHost() and HO.onHasteCreated then pcall(HO.onHasteCreated) end
    if MP and MP.role == "client" then
        -- switched off at the source by autosync.lua (its code is a stub that returned at once; UE4SS still calls
        -- this hook): it did nothing, so there is nothing to undo and no money of its to drop
        if MP.autosync and MP.autosync.blocked and MP.autosync.blocked[fn] then
            HO.stubbed = (HO.stubbed or 0) + 1
            return
        end
        if fn == "CreateHasteOrderRequest" and not (HO.hasteGuard and HO.hasteGuard()) then
            -- the joiner's own clock made a request: take back its phone effects (the host's requests are the real
            -- ones and arrive mirrored), then put the host's open request back into the haste app
            local gm = Core.gameManager()
            if gm then
                local ok, err = pcall(undoHastePhone, gm)
                if not ok then log("joiner: haste phone undo error: %s", tostring(err)) end
                if HO.reshowOffer then pcall(HO.reshowOffer, gm) end
                -- the notification can be shown a moment later (widget animation / delay): check again
                ExecuteWithDelay(500, function() ExecuteInGameThread(function()
                    local g = Core.gameManager()
                    if g and isJoiner() then pcall(undoHastePhone, g); if HO.reshowOffer then pcall(HO.reshowOffer, g) end end
                end) end)
            end
        end
        if HO.undoJoinerTexts then pcall(HO.undoJoinerTexts, fn) end
        -- The joiner's own dealer simulation (its copy of the dealers can't get the host's orders: arrays of structs
        -- aren't grown from Lua) "arrested" dealers and paid out empty deals every 10-15 s: Ignacio showed arrested
        -- for Owen and his phone said "Dealer Ignacio sent you: $0!" (2026-12-19 21:05). Undo it in the same frame:
        -- the deal's phone pop-up / notification goes, and the host's dealer list is written back on the next tick
        -- (it waited 1.5 s - long enough to see "arrested" and act on it).
        if DEALER_FNS[fn] then
            local gm = Core.gameManager()
            if gm then
                pcall(undoHastePhone, gm)
                pcall(function()
                    local b = gm.PhoneAppComponent_Bank
                    if b and b:IsValid() and phoneSnap and not phoneSnap.bNotif then b["Notification?"] = false end
                end)
            end
            if HO.reapplyListsSoon then HO.reapplyListsSoon() end
        end
        if not MP.applying then decide(false, "host-only " .. fn) end
    end
end
-- my half of a library call (caller known)
local function onLibCall(kind, ctx, n, v)
    local name = "?"; pcall(function() name = ctx:GetClass():GetFName():ToString() end)
    local gmCtx = name == "GameManager_C" or name == "Playercharacter_C" or name == "PlayerCharacter_C"
    local e
    for _, x in ipairs(calls) do if not x.done and not x.info and x.kind == kind then e = x; break end end
    if not e then e = { kind = kind }; calls[#calls + 1] = e end
    e.info, e.ctxGM, e.n, e.v = true, gmCtx, e.n or n, e.v or v
    if not gmCtx then e.verdict, e.by = true, "player action in " .. name end
    -- hold-X sale: PlayerCharacter's HoldToDestroy event calls AddMoney("Sell item", Price * k) with the player as
    -- context (kdis of PlayerCharacter's ubergraph). Selling a placed object is only ever a player action.
    if e.verdict == nil and kind == "money" and n == "Sell item" then e.verdict, e.by = true, "player sale (hold X)" end
    finish(e); sweep()
end
-- end of the call stack: whatever is still open gets the default
local function frameEnd()
    if #calls == 0 then return end
    local f = frameNo()
    local keep = {}
    for _, e in ipairs(calls) do
        if not e.done then
            if e.verdict == nil and e.tent and f and e.tentFrame == f then
                keep[#keep + 1] = e -- its call stack may still be running: decide on a later frame
            else
                if not e.info then e.info, e.verdict, e.by = true, true, "unclassified (no caller info)" end
                if e.verdict == nil and e.tent then e.verdict, e.by = true, e.tent end
                if e.verdict == nil then e.verdict, e.by = e.kind == "spend", "no player caller (host-only by default)" end
                if e.send then finish(e) else e.done = true end
            end
        end
    end
    calls = keep
end

local function wrapNet()
    local net = MP and MP.net
    if not net or rawget(net, "__ho") then return end
    local orig = net.send
    rawset(net, "__ho", true)
    rawset(net, "send", function(self, peer, raw, reliable)
        if MP.role == "client" and type(raw) == "string" and raw:find('"t"%s*:%s*"act"') then
            local ok, m = pcall(json.decode, raw)
            if ok and type(m) == "table" and m.t == "act" then
                local e
                for _, x in ipairs(calls) do if not x.done and not x.send and x.kind == m.k then e = x; break end end
                if not e then e = { kind = m.k }; calls[#calls + 1] = e end
                e.n, e.v, e.ms = m.n, m.v, m.ms
                e.send = function() return orig(self, peer, raw, reliable) end
                finish(e); sweep()
                return true
            end
        end
        return orig(self, peer, raw, reliable)
    end)
    log("money gate on")
end

local function gateActive() return MP and MP.role == "client" and not MP.applying end
local gateHooked = {}
local function hookGate()
    local function h(path, fn)
        if gateHooked[path] then return end
        local ok, err = pcall(RegisterHook, path, fn)
        gateHooked[path] = ok
        if not ok then log("gate hook %s failed: %s", path, tostring(err)) end
    end
    if not StaticFindObject(LIB) then return end
    -- same conditions as main.lua's forwarding hooks, so every call pairs with exactly one message
    h(LIB .. ":AddMoney", function(_, name, amount, _, ctx)
        -- main.lua's AddMoney forwarding also skips suppressed income: both sides must skip the same calls
        if not gateActive() or MP.suppressIncome then return end
        local n = ""; pcall(function() n = name:get():ToString() end)
        onLibCall("money", ctx:get(), n, amount:get())
    end)
    h(LIB .. ":SpendMoney", function(_, name, amount, ctx, success)
        if not gateActive() then return end
        local ok = true; pcall(function() ok = success:get() end)
        if not ok then return end
        local n = ""; pcall(function() n = name:get():ToString() end)
        onLibCall("spend", ctx:get(), n, amount:get())
    end)
    h(LIB .. ":AddEXP", function(_, amount, ctx)
        if not gateActive() then return end
        onLibCall("exp", ctx:get(), "", amount:get())
    end)
    for _, cp in ipairs({ "/Game/BP/Player/PlayerCharacter.Playercharacter_C", "/Game/BP/Player/PlayerCharacter.PlayerCharacter_C" }) do
        if StaticFindObject(cp) then
            -- the hold-X sale returns right after its AddMoney (same call stack): the player sold something
            h(cp .. ":HoldToDestroy", function() count("HoldToDestroy"); if gateActive() then decide(true, "player via HoldToDestroy", "money") end end)
            for fn, kind in pairs({ InterfaceAddMoney = "money", InterfaceSpendMoney = "spend", InterfaceAddEXP = "exp" }) do
                -- money: decided at once (a player action), as before. XP: tentative, a host-only producer that called
                -- InterfaceAddEXP returns in the same call stack and takes it back (XP leak, systems.md)
                h(cp .. ":" .. fn, function()
                    count(fn)
                    if not gateActive() then return end
                    if kind == "exp" then tentative(kind, "player via " .. fn, "pc") else decide(true, "player via " .. fn, kind) end
                end)
            end
            break
        end
    end
    -- GameManager_C overrides InterfaceAddEXP (CXXHeaderDump\GameManager.hpp), so the base hook alone misses it
    h(GM_CLASS .. ":InterfaceAddEXP", function() count("GM.InterfaceAddEXP"); if gateActive() then tentative("exp", "player via InterfaceAddEXP", "gm") end end)
    for _, fn in ipairs(PLAYER_FNS) do
        h(GM_CLASS .. ":" .. fn, function() if gateActive() then decide(true, "player via " .. fn) end end)
    end
end
----------------------------------------------------------------- joiner: undo raids
local mirror = nil           -- { w = widget, lvl, kind, seen } the banner we show for the host's raid

local function removeGameBanners()
    local list = FindAllOf("RaidInProgressWIdget_C") or {}
    for _, w in ipairs(list) do
        if valid(w) and not (mirror and mirror.w and valid(mirror.w) and w:GetAddress() == mirror.w:GetAddress()) then
            pcall(function() if w:IsInViewport() then w:RemoveFromParent(); log("joiner: removed raid banner") end end)
        end
    end
end

local function cancelRaid(rm, fn)
    HO.cancelled = HO.cancelled + 1
    log("joiner: cancelled %s (raids run on the host only)", fn)
    if valid(rm) then
        pcall(function() if valid(rm.Widget) then rm.Widget:RemoveFromParent() end end)
        pcall(function() rm.Audio:Stop() end)
        pcall(function() rm["FullRaidInProgress?"] = false end)
        pcall(function() rm["DistributorRaid?"] = false end)
    end
    removeGameBanners()
    for _, short in ipairs(EVENT_SHORT) do
        for _, a in ipairs(FindAllOf(short) or {}) do destroy(a, "raid on joiner") end
    end
    -- destroying the manager drops its pending Delay/MoveTo steps (police arriving, objects taken, workers fired)
    if valid(rm) then destroy(rm, "raid manager on joiner") end
    -- a full raid fades the screen; take the fade off if it is still up shortly after
    ExecuteWithDelay(300, function()
        ExecuteInGameThread(function()
            for _, w in ipairs(FindAllOf("UI_FadeToBlackAndBack_C") or {}) do
                pcall(function() if w:IsInViewport() then w:RemoveFromParent(); log("joiner: removed raid fade") end end)
            end
            removeGameBanners()
        end)
    end)
end

----------------------------------------------------------------- host: broadcast raids
local hostRaid = nil         -- { rm, kind, lvl, t, sent }
local function hostRaidMsg(st)
    if not hostRaid then return end
    MP.broadcast({ t = "ho_ev", k = "raid", kind = hostRaid.kind, lvl = hostRaid.lvl, st = st }, true)
end
local function hostRaidStarted(rm, fn)
    local kind = (fn == "FullRaid" and "full") or (fn == "DistributorRaid" and "distributor") or "quick"
    if hostRaid and now() - hostRaid.t < 5 and hostRaid.kind == kind then return end -- SpawnPolice etc. of the same raid
    hostRaid = { rm = rm, kind = kind, lvl = area(), t = now(), beat = now() }
    log("host: %s raid at %s -> joiners", kind, hostRaid.lvl)
    MP.event("Police raid (%s) at %s", kind, hostRaid.lvl)
    hostRaidMsg("start")
end
local function hostRaidTick()
    if not hostRaid then return end
    local rm, over = hostRaid.rm, false
    if hostRaid.kind == "quick" then
        -- a quick raid tapes the property off; it lasts while the tape is up and the host is there
        over = #(FindAllOf("BP_PoliceTape_C") or {}) == 0 or area() ~= hostRaid.lvl
        if over then log("host: raid over"); hostRaidMsg("end"); hostRaid = nil
        elseif now() - hostRaid.beat > 4 then hostRaid.beat = now(); hostRaidMsg("on") end
        return
    end
    if not valid(rm) then over = true
    else
        local w; pcall(function() w = rm.Widget end)
        local up = false
        pcall(function() up = valid(w) and w:IsInViewport() end)
        local busy = false
        pcall(function() busy = rm["FullRaidInProgress?"] or rm["DistributorRaid?"] end)
        if up then hostRaid.wasUp = true end
        -- the banner can come up after the police arrive: end when it went away, or if it never showed in 30 s
        if not up and not busy and (hostRaid.wasUp or now() - hostRaid.t > 30) then over = true end
    end
    if over or now() - hostRaid.t > 300 then
        log("host: raid over")
        hostRaidMsg("end")
        hostRaid = nil
    elseif now() - hostRaid.beat > 4 then
        hostRaid.beat = now()
        hostRaidMsg("on")
    end
end

----------------------------------------------------------------- joiner: show the host's raid
local function hideMirror()
    if mirror and valid(mirror.w) then pcall(function() mirror.w:RemoveFromParent() end) end
    if mirror and mirror.tape then
        for _, a in ipairs(FindAllOf("BP_PoliceTape_C") or {}) do destroy(a, "host's raid over") end
    end
    mirror = nil
end
-- quick raid = the property is taped off (no banner): put the same tape up here through the game's own SpawnPoliceTape
local function mirrorTape(m)
    local cls = StaticFindObject(RAID_CLASS)
    local gm = Core.gameManager()
    if not (valid(cls) and gm) then return end
    local gps = Core.gameplayStatics()
    local l = gm:K2_GetActorLocation()
    local xf = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = l.X, Y = l.Y, Z = l.Z - 5000 }, Scale3D = { X = 1, Y = 1, Z = 1 } }
    HO.mirroring = true
    pcall(function()
        local rm = gps:BeginDeferredActorSpawnFromClass(gm, cls, xf, 1, nil, 0)
        if valid(rm) then
            gps:FinishSpawningActor(rm, xf, 0)
            rm:SpawnPoliceTape()
            rm:K2_DestroyActor()
        end
    end)
    HO.mirroring = false
    mirror = { tape = true, lvl = m.lvl, kind = m.kind, seen = now() }
    log("joiner: host's quick raid at %s mirrored (police tape: %d)", tostring(m.lvl), #(FindAllOf("BP_PoliceTape_C") or {}))
end
local function showMirror(m)
    if mirror then mirror.seen = now(); return end
    if m.kind == "quick" then mirrorTape(m); return end
    local pc = Core.playerController()
    local cls = StaticFindObject(WIDGET_CLASS)
    if not valid(cls) then pcall(LoadAsset, "/Game/UI/ComputerUI/Bills/RaidInProgressWIdget"); cls = StaticFindObject(WIDGET_CLASS) end
    if not (valid(pc) and valid(cls)) then log("joiner: cannot show raid banner (no widget class)"); return end
    local w
    pcall(function() w = Core.wbl():Create(pc, cls, pc) end)
    if not valid(w) then log("joiner: raid banner create failed"); return end
    pcall(function() w:AddToViewport(0) end)
    mirror = { w = w, lvl = m.lvl, kind = m.kind, seen = now() }
    pcall(function()
        local snd = StaticFindObject(SIREN)
        if not valid(snd) then pcall(LoadAsset, "/Game/Sounds/FX/Sound_FX_Siren"); snd = StaticFindObject(SIREN) end
        if valid(snd) then Core.gameplayStatics():PlaySound2D(pc, snd, 0.6, 1.0, 0.0, nil, nil, true) end
    end)
    log("joiner: showing host's %s raid at %s", tostring(m.kind), tostring(m.lvl))
end
local function onEvent(from, m)
    if MP.role ~= "client" or from ~= MP.hostId then return end
    if m.k == "raid" then
        if m.st == "end" then
            if mirror then log("joiner: host's raid ended") end
            hideMirror()
        elseif m.lvl == area() then
            -- a full raid ends in a quick raid (tape) on the host: switch what is shown
            if mirror and mirror.kind ~= m.kind then hideMirror() end
            showMirror(m)
        else
            if m.st == "start" then MP.event("Police raid at the host's property (%s)", tostring(m.lvl)) end
            hideMirror()
        end
    end
end

----------------------------------------------------------------- bills (host -> joiner, joiner payments -> host)
local function ticksOf(dt)
    local v; pcall(function() v = dt.Ticks end)
    return v and string.format("%d", v) or nil
end
local function readBills(gm)
    local out = { lb = {}, db = {} }
    pcall(function()
        Core.forEach(gm.LocationBills, function(_, e)
            local s = e:get()
            local b = { loc = classPath(s[LB_LOC]), due = ticksOf(s[LB_DUE]), bills = {} }
            pcall(function()
                Core.forEach(s[LB_BILLS], function(_, x)
                    local bs = x:get()
                    b.bills[#b.bills + 1] = { bs[B_NAME], bs[B_AMT] }
                end)
            end)
            out.lb[#out.lb + 1] = b
        end)
    end)
    pcall(function()
        Core.forEach(gm.DailyBills, function(_, x)
            local bs = x:get()
            out.db[#out.db + 1] = { bs[B_NAME], bs[B_AMT] }
        end)
    end)
    return out
end
-- Bills are not copied wholesale (DateTime fields don't round-trip reliably from Lua); instead the two
-- players' bill lists, which start equal (same save) and grow equally (same clock), are kept equal on payment:
--  * joiner pays -> host pays the same location bill with the game's own PayBill (the one real charge;
--    the joiner's forwarded spend is dropped by the money filter);
--  * host pays (itself or for a joiner) -> joiners remove that location's bills without paying.
local function findBill(gm, loc)
    local found
    pcall(function()
        Core.forEach(gm.LocationBills, function(_, e)
            if found then return end
            local s = e:get()
            if classPath(s[LB_LOC]) == loc then found = s end
        end)
    end)
    return found
end

local function onPay(from, m)
    if not isHost() then return end
    local gm = Core.gameManager()
    if not gm then return end
    local s = findBill(gm, m.loc)
    if not s then log("host: joiner paid %s, no such bill here (already paid)", tostring(m.loc)); return end
    local before = gm.Money
    local ok, err = pcall(function() gm:PayBill(s) end)
    log("host: paid bill %s for joiner (%s) money %d -> %d", tostring(m.loc), ok and "ok" or tostring(err), before, gm.Money)
    MP.event("Partner paid the bills for %s", tostring(m.loc):match("([%w_]+)_C$") or "a property")
end

local function onPaid(from, m)
    if MP.role ~= "client" or from ~= MP.hostId or not MP.inWorld then return end
    local gm = Core.gameManager()
    if not gm or not findBill(gm, m.loc) then return end
    local cls = StaticFindObject(m.loc)
    if not valid(cls) then return end
    HO.applyingPay = true
    local ok, err = pcall(function() gm:RemoveAllBillsForProperty(cls) end)
    HO.applyingPay = false
    pcall(function() gm:RefreshBills() end)
    log("joiner: host paid %s, bill removed here (%s)", m.loc, ok and "ok" or tostring(err))
end

----------------------------------------------------------------- phone lists (host -> joiner)
-- Dealers, smuggle routes, passive drug totals and bills are GameManager arrays that the clock edits. The host's
-- copy is the real one: it sends them ({t="ho_lists"}) on change (checked each second) and at least every 5 s; the
-- joiner overwrites its copy, and again ~1.5 s after its own clock touched them (the host's next state wins).
-- Writes are IN PLACE, field by field, on the joiner's existing elements (never whole arrays of complex structs:
-- assigning arrays of structs from Lua crashes UE4SS on any wrong-typed element). Only arrays of plain structs
-- (bills: enum + int) are assigned whole. DateTimes go through MP.timesync (Ticks doesn't read in this build).
-- Struct member names: CXXHeaderDump DealerStruct / DealerStatStruct / Struct_DealerOrder / Struct_SmuggleRoute /
-- Struct_PassiveDrugTotal / DrugInventoryStruct / Struct_LocationBill / Struct_Bills.
local D_SKILL, D_CUT = "Skill_18_DD068B6F4253813C58814A98F1944493", "Cut_20_73D7790B4E0F32E3B271B2992066A48E"
local D_CI, D_STATS = "Contactinfo_5_5405B075438FFDAE3B8C5AB599FF9E41", "DealerStats_37_FE5DC26A484859D8205D01B802C3B9BF"
local D_SEED, D_STATE = "Seed_16_C224108A433C096EE7CAE4B9A1D65CF4", "DealerState_8_0013944241BB30887A665B9D8143A9FA"
local D_LOC, D_ORDERS = "DealLocation_32_B339819B417D1605697713AB226C1BCB", "Orders_28_CF2B773241124C732D5DE2A1B81C1615"
local ST_DEALS, ST_VALUE = "DealsMade_2_F8673A34495467D8CE648CA61F87C3F9", "ValueSold_4_D51B4A42430DE03ADDC2B58A623796F8"
local ST_ARR, ST_HIRE = "TimesArrested_6_545F008643F1D330042FE58477CBC7F5", "HireTime_9_11B014E54BAAEAB39BFEA7AEB56C9ADD"
local O_NAME, O_ORDER = "Name_2_E501F2664AA1AE6CB4D076921482EF1C", "Order_5_C409FF7F42C1C78690D1308155368193"
local O_PAY, O_TIME = "PayMultiplier_8_38A6A26C40EA1BBE031F81ADADB8CC31", "Ordertime_17_7B45B66A40A00AA364A7A1884A191914"
local DR_AMT, DR_VAL = "Amount_17_0337860C40FECD4FC8D099840FD6C53D", "Value_6_404B0706457AA6B86D3A7D9E05C3605D"
local DR_ID = "ID_9_F47581D34D948F3795B9B996C75CA5E6"
local SM_RET, SM_PAY = "Returntime_5_BD0351F04DB1A93AA5D6DE8760594C3B", "Payout_2_51ED9C544D0F4BA87815D4AB70E06217"
local SM_RISK, SM_BUYER = "Risk_8_DC53A32A4336D579D9A247884C97D934", "BuyerInfo_11_029CCE874AE45B7E37F669869D3F4291"
local BI_NAME = "Name_3_044414B04CFD6493BCDC9BA083D2B6E3"
local PD_HOURLY, PD_LOC = "HourlyProducedDrugs_11_18638330420D4001DABBF4AD0A4E66EF", "location_7_6BB068914FFE2D808F2DDA94A1E09CF1"
local PD_EMPTY, PD_STORED = "EmptyShelfSections_10_F4D854EC48EFBE03AB114E86C2344316", "StoredDrugs_15_59B15C2344CB0731EC097398C7F7C41E"

local L = { applied = 0, writes = 0, mismatch = {}, match = {}, sent = 0, recv = 0, rebuild = false }
HO.lists = L
local function f4(x) return string.format("%.4f", tonumber(x) or 0) end
local function tks(dt)
    local t
    if MP and MP.timesync and MP.timesync.ticksOf then t = MP.timesync.ticksOf(dt) else t = ticksOf(dt) end
    return t and string.format("%d", t) or ""
end
local function each(arr, fn) -- fn(i, struct) with i 1-based
    local i = 0
    pcall(function() Core.forEach(arr, function(_, e) i = i + 1; fn(i, e:get()) end) end)
end
local function hash(s)
    local h = 2166136261
    for i = 1, #s do h = ((h ~ s:byte(i)) * 16777619) & 0xffffffff end
    return string.format("%08x", h)
end
local function readDrugs(arr)
    local out = {}
    each(arr, function(_, d) out[#out + 1] = { str(d[DR_ID]), d[DR_AMT] or 0, d[DR_VAL] or 0 } end)
    return out
end
-- deterministic snapshot (arrays only, so both sides encode it identically)
local function readLists(gm)
    local s = { d = {}, s = {}, p = {}, b = { {}, {} } }
    each(gm.Dealers, function(_, d)
        local st, ci = d[D_STATS], d[D_CI]
        local orders = {}
        each(d[D_ORDERS], function(_, o)
            local od = o[O_ORDER]
            orders[#orders + 1] = { str(o[O_NAME]), str(od[DR_ID]), od[DR_AMT] or 0, od[DR_VAL] or 0, f4(o[O_PAY]), tks(o[O_TIME]) }
        end)
        s.d[#s.d + 1] = { ci[CI_NUM] or 0, str(ci[CI_NAME]), d[D_STATE] or 0, f4(d[D_SKILL]), f4(d[D_CUT]), d[D_SEED] or 0,
            st[ST_DEALS] or 0, st[ST_VALUE] or 0, st[ST_ARR] or 0, tks(st[ST_HIRE]), str(d[D_LOC]), orders }
    end)
    each(gm.SmuggleOrders, function(_, r)
        s.s[#s.s + 1] = { tks(r[SM_RET]), r[SM_PAY] or 0, f4(r[SM_RISK]), str(r[SM_BUYER][BI_NAME]) }
    end)
    each(gm.PassiveDrugs, function(_, p)
        s.p[#s.p + 1] = { classPath(p[PD_LOC]) or "", p[PD_EMPTY] or 0, readDrugs(p[PD_HOURLY]), readDrugs(p[PD_STORED]) }
    end)
    each(gm.LocationBills, function(_, b)
        local bills = {}
        each(b[LB_BILLS], function(_, x) bills[#bills + 1] = { x[B_NAME] or 0, x[B_AMT] or 0 } end)
        s.b[1][#s.b[1] + 1] = { classPath(b[LB_LOC]) or "", tks(b[LB_DUE]), bills }
    end)
    each(gm.DailyBills, function(_, x) s.b[2][#s.b[2] + 1] = { x[B_NAME] or 0, x[B_AMT] or 0 } end)
    return s
end
local function sums(s)
    return { d = hash(json.encode(s.d)), s = hash(json.encode(s.s)), p = hash(json.encode(s.p)), b = hash(json.encode(s.b)) },
        string.format("dealers=%d smuggle=%d passive=%d locBills=%d dailyBills=%d", #s.d, #s.s, #s.p, #s.b[1], #s.b[2])
end
HO.readLists, HO.listSums = readLists, sums

-- in-place writers (count only real changes)
local function put(o, f, v) local c; pcall(function() c = o[f] end); if c ~= v then o[f] = v; L.writes = L.writes + 1 end end
local function putF(o, f, v) local c; pcall(function() c = o[f] end); if f4(c) ~= v then o[f] = tonumber(v); L.writes = L.writes + 1 end end
local function putS(o, f, v) if str(o[f]) ~= v then o[f] = v; L.writes = L.writes + 1 end end
local function putT(o, f, v) if str(o[f]) ~= v then o[f] = FText(v); L.writes = L.writes + 1 end end
local function putDT(o, f, v)
    if v == "" or tks(o[f]) == v then return end
    local t = math.tointeger(tonumber(v))
    if t and MP.timesync and MP.timesync.setDateTime then MP.timesync.setDateTime(o, f, t); L.writes = L.writes + 1 end
end
local function miss(list, why)
    L.mismatch[list] = (L.mismatch[list] or 0) + 1
    if (L.mismatch[list] or 0) <= 5 or L.mismatch[list] % 20 == 0 then log("joiner lists: %s not applied: %s", list, why) end
end
local function arrNum(a) local n = 0; pcall(function() n = a:GetArrayNum() end); return n end
local function applyDrugs(arr, want, what)
    local n = arrNum(arr)
    if #want == 0 and n > 0 then arr:Empty(); L.writes = L.writes + 1; return end
    if n ~= #want then miss("passive", string.format("%s count %d vs host %d", what, n, #want)); return end
    for i = 1, n do
        local d, w = arr[i], want[i]
        if str(d[DR_ID]) ~= w[1] then miss("passive", what .. " drug " .. w[1] .. " order differs"); return end
        put(d, DR_AMT, w[2]); put(d, DR_VAL, w[3])
    end
end

local function applyLists(gm, s)
    -- dealers: same dealers in the same order (hire order); state, skill, cut, stats, location, orders
    local arr = gm.Dealers
    local n = arrNum(arr)
    if n ~= #s.d then miss("dealers", string.format("count %d vs host %d", n, #s.d)) end
    for i = 1, math.min(n, #s.d) do
        local w, d = s.d[i], arr[i]
        local ci = d[D_CI]
        if ci[CI_NUM] ~= w[1] or str(ci[CI_NAME]) ~= w[2] then miss("dealers", "dealer " .. i .. " is " .. str(ci[CI_NAME]) .. " here, " .. w[2] .. " on the host")
        else
            put(d, D_STATE, w[3]); putF(d, D_SKILL, w[4]); putF(d, D_CUT, w[5]); put(d, D_SEED, w[6])
            local st = d[D_STATS]
            put(st, ST_DEALS, w[7]); put(st, ST_VALUE, w[8]); put(st, ST_ARR, w[9]); putDT(st, ST_HIRE, w[10])
            putT(d, D_LOC, w[11])
            local oa, wo = d[D_ORDERS], w[12]
            local on = arrNum(oa)
            if #wo == 0 and on > 0 then oa:Empty(); L.writes = L.writes + 1
            elseif on ~= #wo then miss("dealers", string.format("%s orders %d vs host %d", w[2], on, #wo))
            else
                for k = 1, on do
                    local o, x = oa[k], wo[k]
                    local od = o[O_ORDER]
                    if str(od[DR_ID]) ~= x[2] then miss("dealers", w[2] .. " order " .. k .. " drug differs")
                    else putS(o, O_NAME, x[1]); put(od, DR_AMT, x[3]); put(od, DR_VAL, x[4]); putF(o, O_PAY, x[5]); putDT(o, O_TIME, x[6]) end
                end
            end
        end
    end
    -- smuggle routes
    arr = gm.SmuggleOrders
    n = arrNum(arr)
    if #s.s == 0 and n > 0 then arr:Empty(); L.writes = L.writes + 1
    elseif n ~= #s.s then miss("smuggle", string.format("count %d vs host %d", n, #s.s))
    else
        for i = 1, n do
            local r, w = arr[i], s.s[i]
            putDT(r, SM_RET, w[1]); put(r, SM_PAY, w[2]); putF(r, SM_RISK, w[3])
        end
    end
    -- passive drug totals, matched by property
    local byLoc = {}
    for _, w in ipairs(s.p) do byLoc[w[1]] = w end
    arr = gm.PassiveDrugs
    n = arrNum(arr)
    if n ~= #s.p then miss("passive", string.format("count %d vs host %d", n, #s.p)) end
    for i = 1, n do
        local p = arr[i]
        local w = byLoc[classPath(p[PD_LOC]) or ""]
        if w then
            put(p, PD_EMPTY, w[2])
            applyDrugs(p[PD_HOURLY], w[3], "hourly")
            applyDrugs(p[PD_STORED], w[4], "stored")
        end
    end
    -- location bills: one entry per property per day (a property can be listed several times), so they are
    -- compared in order. Same properties in the same order -> due date + bill lines written in place.
    local hb = s.b[1]
    local function order()
        local cur = {}
        each(gm.LocationBills, function(_, b) cur[#cur + 1] = classPath(b[LB_LOC]) or "" end)
        local same = #cur == #hb
        if same then for i = 1, #cur do if cur[i] ~= hb[i][1] then same = false end end end
        return same, cur
    end
    local same, cur = order()
    if not same then
        -- a property the host has no bill for at all: the game's own RemoveAllBillsForProperty
        local hostHas, done = {}, {}
        for _, w in ipairs(hb) do hostHas[w[1]] = true end
        for _, loc in ipairs(cur) do
            if not hostHas[loc] and not done[loc] then
                done[loc] = true
                local cls = StaticFindObject(loc)
                if valid(cls) then
                    HO.applyingPay = true
                    pcall(function() gm:RemoveAllBillsForProperty(cls) end)
                    HO.applyingPay = false
                    L.writes = L.writes + 1
                    log("joiner lists: bills for %s removed (none on the host)", loc)
                end
            end
        end
        same, cur = order()
    end
    if not same then
        -- NOT rebuilt: assigning gm.LocationBills a Lua list of Struct_LocationBill (class + plain bill array) crashed
        -- the joiner (test 2026-12-18 03:34, Saved_p2\Crashes\UECC-...C49C705A..._0000). The joiner's own clock adds the
        -- same daily bills at the same time, so counts normally agree; a mismatch is logged and retried next update.
        miss("bills", string.format("location bills %d here vs %d on the host (order/count differs)", #cur, #hb))
    end
    if same then
        local arr2 = gm.LocationBills
        for i = 1, arrNum(arr2) do
            local b, w = arr2[i], hb[i]
            putDT(b, LB_DUE, w[2])
            local lines = {}
            each(b[LB_BILLS], function(_, x) lines[#lines + 1] = { x[B_NAME] or 0, x[B_AMT] or 0 } end)
            if json.encode(lines) ~= json.encode(w[3]) then
                -- in place only (a Lua table assigned to a TArray of structs can crash UE4SS): same count -> fields,
                -- host has none -> Empty(), different count -> logged, left to the joiner's own clock
                local arr3 = b[LB_BILLS]
                if #w[3] == 0 then pcall(function() arr3:Empty() end); L.writes = L.writes + 1
                elseif arrNum(arr3) == #w[3] then
                    for k = 1, #w[3] do local x = arr3[k]; put(x, B_NAME, w[3][k][1]); put(x, B_AMT, w[3][k][2]) end
                else miss("bills", string.format("bill lines %d here vs %d on the host", arrNum(arr3), #w[3])) end
            end
        end
    end
    local cur = {}
    each(gm.DailyBills, function(_, x) cur[#cur + 1] = { x[B_NAME] or 0, x[B_AMT] or 0 } end)
    if json.encode(cur) ~= json.encode(s.b[2]) then
        local arr4 = gm.DailyBills
        if #s.b[2] == 0 then pcall(function() arr4:Empty() end); L.writes = L.writes + 1
        elseif arrNum(arr4) == #s.b[2] then
            for k = 1, #s.b[2] do local x = arr4[k]; put(x, B_NAME, s.b[2][k][1]); put(x, B_AMT, s.b[2][k][2]) end
        else miss("bills", string.format("daily bills %d here vs %d on the host", arrNum(arr4), #s.b[2])) end
    end
end

local hostLists = { at = 0, sum = nil }
local joinLists = { msg = nil, pending = false, reapplyAt = nil, lastLog = 0, lastSum = nil }
local LIST_FNS = { CheckDealers = 1, ["Dealer Finish Deal"] = 1, ArrestDealer = 1, SpawnDealerForPickup = 1, CheckSmuggleRoutes = 1,
    FailSmuggleRoute = 1, AddPassiveProduct = 1, OverrideShelvesWithPassiveDrugs = 1, UpdateDailyBills = 1, AddPassiveBills = 1,
    AddOutStandingBills = 1, CheckDueBills = 1, TimeCheck = 1, PayBill = 1 }
listsChanged = function(fn)
    if not LIST_FNS[fn] then return end
    if isHost() then hostLists.dirty = true
    elseif isJoiner() and joinLists.msg then joinLists.reapplyAt = now() + 1.5 end
end
local function hostListsTick(force)
    local gm = Core.gameManager()
    if not gm or not next(MP.peers or {}) then return end
    if not force and not hostLists.dirty and now() - hostLists.at < 1 then return end
    local s = readLists(gm)
    local sm, counts = sums(s)
    local key = sm.d .. sm.s .. sm.p .. sm.b
    if force or key ~= hostLists.sum or now() - hostLists.at >= 5 then
        if key ~= hostLists.sum then log("LISTS host sum d=%s s=%s p=%s b=%s %s", sm.d, sm.s, sm.p, sm.b, counts) end
        hostLists.sum, hostLists.at = key, now()
        L.sent = L.sent + 1
        MP.broadcast({ t = "ho_lists", l = s, h = sm }, true)
    end
    hostLists.dirty = false
end
local function joinerApplyLists(why)
    -- autosync.lua copies the whole GameManager (these lists included, orders and all) with the engine's own import
    if MP.autosync and MP.autosync.on then return end
    local gm = Core.gameManager()
    local m = joinLists.msg
    if not (gm and m) then return end
    local w0 = L.writes
    local ok, err = pcall(applyLists, gm, m.l)
    L.applied = L.applied + 1
    if not ok then log("joiner lists: apply error: %s", tostring(err)) end
    local mine, counts = sums(readLists(gm))
    local res = {}
    for _, k in ipairs({ "d", "s", "p", "b" }) do
        local same = m.h and mine[k] == m.h[k]
        if same then L.match[k] = (L.match[k] or 0) + 1 end
        res[#res + 1] = string.format("%s=%s(%s)", k, mine[k], same and "match" or ("HOST " .. tostring(m.h and m.h[k])))
    end
    local key = table.concat(res, " ")
    -- routine sync: logged when the result changes, else once a minute (writes alone are counted, not logged)
    if key ~= joinLists.lastSum or now() - joinLists.lastLog > 60 then
        joinLists.lastSum, joinLists.lastLog = key, now()
        log("LISTS joiner %s: %s %s writes+%d", why, key, counts, L.writes - w0)
    end
end
local function onLists(from, m)
    if MP.role ~= "client" or from ~= MP.hostId or type(m.l) ~= "table" then return end
    L.recv = L.recv + 1
    joinLists.msg, joinLists.pending = m, true
end
-- joiner: write the host's lists back on the next tick (after its own dealer/bill events)
HO.reapplyListsSoon = function() if joinLists.msg then joinLists.reapplyAt = now() end end
local function joinerListsTick()
    if not isJoiner() or MP.loading then return end
    if joinLists.pending then joinLists.pending = false; joinerApplyLists("host update")
    elseif joinLists.reapplyAt and now() >= joinLists.reapplyAt then joinLists.reapplyAt = nil; joinerApplyLists("after local clock") end
end

----------------------------------------------------------------- NPC stand-ins (host -> joiner)
-- Host-only NPCs (dealers, police, goons, landlord, haste customers) are removed on the joiner (NPC gate). The host
-- sends their positions 5x a second; the joiner shows a puppet (puppets.lua's walking character, no collision, no
-- logic) for each one in the same level. Keys "npc:<id>" in the shared puppet list; main.lua's loop animates them.
local NPC_KINDS = { NPC_Dealer_base_C = "Dealer", Char_Police_C = "Police", Char_DistrGoon_C = "Goon", Char_Landlord_C = "Landlord",
    NPC_Customer_HasteOrder_C = "Customer", Worker_base_New_C = "Worker", Worker_Restocker_Base_C = "Worker" }
local NPC_MAX = 24
local npcHost = { empty = true }
local npcJoin = { msg = nil, at = 0, shown = {}, count = 0, logged = 0 }
HO.npc = npcJoin
local function r1(x) return math.floor((x or 0) * 10 + 0.5) / 10 end
local function hostNpcTick()
    if not next(MP.peers or {}) then return end
    local list = {}
    for cls, kind in pairs(NPC_KINDS) do
        -- (5 Hz positions, but the actor lists are re-scanned once a second: 7 full object-array walks, not 35)
        for _, a in ipairs(Core.findAll(cls, 1)) do
            if #list < NPC_MAX and valid(a) then
                pcall(function()
                    -- (2026-12-18 test: a haste customer was sent at 0,0,0 - a hidden/pending actor at the origin;
                    -- read the mesh/root component instead and never send an actor sitting exactly at the origin)
                    local hidden = false
                    pcall(function() hidden = a.bHidden or a:IsActorBeingDestroyed() end)
                    if hidden then return end
                    local l, r = a:K2_GetActorLocation(), a:K2_GetActorRotation()
                    if math.abs(l.X) < 1 and math.abs(l.Y) < 1 then
                        pcall(function() l = a.RootComponent:K2_GetComponentLocation() end)
                        if math.abs(l.X) < 1 and math.abs(l.Y) < 1 then pcall(function() l = a.Mesh:K2_GetComponentLocation(); l = { X = l.X, Y = l.Y, Z = l.Z + 90 } end) end
                    end
                    if math.abs(l.X) < 1 and math.abs(l.Y) < 1 then return end
                    local hh = 90; pcall(function() hh = a.CapsuleComponent:GetScaledCapsuleHalfHeight() end)
                    local look; pcall(function() local P = package.loaded["puppets"]; if P and P.npcLookFor then look = P.npcLookFor(a) end end)
                    local e = { string.format("%x", a:GetAddress()), kind, r1(l.X), r1(l.Y), r1(l.Z - hh), r1(r.Yaw), look or false }
                    if cls == "NPC_Customer_HasteOrder_C" then pcall(function() e[8] = a.HasteOrder[HO_ID] end) end -- [7] = look (puppets.lua)
                    list[#list + 1] = e
                end)
            end
        end
    end
    if #list == 0 and npcHost.empty then return end
    npcHost.empty = #list == 0
    MP.broadcast({ t = "ho_npc", lvl = area(), n = list }, false)
end
local function onNpc(from, m)
    if MP.role ~= "client" or from ~= MP.hostId then return end
    npcJoin.msg, npcJoin.at = m, now()
end
local function puppetsMod() return package.loaded["puppets"] end
local function clearNpcPuppets()
    local P = puppetsMod()
    for key in pairs(npcJoin.shown) do if P then pcall(P.remove, key) end end
    npcJoin.shown = {}
end
local function joinerNpcTick()
    if not isJoiner() or MP.loading then return end
    local P = puppetsMod()
    if not P then return end
    local m = npcJoin.msg
    if not m or now() - npcJoin.at > 2 or m.lvl ~= area() then
        if next(npcJoin.shown) then clearNpcPuppets() end
        return
    end
    local seen = {}
    -- each new 5 Hz message goes into the puppets' snapshot buffers once (arrival time as the stamp, velocity
    -- from the previous snapshot, drawn 250 ms in the past so there is always a snapshot pair to interpolate)
    local fresh = npcJoin.pushedAt ~= npcJoin.at
    npcJoin.pushedAt = npcJoin.at
    for _, e in ipairs(m.n or {}) do
        local key = "npc:" .. tostring(e[1])
        seen[key] = true
        if fresh and P.push then
            pcall(P.push, key, { ts = npcJoin.at * 1000, x = e[3], y = e[4], z = e[5], yaw = e[6], interp = 250 })
        end
        if not (P.list and P.list[key]) then npcJoin.shown[key] = nil end -- world change cleared the list
        local ok, err = pcall(P.update, key, e[2], { x = e[3], y = e[4], z = e[5], yaw = e[6], look = e[7] or nil })
        if ok then
            pcall(P.setVisible, key, true)
            if not npcJoin.shown[key] then
                npcJoin.count = npcJoin.count + 1
                if npcJoin.logged < 20 then npcJoin.logged = npcJoin.logged + 1; log("joiner: showing host's %s (%s) at %.0f %.0f %.0f", e[2], key, e[3], e[4], e[5]) end
            end
            npcJoin.shown[key] = e[2]
        else log("joiner: NPC stand-in error: %s", tostring(err)) end
    end
    for key in pairs(npcJoin.shown) do
        if not seen[key] then pcall(P.remove, key); npcJoin.shown[key] = nil end
    end
end
----------------------------------------------------------------- hooks
local hooked = {}
local function hook(path, fn)
    if hooked[path] then return true end
    local ok, err = pcall(RegisterHook, path, fn)
    if ok then hooked[path] = true else log("hook %s failed: %s", path, tostring(err)) end
    return ok
end

local function ensureHooks()
    if not StaticFindObject(GM_CLASS) then return false end
    for _, fn in ipairs(PRODUCER_FNS) do if fn ~= "PayBill" then
        hook(GM_CLASS .. ":" .. fn, function() systemRan(fn) end) end
    end
    -- the joiner paid a bill: let the host do it
    hook(GM_CLASS .. ":PayBill", function(_, bill)
        systemRan("PayBill")
        if HO.applyingPay then return end
        local loc; pcall(function() loc = classPath(bill:get()[LB_LOC]) end)
        if not loc then return end
        if HO.billPaid then HO.billPaid(loc) end -- action bill.pay (host authority); the old ho_pay/ho_paid path is gone
    end)
    -- hooked once the game itself has the raid class loaded (this runs every tick), never LoadAsset'd here: a class
    -- only we loaded has no references, is garbage collected within a minute, and UE4SS then frees its hooks on its
    -- own GC thread while Lua runs on the game thread (heap corruption; see "hooks across map loads" in DLT.core)
    local rmc = StaticFindObject(RAID_CLASS)
    if valid(rmc) then
        for _, fn in ipairs(RAID_FNS) do
            hook(RAID_CLASS .. ":" .. fn, function(self)
                systemRan("Raid." .. fn)
                local rm = self:get()
                if HO.mirroring then return end
                if isJoiner() then cancelRaid(rm, fn)
                elseif isHost() and fn ~= "SpawnPoliceTape" and fn ~= "SpawnPolice" then hostRaidStarted(rm, fn) end
            end)
        end
        hook(RAID_CLASS .. ":OnPoliceReturned", function() count("Raid.OnPoliceReturned") end)
    end
    return true
end

local spawnWatch = false
local function watchSpawns()
    if spawnWatch then return end
    spawnWatch = true
    -- every Character (NPC) that appears; the player pawn (GameManager_C) is a Character too
    local ok, err = Core.onNew("/Script/Engine.Character", function(a)
        local cn = "?"; pcall(function() cn = a:GetClass():GetFName():ToString() end)
        if cn == "GameManager_C" or cn:find("^Default__") then return end
        count("spawn:" .. cn)
        if not isJoiner() or not settled() then return end
        local isLocal = false
        for _, pat in ipairs(LOCAL_CHARS) do if cn:find(pat) then isLocal = true end end
        for _, pat in ipairs(NEVER_LOCAL) do if cn:find(pat, 1, true) then isLocal = false end end
        if isLocal then count("localspawn:" .. cn); return end
        HO.hostSpawns = (HO.hostSpawns or 0) + 1
        pcall(function() HO.swept = HO.swept or {}; HO.swept[a:GetAddress()] = true end)
        -- let it finish spawning, then take it away
        ExecuteWithDelay(100, function() ExecuteInGameThread(function()
            if isJoiner() then destroy(a, "host-only NPC " .. cn) end
        end) end)
    end)
    if not ok then log("character watch failed: %s", tostring(err)) end
end

-- host-only NPCs the joiner's own systems spawn while the world loads (before the NPC gate is live)
local HOST_NPC_CLASSES = { "NPC_Dealer_base_C", "Char_Police_C", "Char_DistrGoon_C", "NPC_Customer_HasteOrder_C" }

-- host-only actors that come with the level (workers and their manager): frozen on the joiner
local function freezeHostActors()
    HO.swept = HO.swept or {}
    for _, cls in ipairs(HOST_NPC_CLASSES) do
        for _, a in ipairs(FindAllOf(cls) or {}) do
            local ad; pcall(function() ad = a:GetAddress() end)
            if valid(a) and ad and not HO.swept[ad] then
                HO.swept[ad] = true -- destroyed actors stay listed until garbage collection: remove each once
                HO.hostSpawns = (HO.hostSpawns or 0) + 1
                destroy(a, "host-only NPC " .. cls)
            end
        end
    end
    local n = 0
    for _, cls in ipairs(FREEZE_CLASSES) do
        for _, a in ipairs(FindAllOf(cls) or {}) do
            if valid(a) then
                local frozen = false
                pcall(function() frozen = a.CustomTimeDilation == 0 end)
                if not frozen then
                    pcall(function() a:SetActorTickEnabled(false) end)
                    pcall(function() a.CustomTimeDilation = 0 end)
                    pcall(function() a:SetActorHiddenInGame(true) end) -- the host's workers are shown as stand-ins
                    n = n + 1
                end
            end
        end
    end
    if n > 0 then HO.frozen = (HO.frozen or 0) + n; log("joiner: froze %d host-only actors (workers)", n) end
end

-- the co-managed phone section runs inside its own function: the main chunk is at Lua's 200-locals limit
local CO = (function()
----------------------------------------------------------------- action pipeline (host authority)
-- Every shared phone/order interaction is an ACTION KIND with an explicit authority (the host), validate, apply,
-- predict, rollback and broadcast (mirror) step:
--   spec = { validate(args, from) -> ok, why ; apply(args, from) -> result ; rollback(args, why) (requester) ;
--            confirm(args, result) (requester) ; broadcast(args, result, by) (every joiner, after apply) ;
--            timeoutMs }
--   Act.run(kind, args): on the host validate+apply at once, then broadcast to joiners. On a joiner the request goes
--   to the host ({t="ho_aq"}, reliable); the host answers the requester ({t="ho_ar"}) and broadcasts ({t="ho_a"}).
--   The host handles requests one at a time in arrival order (game thread, reliable ordered channel), so two players
--   pressing the same button at once give exactly one apply: the second validate fails ("already") and its
--   requester rolls back. No answer within timeoutMs (default 5 s) -> rollback(args, "timeout").
-- Most kinds are run from a post-hook (UE4SS Blueprint hooks fire on RETURN), so the game has already done the local
-- part on the requester: that IS the prediction (args.pre = true) and rollback undoes it.
-- When the net agent's MP.action lands (same spec fields), Act forwards define/run to it.
local HOST_SELF = "@host"
local Act = { defs = {}, seq = 0, pending = {}, n = { run = 0, ok = 0, no = 0, timeout = 0, mirror = 0 } }
HO.act = Act
local G = { on = false }      -- true while hostonly itself calls game functions (its own hooks ignore those calls)
local function guarded(fn, ...)
    local was = G.on
    G.on = true
    local ok, err = pcall(fn, ...)
    G.on = was
    if not ok then log("action: game call failed: %s", tostring(err)) end
    return ok, err
end
local function isSelf(from) return from == HOST_SELF or (MP ~= nil and MP.me ~= nil and from == MP.me) end
local function realAction() return MP and type(MP.action) == "table" and MP.action.define and MP.action.run end
-- hostonly's spec -> MP.action's spec (actions.lua): broadcast becomes delta/onDelta (the requester gets it too, after
-- commit: every mirror below is idempotent), a post-hook action (args.pre) predicts nothing (the game already did it).
local function toActionSpec(kind, s)
    return {
        authority = function() return isHost() and MP.me or MP.hostId end,
        entity = s.entity,
        validate = s.validate,
        apply = s.apply,
        delta = function(a, r, from) return { a = a, r = r, by = from } end,
        onDelta = function(d, ctx)
            if not s.broadcast or not isJoiner() then return end
            Act.n.mirror = Act.n.mirror + 1
            local ok, err = pcall(s.broadcast, d.a or {}, d.r, d.by)
            if not ok then log("action %s mirror error: %s", kind, tostring(err)) end
        end,
        predict = function(a) return a.pre and "game" or "none" end,
        rollback = function(a, why) Act.n.no = Act.n.no + 1; if s.rollback then s.rollback(a, why) end end,
        commit = function(a, r) if s.confirm then s.confirm(a, r) end end,
        timeout = s.timeoutMs or 4000,
        quiet = s.quiet,
    }
end
function Act.define(kind, spec)
    Act.defs[kind] = spec
    if realAction() then MP.action.define(kind, toActionSpec(kind, spec)) end
end
function Act.registerAll() -- MP is known only from HO.init on
    if not realAction() then log("action: MP.action missing, using hostonly's own host-authority requests"); return end
    for k, s in pairs(Act.defs) do MP.action.define(k, toActionSpec(k, s)) end
    log("action: %d phone/order/lock kinds registered with MP.action", (function() local n = 0; for _ in pairs(Act.defs) do n = n + 1 end; return n end)())
end
local function peerName(id)
    if isSelf(id) or id == MP.hostId then return (MP.hostId and MP.peers[MP.hostId] and MP.peers[MP.hostId].name) or "Host" end
    return (MP.peers and MP.peers[id] and MP.peers[id].name) or "Partner"
end
Act.peerName = peerName
function Act.run(kind, args)
    local d = Act.defs[kind]
    if not d then log("action: unknown kind %s", kind); return false end
    Act.n.run = Act.n.run + 1
    if realAction() then
        -- on the host the queue runs at once (same call); a host-side deny calls our rollback here (MP.action only
        -- rolls back requesters on other machines)
        local host = isHost()
        MP.action.run(kind, args, function(ok, why)
            if ok then Act.n.ok = Act.n.ok + 1 elseif host then
                Act.n.no = Act.n.no + 1
                log("action %s by host REJECTED: %s", kind, tostring(why))
                if d.rollback then pcall(d.rollback, args, why) end
            end
        end)
        return true
    end
    if isHost() then
        local ok, why = true, nil
        if d.validate then ok, why = d.validate(args, HOST_SELF) end
        if not ok then
            Act.n.no = Act.n.no + 1
            log("action %s by host REJECTED: %s", kind, tostring(why))
            if d.rollback then pcall(d.rollback, args, why) end
            return false, why
        end
        local res = d.apply and d.apply(args, HOST_SELF) or nil
        Act.n.ok = Act.n.ok + 1
        MP.broadcast({ t = "ho_a", k = kind, a = args, r = res, by = HOST_SELF }, true)
        return true, res
    elseif isJoiner() then
        Act.seq = Act.seq + 1
        Act.pending[Act.seq] = { k = kind, a = args, at = now(), to = (d.timeoutMs or 5000) / 1000 }
        MP.send(MP.hostId, { t = "ho_aq", k = kind, a = args, s = Act.seq }, true)
        return true
    end
    return false, "no session"
end
local function onActRequest(from, m)
    if not isHost() then return end
    local d = Act.defs[m.k]
    if not d then MP.send(from, { t = "ho_ar", s = m.s, ok = false, why = "unknown" }, true); return end
    local ok, why = true, nil
    if d.validate then
        local okV, a, b = pcall(d.validate, m.a or {}, from)
        if okV then ok, why = a, b else ok, why = false, "validate error " .. tostring(a) end
    end
    if not ok then
        Act.n.no = Act.n.no + 1
        log("action %s from %s REJECTED: %s", m.k, peerName(from), tostring(why))
        MP.send(from, { t = "ho_ar", s = m.s, ok = false, why = why }, true)
        return
    end
    local okA, res = true, nil
    if d.apply then okA, res = pcall(d.apply, m.a or {}, from) end
    if not okA then
        log("action %s from %s apply error: %s", m.k, peerName(from), tostring(res))
        MP.send(from, { t = "ho_ar", s = m.s, ok = false, why = "apply error" }, true)
        return
    end
    Act.n.ok = Act.n.ok + 1
    log("action %s from %s applied", m.k, peerName(from))
    MP.send(from, { t = "ho_ar", s = m.s, ok = true, r = res }, true)
    MP.broadcast({ t = "ho_a", k = m.k, a = m.a, r = res, by = from }, true)
end
local function onActReply(from, m)
    if MP.role ~= "client" or from ~= MP.hostId then return end
    local p = Act.pending[m.s]
    if not p then return end
    Act.pending[m.s] = nil
    local d = Act.defs[p.k]
    if m.ok then
        if d and d.confirm then pcall(d.confirm, p.a, m.r) end
    else
        Act.n.no = Act.n.no + 1
        log("action %s rejected by the host: %s", p.k, tostring(m.why))
        if d and d.rollback then local ok, err = pcall(d.rollback, p.a, m.why); if not ok then log("rollback error: %s", tostring(err)) end end
    end
end
local function onActDone(from, m)
    if MP.role ~= "client" or from ~= MP.hostId or not MP.inWorld then return end
    local d = Act.defs[m.k]
    if not (d and d.broadcast) then return end
    Act.n.mirror = Act.n.mirror + 1
    local ok, err = pcall(d.broadcast, m.a or {}, m.r, m.by)
    if not ok then log("action %s mirror error: %s", m.k, tostring(err)) end
end
local function actTick()
    for s, p in pairs(Act.pending) do
        if now() - p.at > p.to then
            Act.pending[s] = nil
            Act.n.timeout = Act.n.timeout + 1
            local d = Act.defs[p.k]
            log("action %s: no answer from the host, rolled back", p.k)
            if d and d.rollback then pcall(d.rollback, p.a, "timeout") end
        end
    end
end
local function pendingAction(kind, pred)
    for _, p in pairs(Act.pending) do if p.k == kind and pred(p.a) then return true end end
    return false
end

----------------------------------------------------------------- co-managed phone: special (haste) orders
-- Game flow (kdis.py on GameManager / UI_App_HasteOrder / PhoneUI / NPC_Customer_HasteOrder, 2026-12-18):
--  * CheckHasteOrderCooldown (clock) -> CreateHasteOrderRequest: only if DrugLog has entries ("Get Random Valid Drug"
--    from DrugLog), makes a Struct_HasteOrder, stores it in PhoneAppComponent_HasteOrder.HasteOrder (the pending
--    request) and rings the phone: PhoneUI.SendCall("Special order from <name>", that component).
--  * Answering opens UI_App_HasteOrder (reads the component's HasteOrder). Accept -> GameManager.AcceptHasteOrder(Order)
--    = HasteOrders.Add (no money). Decline = the widget closes (nothing else).
--  * Level load -> SpawnHasteOrderCustomers (one NPC_Customer_HasteOrder per accepted order at BP_HasteOrderLocation);
--    the deal pays through the customer (InterfaceAddMoney) and calls RemoveHasteOrder(Order) = HasteOrders.RemoveItem.
-- Multiplayer (players co-manage one empire): the host generates; the joiner's own generation stays off (cooldown
-- pushed, its own request undone). Every request is mirrored to joiners by order ID (component + ringing phone);
-- either player can accept/decline (actions below, host decides); accepted orders are kept equal on both phones
-- (haste.sync from the host's HasteOrders); delivery is HOST-SIDE (customers exist on the host only; the joiner sees
-- stand-ins), so the money is paid once, by the host's customer.
local HO_ORDER = "Order_6_769E1C9249E1E9875F09A788F23FD203"
local HO_MULT = "PayMultiplier_16_4D3248DA45C81F4FBCE6129B81F1E040"
local HO_DT = "DeliveryTime_9_974F9E02469A34EAA015F1AA8F0B90AD"
local DR_NAME, DR_COLOR = "Name_2_CAECAA8641D7687B249CBD934510E3F1", "Color_22_1512FDF34C04374D912593B1667251F7"
local DR_TYPE, DR_ICON = "DrugType_14_D61F661F4BD0C13A84E8EFA50BF60035", "IconActor_28_FDCEA90F4A4EABC24577E69801F4A7C1"
local APP_HASTE = "/Game/UI/PhoneUI/HasteOrder/UI_App_HasteOrder.UI_App_HasteOrder_C"
local H = { offer = nil, accepted = {}, mine = {}, sig = nil, syncAt = 0, n = { offers = 0, accepts = 0, declines = 0, removed = 0, dedup = 0 } }
HO.haste = H

local function readOrder(h)
    local o = { id = 0, name = "", d = {} }
    pcall(function() o.id = h[HO_ID] or 0 end)
    pcall(function() o.name = str(h[HO_NAME]) end)
    pcall(function() o.mult = h[HO_MULT] end)
    pcall(function() o.dt = tks(h[HO_DT]) end)
    pcall(function()
        local od = h[HO_ORDER]
        o.d.n = str(od[DR_NAME]); o.d.a = od[DR_AMT]; o.d.v = od[DR_VAL]; o.d.id = str(od[DR_ID]); o.d.ty = od[DR_TYPE]
        pcall(function() o.d.ic = classPath(od[DR_ICON]) end)
        pcall(function() local c = od[DR_COLOR].SpecifiedColor; o.d.c = { c.R, c.G, c.B, c.A } end)
    end)
    return o
end
HO.readOrder = readOrder
-- field by field into an existing Struct_HasteOrder (the component's). The drug's instanced custom struct (strain
-- data, used only for the order's thumbnail) can't be written from Lua and keeps whatever it held.
local function writeOrder(h, o)
    pcall(function() h[HO_NAME] = o.name or "" end)
    pcall(function() h[HO_ID] = o.id or 0 end)
    pcall(function() if o.mult then h[HO_MULT] = o.mult end end)
    pcall(function()
        local t = o.dt and math.tointeger(tonumber(o.dt))
        if t and MP.timesync and MP.timesync.setDateTime then MP.timesync.setDateTime(h, HO_DT, t) end
    end)
    local od; pcall(function() od = h[HO_ORDER] end)
    if not od or not o.d then return end
    pcall(function() od[DR_NAME] = FText(o.d.n or "") end)
    pcall(function() od[DR_AMT] = o.d.a or 0 end)
    pcall(function() od[DR_VAL] = o.d.v or 0 end)
    pcall(function() od[DR_ID] = o.d.id or "" end)
    pcall(function() if o.d.ty then od[DR_TYPE] = o.d.ty end end)
    pcall(function()
        if o.d.ic and o.d.ic ~= "" then
            local cls = StaticFindObject(o.d.ic)
            if not valid(cls) then pcall(LoadAsset, o.d.ic:match("^(.-)%.") or o.d.ic); cls = StaticFindObject(o.d.ic) end
            if valid(cls) then od[DR_ICON] = cls end
        end
    end)
    pcall(function()
        if o.d.c then local c = od[DR_COLOR].SpecifiedColor; c.R, c.G, c.B, c.A = o.d.c[1], o.d.c[2], o.d.c[3], o.d.c[4] end
    end)
end
local function hasteComp(gm) local c; pcall(function() c = gm.PhoneAppComponent_HasteOrder end); return valid(c) and c or nil end
local function clearComp(gm)
    local c = hasteComp(gm)
    if not c then return end
    pcall(function() c.HasteOrder[HO_ID] = 0; c.HasteOrder[HO_NAME] = "" end)
    pcall(function() c["Notification?"] = false end)
end
-- the open haste-app widgets and a ringing call for the haste app go away (order taken/declined by the other player)
local function closeHasteUI(gm)
    local n = 0
    for _, w in ipairs(FindAllOf("UI_App_HasteOrder_C") or {}) do
        pcall(function()
            if not valid(w) then return end
            local shown = w:IsInViewport()
            if not shown then local par; pcall(function() par = w:GetParent() end); shown = valid(par) end
            if shown then w:RemoveFromParent(); n = n + 1 end
        end)
    end
    local c = hasteComp(gm)
    pcall(function()
        for _, w in ipairs(FindAllOf("PhoneUI_C") or {}) do
            if valid(w) and (w["Call?"] or w["Notif?"]) and (not c or w.NotifApp == c or (valid(w.NotifApp) and w.NotifApp:GetAddress() == c:GetAddress())) then
                w["Call?"] = false; w["Notif?"] = false
                pcall(function() w:PlayAnimation(w.NotifDissapear, 0, 1, 0, 1.0, false) end)
                pcall(function() w.NotifBox:SetVisibility(1) end)
                n = n + 1
            end
        end
    end)
    return n
end
local function findOrder(gm, id)
    local arr; pcall(function() arr = gm.HasteOrders end)
    if not arr then return nil end
    local n = arrNum(arr)
    for i = 1, n do
        local e; pcall(function() e = arr[i] end)
        local eid; pcall(function() eid = e[HO_ID] end)
        if eid == id then return e, i end
    end
    return nil
end
local function orderIds(gm)
    local ids = {}
    each(gm.HasteOrders, function(_, h) ids[#ids + 1] = h[HO_ID] or 0 end)
    return ids
end
local function countId(gm, id) local k = 0; for _, x in ipairs(orderIds(gm)) do if x == id then k = k + 1 end end; return k end
-- add an accepted order through the game's own AcceptHasteOrder, via the component (struct written field by field)
local function addAccepted(gm, o)
    if findOrder(gm, o.id) then return false end
    local c = hasteComp(gm)
    if not c then return false end
    local keep = H.offer
    writeOrder(c.HasteOrder, o)
    local ok = guarded(function() gm:AcceptHasteOrder(c.HasteOrder) end)
    if keep and keep.id ~= o.id and not H.accepted[keep.id] then writeOrder(c.HasteOrder, keep) else clearComp(gm) end
    return ok
end
local function removeAccepted(gm, id, success)
    local e = findOrder(gm, id)
    if not e then return false end
    return guarded(function() gm:RemoveHasteOrder(e, success and true or false) end)
end
-- the game added the same order twice (both players accepted at the same moment on one machine): RemoveItem drops
-- every equal copy, so take them all out and put one back
local function dedupe(gm, id)
    if countId(gm, id) < 2 then return end
    local e = findOrder(gm, id)
    local o = readOrder(e)
    removeAccepted(gm, id, false)
    addAccepted(gm, o)
    H.n.dedup = H.n.dedup + 1
    log("haste: order #%d was in HasteOrders twice, now %d", id, countId(gm, id))
end
local function showOffer(gm, o, ring)
    local c = hasteComp(gm)
    if not c then return end
    writeOrder(c.HasteOrder, o)
    if ring then
        pcall(function() c["Notification?"] = true end)
        local okR, errR = pcall(function() gm.PhoneUI:SendCall(FText("Special order from " .. (o.name or "")), c) end)
        if not okR then log("haste: SendCall failed: %s", tostring(errR)) end
    end
    phoneSnap = readPhone(gm)
end

-- host: a new request was made (clock or dev) -> every phone rings with the same order
Act.define("haste.offer", {
    validate = function(a) return a.o and (a.o.id or 0) ~= 0, "no order" end,
    apply = function(a)
        H.offer = a.o
        H.n.offers = H.n.offers + 1
        log("haste: host offer #%d '%s' %sx%s pay x%s", a.o.id, a.o.name, tostring(a.o.d.n), tostring(a.o.d.a), tostring(a.o.mult))
        return nil
    end,
    broadcast = function(a)
        local gm = Core.gameManager()
        if not gm then return end
        H.offer = a.o
        H.n.offers = H.n.offers + 1
        showOffer(gm, a.o, true)
        log("haste: joiner shows host's offer #%d '%s' (%s x%s)", a.o.id, a.o.name, tostring(a.o.d.n), tostring(a.o.d.a))
    end,
})
-- either player accepts. Host: validate the order is still the open request -> AcceptHasteOrder once -> mirror.
Act.define("haste.accept", {
    quiet = true,
    validate = function(a, from)
        if (a.id or 0) == 0 then return false, "no order" end
        if H.accepted[a.id] then return false, "already" end
        if isSelf(from) and a.pre then return true end -- the host's own phone: the game already accepted it
        if not H.offer or H.offer.id ~= a.id then return false, "gone" end
        return true
    end,
    apply = function(a, from)
        local gm = Core.gameManager()
        local o = (H.offer and H.offer.id == a.id) and H.offer or nil
        if not (isSelf(from) and a.pre) then
            local c = hasteComp(gm)
            if o and c then writeOrder(c.HasteOrder, o) end
            guarded(function() gm:AcceptHasteOrder(c.HasteOrder) end)
        end
        local e = findOrder(gm, a.id)
        if e then o = readOrder(e) end
        dedupe(gm, a.id)
        H.accepted[a.id] = { by = from, at = now() }
        H.n.accepts = H.n.accepts + 1
        if H.offer and H.offer.id == a.id then H.offer = nil; clearComp(gm) end
        closeHasteUI(gm) -- also the host's own ringing call (seen still up after a host accept in the 04:06 test)
        if not isSelf(from) then MP.event("%s accepted the special order from %s", peerName(from), o and o.name or "?") end
        log("haste: order #%d ACCEPTED by %s (host HasteOrders=%d, money %s)", a.id, peerName(from), countId(gm, a.id), tostring(gm.Money))
        return { o = o }
    end,
    broadcast = function(a, r, by)
        local gm = Core.gameManager()
        if not gm then return end
        if H.offer and H.offer.id == a.id then H.offer = nil end
        H.accepted[a.id] = { by = by, at = now() }
        if r and r.o and not findOrder(gm, a.id) then addAccepted(gm, r.o) end
        dedupe(gm, a.id)
        local c = hasteComp(gm)
        local cid; pcall(function() cid = c.HasteOrder[HO_ID] end)
        if cid == a.id then clearComp(gm) end
        closeHasteUI(gm)
        if not H.mine[a.id] then MP.event("%s accepted the special order from %s", peerName(by), r and r.o and r.o.name or "?") end
        log("haste: joiner mirrors accept #%d by %s (HasteOrders=%d)", a.id, peerName(by), countId(gm, a.id))
    end,
    rollback = function(a, why)
        local gm = Core.gameManager()
        if not gm then return end
        if why == "already" then dedupe(gm, a.id); log("haste: #%d was already accepted (kept once)", a.id); return end
        removeAccepted(gm, a.id, false)
        MP.event("That special order is no longer available")
        log("haste: my accept of #%d rolled back (%s)", a.id, tostring(why))
    end,
})
Act.define("haste.decline", {
    quiet = true,
    validate = function(a)
        if H.accepted[a.id] then return false, "already accepted" end
        if not H.offer or H.offer.id ~= a.id then return false, "gone" end
        return true
    end,
    apply = function(a, from)
        local gm = Core.gameManager()
        H.offer = nil
        H.n.declines = H.n.declines + 1
        clearComp(gm)
        if not isSelf(from) then closeHasteUI(gm); MP.event("%s declined a special order", peerName(from)) end
        log("haste: order #%d declined by %s", a.id, peerName(from))
    end,
    broadcast = function(a, _, by)
        local gm = Core.gameManager()
        if H.offer and H.offer.id == a.id then H.offer = nil end
        closeHasteUI(gm)
        clearComp(gm)
    end,
})
-- host: an order was delivered (customer paid, success) or dropped -> gone from every phone
Act.define("haste.removed", {
    apply = function(a) H.accepted[a.id] = nil; H.n.removed = H.n.removed + 1; log("haste: order #%d removed on the host (%s)", a.id, a.ok and "delivered" or "failed") end,
    broadcast = function(a)
        local gm = Core.gameManager()
        H.accepted[a.id] = nil
        if removeAccepted(gm, a.id, a.ok) then log("haste: joiner removed order #%d (host: %s)", a.id, a.ok and "delivered" or "failed") end
    end,
})
-- host -> joiners: the full truth (open request + every accepted order), on change, on join and every 10 s
Act.define("haste.sync", {
    apply = function()
        local gm = Core.gameManager()
        local acc = {}
        each(gm.HasteOrders, function(_, h) acc[#acc + 1] = readOrder(h) end)
        return { p = H.offer, acc = acc }
    end,
    broadcast = function(_, r)
        local gm = Core.gameManager()
        if not (gm and r) then return end
        local want = {}
        for _, o in ipairs(r.acc or {}) do
            want[o.id] = true
            H.accepted[o.id] = H.accepted[o.id] or { by = "?", at = now() }
            if not findOrder(gm, o.id) then addAccepted(gm, o); log("haste: sync added order #%d", o.id) end
            dedupe(gm, o.id)
        end
        for _, id in ipairs(orderIds(gm)) do
            if not want[id] and not pendingAction("haste.accept", function(x) return x.id == id end) then
                removeAccepted(gm, id, false); log("haste: sync removed order #%d (not on the host)", id)
            end
        end
        local p = r.p
        if p and (not H.offer or H.offer.id ~= p.id) then H.offer = p; showOffer(gm, p, true)
        elseif not p and H.offer then H.offer = nil; clearComp(gm) end
    end,
})
local function hostOffer()
    local gm = Core.gameManager()
    local c = gm and hasteComp(gm)
    if not c then return end
    local o = readOrder(c.HasteOrder)
    if (o.id or 0) == 0 or (H.offer and H.offer.id == o.id) then return end
    Act.run("haste.offer", { o = o })
end
local function hasteSig(gm)
    local ids = orderIds(gm)
    table.sort(ids)
    return table.concat(ids, ",") .. "|" .. tostring(H.offer and H.offer.id)
end
local function hostHasteTick()
    local gm = Core.gameManager()
    if not gm or not next(MP.peers or {}) then return end
    local sig = hasteSig(gm)
    if sig ~= H.sig or now() - H.syncAt > 10 then H.sig, H.syncAt = sig, now(); Act.run("haste.sync", {}) end
end
-- hooks (both roles). Calls made by hostonly itself (G.on) are ignored.
local function onAcceptHook(order)
    if G.on or not (isHost() or isJoiner()) then return end
    local gm = Core.gameManager()
    local id = 0; pcall(function() id = order[HO_ID] or 0 end)
    if id == 0 then
        -- the app was opened on a request that is gone (taken by the other player): drop the empty entry it added
        local e = findOrder(gm, 0)
        if e then guarded(function() gm:RemoveHasteOrder(e, false) end); log("haste: empty order accepted from a stale app, removed") end
        return
    end
    if isJoiner() then H.mine[id] = true end
    Act.run("haste.accept", { id = id, pre = true })
end
local function onDeclineHook(w)
    if G.on or not (isHost() or isJoiner()) then return end
    local id = 0; pcall(function() id = w.Order[HO_ID] or 0 end)
    if id ~= 0 and H.offer and H.offer.id == id then Act.run("haste.decline", { id = id }) end
end
local function onRemoveHook(order, success)
    if G.on or not isHost() then return end
    local id = 0; pcall(function() id = order[HO_ID] or 0 end)
    if id ~= 0 then Act.run("haste.removed", { id = id, ok = success and true or false }) end
end

----------------------------------------------------------------- co-managed phone: dealers (hire / fire / bail)
-- GameManager.OnHireDealer(DealerStruct) = Dealers.Add (no money; the price is paid by the UI/NPC that calls it, which
-- the money gate forwards once). OnFireDealer?/OnBailDealer find the dealer with CompareDealers and remove it / set its
-- state. The host's Dealers list is mirrored to joiners (ho_lists, in place, same count + order). So a joiner's
-- hire/fire/bail runs on the HOST (actions below); the joiner's own local edit is the prediction, and with the host
-- doing the same edit both lists keep the same count and order. Rejected (dealer already hired / gone): rolled back.
local function readDealer(d)
    local x = {}
    pcall(function() local ci = d[D_CI]; x.num = ci[CI_NUM]; x.name = str(ci[CI_NAME]) end)
    pcall(function() x.skill, x.cut, x.seed, x.state = d[D_SKILL], d[D_CUT], d[D_SEED], d[D_STATE] end)
    pcall(function() x.loc = str(d[D_LOC]) end)
    return x
end
local function findDealer(gm, num, name)
    local arr = gm.Dealers
    for i = 1, arrNum(arr) do
        local d; pcall(function() d = arr[i] end)
        local ok, same = pcall(function() local ci = d[D_CI]; return ci[CI_NUM] == num and str(ci[CI_NAME]) == name end)
        if ok and same then return d, i end
    end
    return nil
end
local function dealerTable(x, withHire)
    local t = {
        [D_SKILL] = x.skill or 0, [D_CUT] = x.cut or 0,
        [D_CI] = { [CI_NUM] = x.num or 0, [CI_NAME] = x.name or "" }, -- no array members: an empty Lua array inside a struct param crashed UE4SS (08:52 test)
        [D_STATS] = { [ST_DEALS] = 0, [ST_VALUE] = 0, [ST_ARR] = 0 },
        [D_SEED] = x.seed or 0, [D_STATE] = x.state or 0, [D_LOC] = FText(x.loc or ""),
    }
    if withHire then t[D_STATS][ST_HIRE] = { Ticks = 0 } end
    return t
end
-- A DealerStruct built from a Lua table leaves its arrays (Orders, contact Messages) uninitialised: the host crashed
-- reading the new dealer's Orders right after such a hire (09:25 test). So the host's first dealer is used as a
-- template: its fields are swapped for the new dealer's, OnHireDealer copies it into the list, the template gets its
-- own fields back, and the new dealer's copied arrays are emptied.
local function writeDealerFields(d, x)
    pcall(function() local ci = d[D_CI]; ci[CI_NUM] = x.num or 0; ci[CI_NAME] = x.name or "" end)
    pcall(function() d[D_SKILL] = x.skill or 0 end)
    pcall(function() d[D_CUT] = x.cut or 0 end)
    pcall(function() d[D_SEED] = x.seed or 0 end)
    pcall(function() d[D_STATE] = x.state or 0 end)
    pcall(function() d[D_LOC] = FText(x.loc or "") end)
end
local function hireFromTemplate(gm, x, unguarded)
    local t; pcall(function() if arrNum(gm.Dealers) > 0 then t = gm.Dealers[1] end end)
    if not t then return false end
    local keep = readDealer(t)
    writeDealerFields(t, x)
    if unguarded then pcall(function() gm:OnHireDealer(t, {}) end) else guarded(function() gm:OnHireDealer(t, {}) end) end
    local t2; pcall(function() t2 = gm.Dealers[1] end)
    if t2 then writeDealerFields(t2, keep) end
    local d = findDealer(gm, x.num, x.name)
    if d then
        pcall(function() d[D_ORDERS]:Empty() end)
        pcall(function() d[D_CI][CI_MSGS]:Empty() end)
        pcall(function() local st = d[D_STATS]; st[ST_DEALS] = 0; st[ST_VALUE] = 0; st[ST_ARR] = 0 end)
    end
    return d ~= nil
end
local function listsNow() hostLists.dirty = true; pcall(hostListsTick, true) end
Act.define("dealer.hire", {
    validate = function(a)
        local gm = Core.gameManager()
        if not a.d or not a.d.name then return false, "no dealer" end
        if (a.cost or 0) > 0 and (gm.Money or 0) < a.cost then return false, "not enough money" end
        if findDealer(gm, a.d.num, a.d.name) then return false, "already hired" end
        if arrNum(gm.Dealers) == 0 then return false, "the host has no dealer to copy yet" end
        return true
    end,
    apply = function(a, from)
        local gm = Core.gameManager()
        hireFromTemplate(gm, a.d)
        local got = findDealer(gm, a.d.num, a.d.name) ~= nil
        if got and (a.cost or 0) > 0 then
            local before = gm.Money
            guarded(function() gm:InterfaceSpendMoney(FText("Hired dealer " .. a.d.name), a.cost, {}) end)
            log("dealers: hire of %s charged once on the host: $%d (money %d -> %d)", a.d.name, a.cost, before, gm.Money)
        end
        log("dealers: %s hired %s on the host -> %s (dealers=%d)", peerName(from), a.d.name, tostring(got), arrNum(gm.Dealers))
        if got then MP.event("%s hired dealer %s", peerName(from), a.d.name) end
        listsNow()
        return { ok = got }
    end,
    rollback = function(a, why)
        local gm = Core.gameManager()
        local d = findDealer(gm, a.d.num, a.d.name)
        if d and why ~= "already hired" then guarded(function() gm["OnFireDealer?"](gm, d, {}) end) end
        log("dealers: my hire of %s rolled back (%s)", tostring(a.d.name), tostring(why))
    end,
})
local function dealerEdit(kind, fn, verb)
    Act.define(kind, {
        validate = function(a)
            if not findDealer(Core.gameManager(), a.num, a.name) then return false, "no such dealer" end
            return true
        end,
        apply = function(a, from)
            local gm = Core.gameManager()
            local d = findDealer(gm, a.num, a.name)
            guarded(function() gm[fn](gm, d, {}) end)
            if (a.cost or 0) > 0 then
                local before = gm.Money
                guarded(function() gm:InterfaceSpendMoney(FText("Dealer " .. verb .. ": " .. a.name), a.cost, {}) end)
                log("dealers: %s of %s charged once on the host: $%d (money %d -> %d)", verb, a.name, a.cost, before, gm.Money)
            end
            log("dealers: %s %s %s on the host (dealers=%d)", peerName(from), verb, a.name, arrNum(gm.Dealers))
            MP.event("%s %s dealer %s", peerName(from), verb, a.name)
            listsNow()
        end,
        rollback = function(a, why) log("dealers: my %s of %s rejected (%s); the host's list wins", verb, tostring(a.name), tostring(why)) end,
    })
end
dealerEdit("dealer.fire", "OnFireDealer?", "fired")
dealerEdit("dealer.bail", "OnBailDealer", "bailed out")
local function onDealerHook(kind, dealer)
    if G.on or not isJoiner() then return end -- the host's own edits reach joiners through the list mirror
    local x = readDealer(dealer)
    if not x.name then return end
    local t0 = now()
    -- the dialogue/UI pays just before or just after this hook: wait 0.2 s, then take those spends with the action
    ExecuteWithDelay(200, function()
        local cost, what = 0, ""
        if kind ~= "dealer.fire" and HO.claimSpends then cost, what = HO.claimSpends(t0 - 0.5, now() + 0.01) end
        if cost > 0 then log("dealers: %s of %s costs $%d (%s): charged on the host when it happens", kind, x.name, cost, what) end
        if kind == "dealer.hire" then Act.run(kind, { d = x, pre = true, cost = cost, what = what })
        else Act.run(kind, { num = x.num, name = x.name, pre = true, cost = cost, what = what }) end
    end)
end

----------------------------------------------------------------- shared single-user stations: MP.lock
-- MP.lock.claim(name, onDenied) / release(name) / isHeld(name) -> holder id or nil / heldByOther(name). The host owns
-- the table (action kinds lock.claim / lock.release); a holder refreshes its claim every 5 s while it uses the
-- station, and the host frees a lock whose holder left the session or sent nothing for 30 s.
local LOCK_IDLE = 30
local Lock = { held = {}, state = {}, mine = {}, denied = {} }
HO.lock = Lock
Act.define("lock.claim", {
    validate = function(a, from)
        local l = Lock.held[a.name]
        if not l or l.by == from then return true end
        if not isSelf(l.by) and not (MP.peers and MP.peers[l.by]) then return true end -- holder left
        if now() - l.at > LOCK_IDLE then return true end
        return false, "busy:" .. peerName(l.by)
    end,
    apply = function(a, from)
        local l = Lock.held[a.name]
        if not l or l.by ~= from then log("lock: %s taken by %s", a.name, peerName(from)) end
        Lock.held[a.name] = { by = from, at = now() }
        Lock.state[a.name] = from
        if isSelf(from) then Lock.mine[a.name] = true else Lock.mine[a.name] = false end
        return { by = from }
    end,
    confirm = function(a) Lock.mine[a.name] = true end,
    rollback = function(a, why)
        Lock.mine[a.name] = false
        local cb = Lock.denied[a.name]
        if cb then pcall(cb, why) end
    end,
    broadcast = function(a, r) Lock.state[a.name] = r and r.by end,
    timeoutMs = 4000,
    quiet = true,
})
Act.define("lock.release", {
    validate = function(a, from)
        local l = Lock.held[a.name]
        return l ~= nil and (l.by == from or a.force == true), "not holder"
    end,
    apply = function(a, from)
        Lock.held[a.name] = nil
        Lock.state[a.name] = nil
        Lock.mine[a.name] = false
        log("lock: %s released (%s)", a.name, a.force and ("expired/left, was " .. tostring(a.was)) or peerName(from))
    end,
    broadcast = function(a) Lock.state[a.name] = nil end,
    quiet = true,
})
function Lock.claim(name, onDenied)
    Lock.denied[name] = onDenied
    if not (isHost() or isJoiner()) then Lock.mine[name] = true; return true end
    if isJoiner() then Lock.mine[name] = true end -- predicted; rollback clears it
    return Act.run("lock.claim", { name = name })
end
function Lock.release(name)
    local was = Lock.mine[name]
    Lock.mine[name] = false
    if was and (isHost() or isJoiner()) then Act.run("lock.release", { name = name }) end
end
function Lock.isHeld(name) return Lock.state[name] end
function Lock.heldByOther(name) return Lock.state[name] ~= nil and not Lock.mine[name] end
local function hostLockTick()
    for name, l in pairs(Lock.held) do
        local gone = not isSelf(l.by) and not (MP.peers and MP.peers[l.by])
        if gone or now() - l.at > LOCK_IDLE then
            Act.run("lock.release", { name = name, force = true, was = peerName(l.by) })
        end
    end
end

----------------------------------------------------------------- the dealer board (one player at a time)
-- BP_DealingTable_C.Interact on its board: DrugController.OnSetNewViewTarget(the table) + the board widget's
-- OpenDealerBoard; leaving = DrugController.OnExitViewTarget (kdis.py on BP_DealingTable / DrugController). So "the
-- board is open" = the player controller's view target is a BP_DealingTable_C (polled 5x a second).
local BOARD = "dealerboard"
local Board = { open = false, beat = 0, toast = nil, n = { claims = 0, denied = 0 } }
HO.board = Board
local function boardOpen()
    local open = false
    pcall(function()
        local vt = Core.playerController():GetViewTarget()
        open = valid(vt) and vt:GetClass():GetFName():ToString() == "BP_DealingTable_C"
    end)
    return open
end
local function hideBoardToast()
    if Board.toast then pcall(Board.toast.close); Board.toast = nil end
end
local function denyBoard(why)
    Board.n.denied = Board.n.denied + 1
    pcall(function() Core.playerController():OnExitViewTarget() end)
    Board.open = false
    hideBoardToast()
    local okU, UIm = pcall(require, "DLT.ui")
    if okU and UIm.toast then Board.toast = UIm.toast("x", "Dealer board is currently occupied", 2.5) end
    log("board: occupied (%s), closed here", tostring(why))
end
local function boardTick()
    if not (isHost() or isJoiner()) or MP.loading then return end
    if Board.toast and (not Board.toast.valid() or not Lock.heldByOther(BOARD)) then hideBoardToast() end
    local open = boardOpen()
    if open and not Board.open then
        if Lock.heldByOther(BOARD) then denyBoard("held by " .. peerName(Lock.state[BOARD])); return end
        Board.open, Board.beat = true, now()
        Board.n.claims = Board.n.claims + 1
        Lock.claim(BOARD, function(why) if boardOpen() then denyBoard(why) end end)
    elseif open and Board.open then
        if Lock.heldByOther(BOARD) and not Lock.mine[BOARD] then denyBoard("taken over"); return end
        if now() - Board.beat > 5 then Board.beat = now(); Lock.claim(BOARD, function(why) if boardOpen() then denyBoard(why) end end) end
    elseif not open and Board.open then
        Board.open = false
        Lock.release(BOARD)
    end
end

----------------------------------------------------------------- phone hooks + dev commands
local function ensurePhoneHooks()
    local function h(path, fn)
        if hooked[path] then return end
        local cls = path:match("^(.-):")
        if not StaticFindObject(cls) then
            if not H.loadTried then H.loadTried = {} end
            if not H.loadTried[cls] then H.loadTried[cls] = true; pcall(LoadAsset, cls:match("^(.-)%.") or cls) end
            if not StaticFindObject(cls) then return end
        end
        hook(path, fn)
    end
    h(GM_CLASS .. ":AcceptHasteOrder", function(_, order) local o; pcall(function() o = order:get() end); onAcceptHook(o) end)
    h(GM_CLASS .. ":RemoveHasteOrder", function(_, order, ok)
        local o, s; pcall(function() o = order:get() end); pcall(function() s = ok:get() end)
        onRemoveHook(o, s)
    end)
    h(APP_HASTE .. ":BndEvt__UI_App_HasteOrder_Button_Decline_K2Node_ComponentBoundEvent_0_OnButtonClickedEvent__DelegateSignature",
        function(self) local w; pcall(function() w = self:get() end); onDeclineHook(w) end)
    h(GM_CLASS .. ":OnHireDealer", function(_, d) local x; pcall(function() x = d:get() end); onDealerHook("dealer.hire", x) end)
    h(GM_CLASS .. ":OnFireDealer?", function(_, d) local x; pcall(function() x = d:get() end); onDealerHook("dealer.fire", x) end)
    h(GM_CLASS .. ":OnBailDealer", function(_, d) local x; pcall(function() x = d:get() end); onDealerHook("dealer.bail", x) end)
end

-- a drug struct from the world for an empty DrugLog (test saves): drug items, tables, shelves, passive storage
local function anyDrug(gm)
    local function ok(d) local id = ""; pcall(function() id = str(d[DR_ID]) end); return id ~= "" end
    for _, cls in ipairs({ "BP_DraggingDrug_Base_C", "Item_SmugglingBox_C" }) do
        for _, a in ipairs(FindAllOf(cls) or {}) do
            local d; pcall(function() d = cls == "Item_SmugglingBox_C" and a.Contents or a.DrugInfo end)
            if d and ok(d) then return d, cls end
        end
    end
    for _, a in ipairs(FindAllOf("BP_ChoppingTable_base_C") or {}) do
        local found; pcall(function() Core.forEach(a.TableInventory, function(_, e) if not found and ok(e:get()) then found = e:get() end end) end)
        if found then return found, "chopping table" end
    end
    local found
    each(gm.PassiveDrugs, function(_, p)
        if found then return end
        each(p[PD_STORED], function(_, d) if not found and ok(d) then found = d end end)
        each(p[PD_HOURLY], function(_, d) if not found and ok(d) then found = d end end)
    end)
    if found then return found, "passive storage" end
    for _, a in ipairs(FindAllOf("NPC_Customer_Base_C") or {}) do
        local d; pcall(function() d = a.Request end)
        if d and ok(d) then return d, "customer request" end
    end
    return nil
end
local function hasteStat(tag)
    local gm = Core.gameManager()
    if not gm then return end
    local c = hasteComp(gm)
    local comp = c and readOrder(c.HasteOrder) or {}
    local acc = {}
    each(gm.HasteOrders, function(_, h) acc[#acc + 1] = string.format("#%d'%s'", h[HO_ID] or 0, str(h[HO_NAME])) end)
    local nl = arrNum(gm.DrugLog)
    local ui = 0
    for _, w in ipairs(FindAllOf("UI_App_HasteOrder_C") or {}) do pcall(function() if w:IsInViewport() or w:GetParent() then ui = ui + 1 end end) end
    log("HASTE %s role=%s money=%s drugLog=%d comp=#%s'%s' offer=#%s accepted{%s} apps=%d n{offers=%d accepts=%d declines=%d removed=%d dedup=%d} act{run=%d ok=%d no=%d mirror=%d}",
        tag or "", tostring(MP and MP.role), tostring(gm.Money), nl, tostring(comp.id), tostring(comp.name), tostring(H.offer and H.offer.id),
        table.concat(acc, " "), ui, H.n.offers, H.n.accepts, H.n.declines, H.n.removed, H.n.dedup, Act.n.run, Act.n.ok, Act.n.no, Act.n.mirror)
    log("BOARD %s open=%s lock=%s mine=%s heldByOther=%s claims=%d denied=%d toast=%s dealers=%d", tag or "", tostring(boardOpen()),
        tostring(Lock.state[BOARD]), tostring(Lock.mine[BOARD]), tostring(Lock.heldByOther(BOARD)), Board.n.claims, Board.n.denied,
        tostring(Board.toast ~= nil), arrNum(gm.Dealers))
end
HO.hasteStat = hasteStat
local function devPhone(p)
    local gm = Core.gameManager()
    local c = p[1]
    if c == "hasteprep" then
        -- dlt_ho hasteprep : CreateHasteOrderRequest needs DrugLog entries (kdis: Array_Length(DrugLog) > 0 ->
        -- Get Random Valid Drug). An empty test save gets one drug logged through the game's own AddDrugToLog.
        local n = arrNum(gm.DrugLog)
        if n == 0 then
            local d, src = anyDrug(gm)
            if d then
                local okA, err = pcall(function() gm:AddDrugToLog(d) end)
                log("dev: DrugLog empty, logged a drug from %s -> %s %s, DrugLog=%d", tostring(src), tostring(okA), tostring(err), arrNum(gm.DrugLog))
            else log("dev: DrugLog empty and no drug found in the world") end
        else log("dev: DrugLog has %d drugs", n) end
    elseif c == "haste" then
        -- dlt_ho haste : the game's own request (host: rings every phone through haste.offer)
        local okC, err = pcall(function() gm:CreateHasteOrderRequest() end)
        local o = readOrder(hasteComp(gm).HasteOrder)
        log("dev: CreateHasteOrderRequest -> %s %s, request #%s '%s'", tostring(okC), tostring(err), tostring(o.id), tostring(o.name))
        if isHost() then hostOffer() end
    elseif c == "hasteopen" then
        -- dlt_ho hasteopen : open the phone on the haste app (what answering the call does)
        pcall(function() gm.PhoneUI:OpenPhone() end)
        local okO, err = pcall(function() hasteComp(gm):OpenAppWidget() end)
        log("dev: haste app opened -> %s %s", tostring(okO), tostring(err))
    elseif c == "hasteclose" then
        closeHasteUI(gm)
        pcall(function() gm.PhoneUI:ClosePhone() end)
    elseif c == "hasteaccept" then
        -- dlt_ho hasteaccept : what the app's Accept button does: Manager.AcceptHasteOrder(Order) + close the app
        local okA, err = pcall(function() gm:AcceptHasteOrder(hasteComp(gm).HasteOrder) end)
        for _, w in ipairs(FindAllOf("UI_App_HasteOrder_C") or {}) do pcall(function() w:RemoveFromParent() end) end
        log("dev: AcceptHasteOrder(pending) -> %s %s", tostring(okA), tostring(err))
    elseif c == "hastestat" then hasteStat(p[2])
    elseif c == "board" then
        -- dlt_ho board open|close : look at a dealing table's board (spawns one 3 m ahead if the level has none)
        local pc = Core.playerController()
        if p[2] == "close" then pcall(function() pc:OnExitViewTarget() end); log("dev: board closed"); return end
        local t = FindFirstOf("BP_DealingTable_C")
        if not valid(t) then
            local path = "/Game/BP/Drugs/BP_DealingTable.BP_DealingTable_C"
            local cls = StaticFindObject(path)
            if not valid(cls) then pcall(LoadAsset, "/Game/BP/Drugs/BP_DealingTable"); cls = StaticFindObject(path) end
            local l, yaw = gm:K2_GetActorLocation(), 0
            pcall(function() yaw = pc:GetControlRotation().Yaw end)
            local yr = math.rad(yaw)
            local xf = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = l.X + math.cos(yr) * 300, Y = l.Y + math.sin(yr) * 300, Z = l.Z - 80 },
                Scale3D = { X = 1, Y = 1, Z = 1 } }
            local gps = Core.gameplayStatics()
            pcall(function() t = gps:BeginDeferredActorSpawnFromClass(gm, cls, xf, 1, nil, 0); gps:FinishSpawningActor(t, xf, 0) end)
            log("dev: spawned a dealing table -> %s", tostring(valid(t)))
        end
        if valid(t) then
            local okV, err = pcall(function() pc:OnSetNewViewTarget(t, 0.3, gm, true, true) end)
            log("dev: board view -> %s %s", tostring(okV), tostring(err))
        end
    end
end
HO.onHasteCreated = hostOffer
HO.hasteGuard = function() return G.on end
HO.reshowOffer = function(gm)
    local c = hasteComp(gm)
    if not c then return end
    if H.offer and not H.accepted[H.offer.id] then writeOrder(c.HasteOrder, H.offer) else clearComp(gm) end
    phoneSnap = readPhone(gm)
end
HO.devPhone = devPhone
local function coTick()
    ensurePhoneHooks()
    if HO.round2Tick then local ok2, err2 = pcall(HO.round2Tick); if not ok2 then log("round2 tick error: %s", tostring(err2)) end end
    if isHost() then
        local ok, err = pcall(hostHasteTick)
        if not ok then log("haste sync error: %s", tostring(err)) end
        pcall(hostLockTick)
    end
    if not realAction() then pcall(actTick) end
end
local function coReset()
    H.offer, H.accepted, H.mine, H.sig, H.syncAt = nil, {}, {}, nil, 0
    Lock.held, Lock.state, Lock.mine = {}, {}, {}
    Board.open = false
    hideBoardToast()
    Act.pending = {}
end

----------------------------------------------------------------- round 2: delivery, distributors, workers, texts, bills
-- Special-order DELIVERY by a joiner. The order's customer exists on the host only (the joiner sees a stand-in, which
-- carries the order id). Two steps so the joiner never loses product for nothing:
--   haste.deliver (joiner -> host): validate the order is accepted, open and not being delivered -> reserve it for the
--     joiner (20 s). Commit on the joiner: the game's own OnRemoveDrugsFromHotbar(order drug) takes the product out of
--     the joiner's hotbar (MakeDeal does the same). Taken -> haste.delivered; not taken -> haste.release ("no product").
--   haste.delivered (joiner -> host): validate the reservation is this joiner's -> pay ONCE on the host (the customer's
--     own PayAmount, fallback amount*value*multiplier), RemoveHasteOrder(order, success), the customer leaves; mirror:
--     the order disappears on every phone.
local DELIVER_HOLD = 20
H.delivering, H.paid = {}, {}
local function orderPay(gm, id)
    local pay
    for _, cu in ipairs(FindAllOf("NPC_Customer_HasteOrder_C") or {}) do
        local cid; pcall(function() cid = cu.HasteOrder[HO_ID] end)
        if cid == id then pcall(function() pay = cu:PayAmount() end); return pay, cu end
    end
    local e = findOrder(gm, id)
    if e then
        pcall(function() local od = e[HO_ORDER]; pay = math.floor((od[DR_AMT] or 0) * (od[DR_VAL] or 0) * (e[HO_MULT] or 1) + 0.5) end)
    end
    return pay, nil
end
Act.define("haste.deliver", {
    validate = function(a, from)
        local gm = Core.gameManager()
        if not findOrder(gm, a.id) then return false, "order gone" end
        if H.paid[a.id] then return false, "already delivered" end
        local d = H.delivering[a.id]
        if d and d.by ~= from and now() - d.at < DELIVER_HOLD then return false, "being delivered by " .. peerName(d.by) end
        return true
    end,
    apply = function(a, from)
        H.delivering[a.id] = { by = from, at = now() }
        local pay = orderPay(Core.gameManager(), a.id)
        log("haste: order #%d reserved for delivery by %s (pay %s)", a.id, peerName(from), tostring(pay))
        return { pay = pay }
    end,
    confirm = function(a, r)
        local gm = Core.gameManager()
        local e = findOrder(gm, a.id)
        local before = MP.hotbarCount and MP.hotbarCount(gm) or -1
        local took = false
        if a.force then took = true
        elseif e then
            pcall(function() gm:OnRemoveDrugsFromHotbar(e[HO_ORDER], {}) end)
            local after = MP.hotbarCount and MP.hotbarCount(gm) or -1
            took = after < before
        end
        log("haste: delivering #%d: product %s (hotbar %d -> %s)", a.id, took and "handed over" or "NOT in my hotbar", before,
            tostring(MP.hotbarCount and MP.hotbarCount(gm)))
        if took then Act.run("haste.delivered", { id = a.id, pay = r and r.pay })
        else
            Act.run("haste.release", { id = a.id })
            local okU, UIm = pcall(require, "DLT.ui")
            if okU and UIm.toast then UIm.toast("x", "You don't have the product for this order", 2.5) end
        end
    end,
    rollback = function(a, why)
        log("haste: delivery of #%d refused: %s", a.id, tostring(why))
        local okU, UIm = pcall(require, "DLT.ui")
        if okU and UIm.toast then UIm.toast("x", "Can't deliver: " .. tostring(why), 2.5) end
    end,
    quiet = true,
})
Act.define("haste.release", {
    validate = function(a, from) local d = H.delivering[a.id]; return d ~= nil and d.by == from, "not reserved" end,
    apply = function(a) H.delivering[a.id] = nil end,
    quiet = true,
})
Act.define("haste.delivered", {
    validate = function(a, from)
        local d = H.delivering[a.id]
        if H.paid[a.id] then return false, "already delivered" end
        if not d or d.by ~= from then return false, "not reserved" end
        if not findOrder(Core.gameManager(), a.id) then return false, "order gone" end
        return true
    end,
    apply = function(a, from)
        local gm = Core.gameManager()
        local pay, cu = orderPay(gm, a.id)
        pay = pay or a.pay or 0
        local o = readOrder(findOrder(gm, a.id))
        local before = gm.Money
        H.paid[a.id], H.delivering[a.id] = true, nil
        guarded(function() gm:InterfaceAddMoney(FText("Special order: " .. (o.name or "")), pay, true) end)
        guarded(function() gm:RemoveHasteOrder(findOrder(gm, a.id), true) end)
        H.accepted[a.id] = nil
        H.n.removed = H.n.removed + 1
        if cu then
            pcall(function() cu:Escape() end)
            ExecuteWithDelay(15000, function() ExecuteInGameThread(function() pcall(function() if cu:IsValid() then cu:K2_DestroyActor() end end) end) end)
        end
        MP.event("%s delivered %s's special order (+$%d)", peerName(from), o.name or "?", pay)
        log("haste: order #%d DELIVERED by %s, paid once: money %d -> %d", a.id, peerName(from), before, gm.Money)
        return { pay = pay }
    end,
    broadcast = function(a)
        local gm = Core.gameManager()
        H.accepted[a.id] = nil
        removeAccepted(gm, a.id, true)
        log("haste: order #%d delivered, removed here", a.id)
    end,
    quiet = true,
})
-- the joiner presses Interact near a special-order customer's stand-in (stand-in list entries carry the order id)
local function nearestHasteStandIn(maxDist)
    local m = npcJoin.msg
    if not m or m.lvl ~= area() then return nil end
    local pl
    pcall(function() pl = Core.gameManager():K2_GetActorLocation() end)
    if not pl then return nil end
    local best, bd
    for _, e in ipairs(m.n or {}) do
        if e[2] == "Customer" and e[8] then
            local d = math.sqrt((e[3] - pl.X) ^ 2 + (e[4] - pl.Y) ^ 2)
            if d <= maxDist and (not bd or d < bd) then best, bd = e, d end
        end
    end
    return best, bd
end
local function deliverNearest(force, anyDistance)
    if not isJoiner() then return false end
    local gm = Core.gameManager()
    local e, d = nearestHasteStandIn(anyDistance and 1e9 or 260)
    local id = e and e[8]
    if not id and anyDistance then local ids = orderIds(gm); id = ids[1] end
    if not id then return false end
    log("haste: delivering order #%s to the customer stand-in (%.0f cm)", tostring(id), d or -1)
    Act.run("haste.deliver", { id = id, force = force or nil })
    return true
end
H.lastInteract = 0
local function onInteractKey()
    if not isJoiner() or now() - H.lastInteract < 0.6 then return end
    H.lastInteract = now()
    pcall(deliverNearest, false, false)
end

-- DISTRIBUTORS. GameManager.DistributorStructs is per machine (the joiner's copy came with the save). A joiner's
-- AcceptDistributorOrder (state change only, no money: kdis) and its pickups/take-order (state + money; the money is
-- forwarded once by the gate) are sent to the host as the entry's before/after fields; the host checks its own entry
-- is still in the "before" state (else "already"), runs AcceptDistributorOrder on its own entry for accepts, then
-- writes the joiner's result field by field. The host's entries go back to every joiner (distributor.sync).
local DS_CLS, DS_ORDER = "DistributorClass_2_81C538214A3E9B8BCB7E94AE845E2682", "CurrentOrder_9_DDB839E84B903BC1563D35924665999E"
local DS_PICK, DS_INTRO = "PickupDate_8_BF824F8146CFF9CBDF46B4992AFADE36", "introduced?_11_98DCAB5B4C1F0E29BCB272B410F2D99D"
local DS_REL, DS_STATE = "Relation_14_DD1ABA594477A758556429A650301C97", "State_17_EE9D2FE44AE2E05392B3B0A2EBD409D7"
local DS_CD, DS_LAST = "Cooldown_25_F411F30043E6F32866664BA8B215B735", "LastRequestAmount_28_D323B7A64B348C65FEF5A3A78B0B47D8"
local DS_RAID = "WasRecentlyRaided?_31_E9F40B2E45B7B0047B8F869556646C81"
local Dst = { snap = {}, sig = nil, pend = {}, n = { accepts = 0, states = 0, synced = 0, denied = 0 } }
HO.distr = Dst
local function readDistEntry(s)
    local x = {}
    pcall(function() x.cls = classPath(s[DS_CLS]) end)
    pcall(function() x.st = s[DS_STATE] end)
    pcall(function() x.pk = tks(s[DS_PICK]) end)
    pcall(function() x.cd = tks(s[DS_CD]) end)
    pcall(function() x.rel = f4(s[DS_REL]) end)
    pcall(function() x.lr = s[DS_LAST] end)
    pcall(function() x.intro = s[DS_INTRO] and true or false end)
    pcall(function() x.raid = s[DS_RAID] and true or false end)
    pcall(function() local od = s[DS_ORDER]; x.o = { str(od[DR_NAME]), od[DR_AMT], od[DR_VAL], str(od[DR_ID]), od[DR_TYPE] } end)
    return x
end
local function readDistr(gm)
    local out = {}
    each(gm.DistributorStructs, function(_, s) local x = readDistEntry(s); if x.cls then out[x.cls] = x end end)
    return out
end
local function findDist(gm, cls)
    local arr = gm.DistributorStructs
    for i = 1, arrNum(arr) do
        local s; pcall(function() s = arr[i] end)
        local c; pcall(function() c = classPath(s[DS_CLS]) end)
        if c == cls then return s end
    end
end
local function writeDistEntry(s, x)
    pcall(function() if x.st ~= nil and s[DS_STATE] ~= x.st then s[DS_STATE] = x.st end end)
    pcall(function() if x.pk and x.pk ~= "" and tks(s[DS_PICK]) ~= x.pk then MP.timesync.setDateTime(s, DS_PICK, math.tointeger(tonumber(x.pk))) end end)
    pcall(function() if x.cd and x.cd ~= "" and tks(s[DS_CD]) ~= x.cd then MP.timesync.setDateTime(s, DS_CD, math.tointeger(tonumber(x.cd))) end end)
    pcall(function() if x.rel and f4(s[DS_REL]) ~= x.rel then s[DS_REL] = tonumber(x.rel) end end)
    pcall(function() if x.lr then s[DS_LAST] = x.lr end end)
    pcall(function() if x.intro ~= nil then s[DS_INTRO] = x.intro end end)
    pcall(function() if x.raid ~= nil then s[DS_RAID] = x.raid end end)
    pcall(function()
        if x.o then
            local od = s[DS_ORDER]
            if str(od[DR_NAME]) ~= x.o[1] then od[DR_NAME] = FText(x.o[1] or "") end
            od[DR_AMT] = x.o[2] or 0; od[DR_VAL] = x.o[3] or 0
            if str(od[DR_ID]) ~= x.o[4] then od[DR_ID] = x.o[4] or "" end
            if x.o[5] then od[DR_TYPE] = x.o[5] end
        end
    end)
end
local function distShort(cls) return tostring(cls):match("([%w_]+)_C$") or tostring(cls) end
local function distSpec(kind)
    return {
        validate = function(a)
            local s = findDist(Core.gameManager(), a.cls)
            if not s then return false, "no such distributor" end
            local cur = readDistEntry(s)
            if a.before and cur.st ~= a.before.st then
                if a.after and cur.st == a.after.st then return false, "already" end
                return false, "changed on the host (state " .. tostring(cur.st) .. ")"
            end
            return true
        end,
        apply = function(a, from)
            local gm = Core.gameManager()
            local s = findDist(gm, a.cls)
            if kind == "distributor.accept" then guarded(function() gm:AcceptDistributorOrder(s) end); Dst.n.accepts = Dst.n.accepts + 1
            else Dst.n.states = Dst.n.states + 1 end
            if a.after then writeDistEntry(findDist(gm, a.cls), a.after) end
            local now2 = readDistEntry(findDist(gm, a.cls))
            log("distributors: %s %s %s on the host: state %s -> %s", peerName(from), kind == "distributor.accept" and "accepted an order from" or "changed",
                distShort(a.cls), tostring(a.before and a.before.st), tostring(now2.st))
            if kind == "distributor.accept" then MP.event("%s accepted a %s order", peerName(from), distShort(a.cls)) end
            Dst.sig = nil
            return { e = now2 }
        end,
        broadcast = function(a, r)
            local s = findDist(Core.gameManager(), a.cls)
            if s and r and r.e then writeDistEntry(s, r.e) end
            Dst.snap[a.cls] = r and r.e or Dst.snap[a.cls]
        end,
        rollback = function(a, why)
            Dst.n.denied = Dst.n.denied + 1
            local s = findDist(Core.gameManager(), a.cls)
            if s and a.before and why ~= "already" then writeDistEntry(s, a.before) end
            log("distributors: my change to %s rejected (%s), put back", distShort(a.cls), tostring(why))
        end,
    }
end
Act.define("distributor.accept", distSpec("distributor.accept"))
Act.define("distributor.state", distSpec("distributor.state"))
Act.define("distributor.sync", {
    apply = function() return { l = readDistr(Core.gameManager()) } end,
    broadcast = function(_, r)
        local gm = Core.gameManager()
        if not (gm and r and r.l) then return end
        for cls, x in pairs(r.l) do
            if not Dst.pend[cls] then local s = findDist(gm, cls); if s then writeDistEntry(s, x) end end
        end
        Dst.snap = readDistr(gm)
        Dst.n.synced = Dst.n.synced + 1
    end,
})
-- joiner: after one of its distributor functions returns, compare with the last snapshot and send what changed
local function joinerDistChanged(kind)
    if G.on or not isJoiner() then return end
    ExecuteWithDelay(50, function() ExecuteInGameThread(function()
        local gm = Core.gameManager()
        if not gm then return end
        local cur = readDistr(gm)
        local sent = 0
        for cls, x in pairs(cur) do
            local b = Dst.snap[cls]
            if b and json.encode(b) ~= json.encode(x) then
                Dst.pend[cls] = now()
                Act.run(kind, { cls = cls, before = b, after = x, pre = true })
                sent = sent + 1
            end
        end
        Dst.snap = cur
        if sent == 0 then log("distributors: %s on the joiner changed nothing", kind) end
    end) end)
end
local function hostDistTick(gm)
    local l = readDistr(gm)
    local sig = json.encode(l)
    if sig ~= Dst.sig or now() - (Dst.at or 0) > 15 then Dst.sig, Dst.at = sig, now(); Act.run("distributor.sync", {}) end
end

-- WORKERS. BP_DeliveryPoint.HireWorker(Struct_WorkerHire, class) spawns the hired worker at the property's delivery
-- point (kdis; the hire cost is charged by the hire UI and forwarded once by the gate). A joiner's hire runs on the host
-- (worker.hire); if the host is not at that property its delivery point isn't loaded, so the hire waits in a queue
-- until the host is there. Workers only run on the host; joiners see stand-ins ("Worker") and the work through the
-- normal station/world sync. The joiner's own spawned worker is removed by the NPC gate.
local WH_INFO = "Workerinfo_2_84F5582F4D2781ED795EBDB0F2F640BF"
local WI_NAME, WI_SAL = "Name_2_4BB4797C469F9D8559ABACA5014D9F31", "Salary_5_9B79E0D548073A8A44B4448A850090F9"
local WI_COST, WI_SKILL = "Hirecost_7_E74D9C724FBF56D213A81080E643C6A2", "Skill_10_25029DD040B0855081B2FBAC623CD37C"
local WI_MAX = "Maxtasks_17_2C5F33F34A041D7C478687968E1F9E78"
local Wk = { queue = {}, n = { hired = 0, queued = 0 } }
HO.workers = Wk
local function workerTable(w)
    return { [WH_INFO] = { [WI_NAME] = FText(w.name or "Worker"), [WI_SAL] = w.sal or 0, [WI_COST] = w.cost or 0,
        [WI_SKILL] = w.skill or 0, [WI_MAX] = w.max or 1 } }
end
local function hireOnHost(q)
    local dp
    for _, a in ipairs(FindAllOf("BP_DeliveryPoint_C") or {}) do if valid(a) then dp = a; break end end
    if not dp then return false end
    local cls = StaticFindObject(q.cls)
    if not valid(cls) then pcall(LoadAsset, q.cls:match("^(.-)%.") or q.cls); cls = StaticFindObject(q.cls) end
    if not valid(cls) then log("workers: class %s not found", q.cls); return true end
    -- Struct_WorkerHire holds a TMap (Tasks) that a Lua table would leave uninitialised (see the dealer crash), so a
    -- candidate on the host's hire board is the template: its info is swapped for the hired worker's for the call
    local board, tpl
    for _, b in ipairs(FindAllOf("BP_WorkerHireBoard_C") or {}) do
        pcall(function() if valid(b) and arrNum(b.Workers) > 0 then board, tpl = b, b.Workers[1] end end)
        if tpl then break end
    end
    if not tpl then if not q.warned then q.warned = true; log("workers: no hire board with candidates loaded on the host, %s waits", tostring(q.w.name)) end; return false end
    local info = tpl[WH_INFO]
    local keep = { name = str(info[WI_NAME]), sal = info[WI_SAL], cost = info[WI_COST], skill = info[WI_SKILL], max = info[WI_MAX] }
    local function put(w)
        pcall(function() info[WI_NAME] = FText(w.name or "Worker") end)
        pcall(function() info[WI_SAL] = w.sal or 0 end); pcall(function() info[WI_COST] = w.cost or 0 end)
        pcall(function() info[WI_SKILL] = w.skill or 0 end); pcall(function() info[WI_MAX] = w.max or 1 end)
    end
    put(q.w)
    local ok, err = guarded(function() dp:HireWorker(tpl, cls) end)
    pcall(function() info = board.Workers[1][WH_INFO] end)
    put(keep)
    Wk.n.hired = Wk.n.hired + 1
    log("workers: hired %s (%s) at %s for %s -> %s %s", tostring(q.w.name), distShort(q.cls), area(), peerName(q.by), tostring(ok), tostring(err))
    MP.event("%s hired worker %s", peerName(q.by), tostring(q.w.name))
    return true
end
Act.define("worker.hire", {
    validate = function(a) return a.cls ~= nil and a.w ~= nil, "no worker" end,
    apply = function(a, from)
        local q = { cls = a.cls, w = a.w, lvl = a.lvl, by = from }
        if a.lvl == area() and hireOnHost(q) then return { now = true } end
        Wk.queue[#Wk.queue + 1] = q
        Wk.n.queued = Wk.n.queued + 1
        log("workers: %s's hire of %s queued until the host is at %s", peerName(from), tostring(a.w.name), tostring(a.lvl))
        return { now = false }
    end,
    confirm = function(a, r) if r and not r.now then MP.event("Worker hired: arrives when the host is at that property") end end,
})
local function hostWorkerTick()
    if #Wk.queue == 0 then return end
    local keep = {}
    for _, q in ipairs(Wk.queue) do
        if not (q.lvl == area() and hireOnHost(q)) then keep[#keep + 1] = q end
    end
    Wk.queue = keep
end
local function onHireWorkerHook(worker, cls)
    if G.on or not isJoiner() then return end
    local w = {}
    pcall(function()
        local info = worker[WH_INFO]
        w.name = str(info[WI_NAME]); w.sal = info[WI_SAL]; w.cost = info[WI_COST]; w.skill = info[WI_SKILL]; w.max = info[WI_MAX]
    end)
    local cp = classPath(cls)
    if not cp then return end
    Act.run("worker.hire", { cls = cp, w = w, lvl = area(), pre = true })
end

-- PHONE TEXTS. Host: every text its phone gets (GameManager.SendTextMessage) goes to joiners (phone.text), who add it
-- with the game's own SendTextMessage (ContactInfo as a plain struct value; the Contacts array is never assigned). The
-- joiner's own clock still runs host-only systems that text; a text made in the same frame as a host-only producer is
-- taken back on the joiner (its thread is put back to the last snapshot, field by field).
local Tx = { joinFrame = {}, n = { sent = 0, shown = 0, undone = 0 } }
HO.texts = Tx
Act.define("phone.text", {
    apply = function(a) Tx.n.sent = Tx.n.sent + 1 end,
    broadcast = function(a)
        local gm = Core.gameManager()
        if not gm then return end
        -- an existing contact is passed as the game's own struct; a new one as a table WITHOUT its Messages array
        -- (SendTextMessage with { ..., Messages = {} } crashed both games in the 08:52 test)
        local ci
        pcall(function()
            local cs = gm.PhoneAppComponent_Messages.Contacts
            for i = 1, arrNum(cs) do
                local c = cs[i]
                if c[CI_NUM] == (a.num or 0) and str(c[CI_NAME]) == (a.name or "") then ci = c; break end
            end
        end)
        local ok
        if ci then
            ok = guarded(function() gm:SendTextMessage(ci, FText(a.text or "")) end)
        else
            -- New contact. PhoneAppComponent_Messages.SendMessage (kdis) looks the number up in Contacts and, when it
            -- isn't there, adds the passed ContactInfo with Messages = {this text}. A Lua table as that struct crashed
            -- (08:52 test), so the carrier is a real ContactInfo that is NOT in the phone's list: a dealer's contact,
            -- an Uncle NPC's or a message-list row's. Its number/name are swapped for the call and put back right after.
            local carrier, owner, field = nil, nil, nil
            pcall(function() if arrNum(gm.Dealers) > 0 then owner, field = gm.Dealers[1], D_CI end end)
            if not owner then
                for _, cn in ipairs({ "NPC_Uncle_Nasir_C", "NPC_Uncle_base_C", "App_Messages_Child_C" }) do
                    for _, o in ipairs(FindAllOf(cn) or {}) do if valid(o) then owner, field = o, "ContactInfo"; break end end
                    if owner then break end
                end
            end
            pcall(function() carrier = owner[field] end)
            if not carrier then
                Tx.n.skipped = (Tx.n.skipped or 0) + 1
                log("texts: no ContactInfo to carry new contact %s here, text not shown: %s", tostring(a.name), tostring(a.text))
                return
            end
            local keepNum, keepName = carrier[CI_NUM], str(carrier[CI_NAME])
            pcall(function() carrier[CI_NUM] = a.num or 0; carrier[CI_NAME] = a.name or "" end)
            ok = guarded(function() gm:SendTextMessage(carrier, FText(a.text or "")) end)
            pcall(function() local c2 = owner[field]; c2[CI_NUM] = keepNum; c2[CI_NAME] = keepName end)
            -- the host's earlier messages in that thread too (FText array, written in place)
            pcall(function()
                if a.msgs and #a.msgs > 1 then
                    local cs = gm.PhoneAppComponent_Messages.Contacts
                    for i = 1, arrNum(cs) do
                        local c = cs[i]
                        if c[CI_NUM] == (a.num or 0) and str(c[CI_NAME]) == (a.name or "") then c[CI_MSGS] = msgTexts(a.msgs); break end
                    end
                end
            end)
            Tx.n.created = (Tx.n.created or 0) + 1
            log("texts: new contact %s created here (carrier %s, %d messages)", tostring(a.name), tostring(field), a.msgs and #a.msgs or 1)
        end
        Tx.n.shown = Tx.n.shown + 1
        phoneSnap = readPhone(gm)
        log("texts: host's text from %s shown here (%s): %s", tostring(a.name), tostring(ok), tostring(a.text))
    end,
})
local function onTextHook(ci, msg)
    if G.on then return end
    local num, name, text = 0, "", ""
    pcall(function() num = ci[CI_NUM]; name = str(ci[CI_NAME]) end)
    pcall(function() text = msg:ToString() end)
    if isHost() then
        local msgs = {}
        pcall(function()
            local cs = Core.gameManager().PhoneAppComponent_Messages.Contacts
            for i = 1, arrNum(cs) do
                local c = cs[i]
                if c[CI_NUM] == num and str(c[CI_NAME]) == name then
                    Core.forEach(c[CI_MSGS], function(_, x) msgs[#msgs + 1] = str(x:get()) end)
                    break
                end
            end
        end)
        Act.run("phone.text", { num = num, name = name, text = text, msgs = msgs })
    elseif isJoiner() then Tx.joinFrame[#Tx.joinFrame + 1] = { f = frameNo(), t = now(), num = num, name = name, text = text } end
end
HO.undoJoinerTexts = function(producer)
    if #Tx.joinFrame == 0 then return end
    local f = frameNo()
    local gm = Core.gameManager()
    local keep = {}
    for _, x in ipairs(Tx.joinFrame) do
        if f and x.f == f and gm and phoneSnap then
            pcall(function()
                local m = gm.PhoneAppComponent_Messages
                local before
                for _, c in ipairs(phoneSnap.contacts) do if c.num == x.num and c.name == x.name then before = c end end
                for i = 1, arrNum(m.Contacts) do
                    local c = m.Contacts[i]
                    if c[CI_NUM] == x.num and str(c[CI_NAME]) == x.name then
                        c[CI_MSGS] = before and msgTexts(before.msgs) or {}
                    end
                end
                if not phoneSnap.mNotif then m["Notification?"] = false end
            end)
            Tx.n.undone = Tx.n.undone + 1
            log("texts: joiner's own %s text from %s taken back: %s", tostring(producer), x.name, x.text)
        elseif now() - x.t < 1 then keep[#keep + 1] = x end
    end
    Tx.joinFrame = keep
end

-- BILLS (bill.pay): either player pays a property's bills; the host runs the game's PayBill once (the joiner's spend
-- is dropped by the gate: PayBill is a host-only producer), and every joiner removes that property's bills.
Act.define("bill.pay", {
    validate = function(a, from)
        if isSelf(from) and a.pre then return true end
        if not findBill(Core.gameManager(), a.loc) then return false, "already paid" end
        return true
    end,
    apply = function(a, from)
        local gm = Core.gameManager()
        if not (isSelf(from) and a.pre) then
            local before = gm.Money
            HO.applyingPay = true
            guarded(function() gm:PayBill(findBill(gm, a.loc)) end)
            HO.applyingPay = false
            log("bills: paid %s for %s, money %d -> %d", tostring(a.loc), peerName(from), before, gm.Money)
            MP.event("%s paid the bills for %s", peerName(from), tostring(a.loc):match("([%w_]+)_C$") or "a property")
        else log("bills: host paid %s", tostring(a.loc)) end
        -- PayBill settles ONE bill entry; a property can be listed once per unpaid day (10:5x test: host kept 1 of 2,
        -- the joiner had dropped both). Joiners drop the property's bills only when the host has none left for it.
        return { left = findBill(Core.gameManager(), a.loc) ~= nil }
    end,
    broadcast = function(a, r)
        if r and r.left then return end -- the joiner's own PayBill already settled the same one entry
        onPaid(MP.hostId, { loc = a.loc })
    end,
    rollback = function(a, why) log("bills: my payment of %s refused (%s); nothing charged", tostring(a.loc), tostring(why)) end,
    quiet = true,
})
HO.billPaid = function(loc)
    if not (isHost() or isJoiner()) then return false end
    Act.run("bill.pay", { loc = loc, pre = true })
    return true
end

local function ensureRound2Hooks()
    local function h(path, fn)
        if hooked[path] then return end
        local cls = path:match("^(.-):")
        if not StaticFindObject(cls) then return end
        hook(path, fn)
    end
    local PCC = "/Game/BP/Player/PlayerCharacter.Playercharacter_C"
    h(PCC .. ":InpActEvt_Interact_K2Node_InputActionEvent_6", function() onInteractKey() end)
    h(PCC .. ":InpActEvt_Interact_K2Node_InputActionEvent_5", function() onInteractKey() end)
    h(GM_CLASS .. ":AcceptDistributorOrder", function() joinerDistChanged("distributor.accept") end)
    for _, fn in ipairs({ "PickupDistributorOrder", "PickupOrderBeforeTime", "InstantDistributorOrder", "DistributorTakeOrder" }) do
        h(GM_CLASS .. ":" .. fn, function() joinerDistChanged("distributor.state") end)
    end
    h("/Game/BP/BuildingBP/BP_DeliveryPoint.BP_DeliveryPoint_C:HireWorker", function(_, w, c)
        local ws, cs; pcall(function() ws = w:get() end); pcall(function() cs = c:get() end)
        onHireWorkerHook(ws, cs)
    end)
    h(GM_CLASS .. ":SendTextMessage", function(_, ci, msg)
        local c, m; pcall(function() c = ci:get() end); pcall(function() m = msg:get() end)
        onTextHook(c, m)
    end)
end
local function round2Tick()
    ensureRound2Hooks()
    local gm = Core.gameManager()
    if not gm then return end
    if isHost() then
        if next(MP.peers or {}) then pcall(hostDistTick, gm) end
        pcall(hostWorkerTick)
        for id, d in pairs(H.delivering) do if now() - d.at > DELIVER_HOLD then H.delivering[id] = nil end end
    elseif isJoiner() then
        if not next(Dst.snap) then Dst.snap = readDistr(gm) end
        for cls, t in pairs(Dst.pend) do if now() - t > 6 then Dst.pend[cls] = nil end end
    end
end
local function round2Stat(tag)
    local gm = Core.gameManager()
    local ds = {}
    for cls, x in pairs(readDistr(gm)) do ds[#ds + 1] = distShort(cls) .. "=" .. tostring(x.st) end
    table.sort(ds)
    local nw = 0
    for _, c in ipairs({ "Worker_base_New_C" }) do nw = nw + #(FindAllOf(c) or {}) end
    local contacts = 0; pcall(function() contacts = arrNum(gm.PhoneAppComponent_Messages.Contacts) end)
    log("ROUND2 %s role=%s money=%s dealers=%d distributors{%s} dist{acc=%d st=%d sync=%d denied=%d} workers=%d hired=%d queued=%d texts{sent=%d shown=%d undone=%d contacts=%d} delivering=%s",
        tag or "", tostring(MP and MP.role), tostring(gm.Money), arrNum(gm.Dealers), table.concat(ds, " "), Dst.n.accepts, Dst.n.states, Dst.n.synced, Dst.n.denied,
        nw, Wk.n.hired, Wk.n.queued, Tx.n.sent, Tx.n.shown, Tx.n.undone, contacts, json.encode(H.delivering))
end
local function devRound2(p)
    local gm = Core.gameManager()
    local c = p[1]
    if c == "deliver" then
        -- dlt_ho deliver [force] : joiner hands over the first accepted order (force: skip the hotbar product)
        log("dev: deliver -> %s", tostring(deliverNearest(p[2] == "force", true)))
    elseif c == "hiretest" then
        -- joiner: what hiring a dealer does (OnHireDealer with a dealer struct) -> dealer.hire on the host
        -- pays like the dealer dialogue does (a player spend) right before the hire; p[2] = price (default 500)
        local price = tonumber(p[2] or "500")
        local lib = StaticFindObject("/Game/BP/Player/GameManager/GameManagerFunctions.Default__GameManagerFunctions_C")
        if price > 0 then pcall(function() gm:InterfaceSpendMoney(FText("Hire Test Dealer"), price, {}) end) end
        local ok, err = pcall(hireFromTemplate, gm, { num = 5550123, name = "Test Dealer", skill = 0.4, cut = 0.2, seed = 77, state = 0, loc = "" }, true)
        log("dev: OnHireDealer(Test Dealer) -> %s %s, dealers=%d", tostring(ok), tostring(err), arrNum(gm.Dealers))
    elseif c == "firetest" then
        local d = findDealer(gm, 5550123, "Test Dealer")
        local ok, err = pcall(function() gm["OnFireDealer?"](gm, d, {}) end)
        log("dev: OnFireDealer?(Test Dealer found=%s) -> %s %s, dealers=%d", tostring(d ~= nil), tostring(ok), tostring(err), arrNum(gm.Dealers))
    elseif c == "distrtest" then
        local s; pcall(function() s = gm.DistributorStructs[1] end)
        local x = s and readDistEntry(s) or {}
        local ok, err = pcall(function() gm:AcceptDistributorOrder(s) end)
        log("dev: AcceptDistributorOrder(%s state %s) -> %s %s, now %s", distShort(x.cls), tostring(x.st), tostring(ok), tostring(err), tostring(s and readDistEntry(s).st))
    elseif c == "workertest" then
        -- what the hire board does: DeliveryPoint.HireWorker(a candidate of the board, the board's worker class)
        local dp = FindFirstOf("BP_DeliveryPoint_C")
        local board = FindFirstOf("BP_WorkerHireBoard_C")
        local cls, tpl
        pcall(function() cls = board["Worker class"] end)
        pcall(function() if arrNum(board.Workers) > 0 then tpl = board.Workers[1] end end)
        local ok, err = false, "no delivery point / hire board candidates"
        if valid(dp) and tpl and valid(cls) then ok, err = pcall(function() dp:HireWorker(tpl, cls) end) end
        log("dev: HireWorker(Test Worker, %s) at %s -> %s %s", tostring(classPath(cls)), area(), tostring(ok), tostring(err))
    elseif c == "texttest" then
        -- host: a text arrives on the host's phone -> mirrored; joiner: a text from its own clock (same frame as a
        -- host-only producer) -> taken back
        local ok, err = pcall(function()
            if p[2] == "new" and isHost() then
                local d = gm.Dealers[1][D_CI]
                local kn, kname = d[CI_NUM], str(d[CI_NAME])
                d[CI_NUM] = 4440002; d[CI_NAME] = "New Contact"
                gm:SendTextMessage(d, FText("Hi, I'm new here"))
                local d2 = gm.Dealers[1][D_CI]; d2[CI_NUM] = kn; d2[CI_NAME] = kname
                log("dev: host texted from a new contact")
                return
            end
            local c1 = gm.PhoneAppComponent_Messages.Contacts[1] -- an existing contact, the game's own struct
            log("dev: texting as contact %s", str(c1[CI_NAME]))
            gm:SendTextMessage(c1, FText("Test text from the " .. tostring(MP.role)))
            if isJoiner() then gm:CheckDealers() end
        end)
        log("dev: SendTextMessage(Test Contact) as %s -> %s %s", tostring(MP.role), tostring(ok), tostring(err))
    elseif c == "paytest" then
        local b = readBills(gm).lb[1]
        if not b then log("dev: no bills"); return end
        local before = gm.Money
        local ok, err = pcall(function() gm:PayBill(findBill(gm, b.loc)) end)
        log("dev: PayBill %s -> %s %s, money %d -> %d", b.loc, tostring(ok), tostring(err), before, gm.Money)
    elseif c == "r2stat" then round2Stat(p[2])
    end
end
HO.devRound2 = devRound2
HO.round2Tick = round2Tick
HO.round2Stat = round2Stat

return { coTick = coTick, coReset = coReset, boardTick = boardTick, devPhone = devPhone, hasteStat = hasteStat, Act = Act,
    H = H, Lock = Lock, Board = Board, BOARD = BOARD, hideBoardToast = hideBoardToast,
    onActRequest = onActRequest, onActReply = onActReply, onActDone = onActDone }
end)()

----------------------------------------------------------------- loops
local lastGm = nil
local function tick()
    local gm = Core.gameManager()
    if not gm then return end
    local ga; pcall(function() ga = gm:GetAddress() end)
    if ga ~= lastGm then lastGm = ga; levelAt = now() end
    ensureHooks()
    hookGate()
    watchSpawns()
    pcall(hookPhone)
    local okC, errC = pcall(CO.coTick)
    if not okC then log("co-managed phone tick error: %s", tostring(errC)) end
    if isHost() then
        hostRaidTick()
        local ok, err = pcall(hostListsTick, false)
        if not ok then log("host lists error: %s", tostring(err)) end
    elseif isJoiner() then
        wrapNet()
        -- main.lua's MP.moneyGateOn() reads this: joiner income is forwarded only while the gate really runs
        MP.moneyGate = gateHooked[LIB .. ":AddMoney"] == true and MP.net ~= nil and rawget(MP.net, "__ho") == true
        freezeHostActors()
        HO.joinerTick(gm, false)
    end
end

function HO.joinerTick(gm, trace)
    local function step(s) if trace then log("jtick: %s", s) end end
    -- no new haste-order requests on the joiner: keep the cooldown a day ahead of the clock
    step("cooldown read")
    -- (DateTime math through KismetMathLibrary: the struct's Ticks field is not readable from this Lua state)
    local ok, err = pcall(function()
        -- autosync.lua switched the cooldown check off at the source and copies the host's cooldown: nothing to push
        if MP.autosync and MP.autosync.blocked and MP.autosync.blocked["CheckHasteOrderCooldown"] then return end
        local k = StaticFindObject("/Script/Engine.Default__KismetMathLibrary")
        local soon = k:Add_DateTimeTimespan(gm.TimeOfDay, k:MakeTimespan(0, 12, 0, 0, 0))
        if k:Less_DateTimeDateTime(gm.HasteOrderCooldown, soon) then
            gm.HasteOrderCooldown = k:Add_DateTimeTimespan(gm.TimeOfDay, k:MakeTimespan(1, 0, 0, 0, 0))
            step(string.format("cooldown moved to day %d %02d:%02d", k:GetDay(gm.HasteOrderCooldown), k:GetHour(gm.HasteOrderCooldown), k:GetMinute(gm.HasteOrderCooldown)))
        end
    end)
    if not ok then step("cooldown failed: " .. tostring(err)); HO.cdErr = HO.cdErr or tostring(err) end
    step("phone")
    phoneSnap = readPhone(gm)
    step("banners")
    removeGameBanners()
    step("mirror")
    if mirror and now() - mirror.seen > 12 then log("joiner: no news of the host's raid, banner off"); hideMirror() end
    if mirror and mirror.lvl ~= area() then hideMirror() end
    step("done")
end

----------------------------------------------------------------- dev commands (tests)
local function gmCall(name, ...)
    local gm = Core.gameManager()
    if not gm then return false, "no gm" end
    local args = { ... }
    return pcall(function() return gm[name](gm, table.unpack(args)) end)
end
local function raidManager()
    local rm = FindFirstOf("RaidManager_C")
    if valid(rm) then return rm, "existing" end
    local cls = StaticFindObject(RAID_CLASS)
    if not valid(cls) then pcall(LoadAsset, RAID_PKG); cls = StaticFindObject(RAID_CLASS) end
    local gm = Core.gameManager()
    if not (valid(cls) and gm) then return nil end
    local gps = Core.gameplayStatics()
    local l = gm:K2_GetActorLocation()
    local xf = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = l.X, Y = l.Y, Z = l.Z }, Scale3D = { X = 1, Y = 1, Z = 1 } }
    local a = gps:BeginDeferredActorSpawnFromClass(gm, cls, xf, 1, nil, 0)
    if valid(a) then gps:FinishSpawningActor(a, xf, 0) end
    return a, "spawned"
end
local function stat(tag)
    local gm = Core.gameManager()
    local parts = {}
    for k, v in pairs(HO.counts) do parts[#parts + 1] = k .. "=" .. v end
    table.sort(parts)
    local n = function(c) return #(FindAllOf(c) or {}) end
    local banners = 0
    for _, w in ipairs(FindAllOf("RaidInProgressWIdget_C") or {}) do pcall(function() if w:IsInViewport() then banners = banners + 1 end end) end
    log("STAT %s role=%s area=%s money=%s police=%d goons=%d landlord=%d hasteNPC=%d raidMgr=%d bannersUp=%d mirror=%s cancelled=%d dropped=%d destroyed=%d",
        tag or "", tostring(MP and MP.role), area(), tostring(gm and gm.Money), n("Char_Police_C"), n("Char_DistrGoon_C"),
        n("Char_Landlord_C"), n("NPC_Customer_HasteOrder_C"), n("RaidManager_C"), banners, tostring(mirror ~= nil),
        HO.cancelled, HO.dropped, HO.destroyed)
    log("STAT %s gate: forwarded=%d dropped=%d hostNPCsRemoved=%d frozen=%d", tag or "", HO.gate.kept, HO.gate.dropped,
        HO.hostSpawns or 0, HO.frozen or 0)
    log("STAT %s calls: %s", tag or "", table.concat(parts, " "))
    local lv = "?"; pcall(function() lv = string.format("%d/%.1f", gm.Level.Level_2_7AC561984961B1DF67C23FA3446EE28A, gm.Level.EXP_5_11A2B3DF4B7BB28FE44A2988639BC3D6) end)
    local mm, ma = {}, {}
    for k, v in pairs(L.mismatch) do mm[#mm + 1] = k .. "=" .. v end
    for k, v in pairs(L.match) do ma[#ma + 1] = k .. "=" .. v end
    table.sort(mm); table.sort(ma)
    local np = 0; for _ in pairs(npcJoin.shown) do np = np + 1 end
    log("STAT %s level/xp=%s lists: sent=%d recv=%d applied=%d writes=%d match{%s} notApplied{%s} hasteUndone=%d npcStandIns=%d (total %d)",
        tag or "", lv, L.sent, L.recv, L.applied, L.writes, table.concat(ma, " "), table.concat(mm, " "), HO.hasteUndone or 0, np, npcJoin.count)
    if gm then
        local okL, s = pcall(readLists, gm)
        if okL then
            local sm, counts = sums(s)
            log("STAT %s LISTSUM d=%s s=%s p=%s b=%s %s", tag or "", sm.d, sm.s, sm.p, sm.b, counts)
        end
    end
    if gm then
        local b = readBills(gm)
        log("STAT %s bills: %s", tag or "", json.encode(b):sub(1, 400))
    end
end

function HO.registerCommands()
    RegisterConsoleCommandGlobalHandler("dlt_ho", function(_, p)
        ExecuteInGameThread(function()
            local ok, err = pcall(function()
                local c = p[1] or "stat"
                if c == "stat" then stat(p[2]); CO.hasteStat(p[2]); pcall(HO.round2Stat, p[2])
                elseif c == "hasteprep" or c == "haste" or c == "hasteopen" or c == "hasteclose" or c == "hasteaccept"
                    or c == "hastestat" or c == "board" then CO.devPhone(p)
                elseif c == "deliver" or c == "hiretest" or c == "firetest" or c == "distrtest" or c == "workertest"
                    or c == "texttest" or c == "paytest" or c == "r2stat" then HO.devRound2(p)
                elseif c == "jtick" then HO.joinerTick(Core.gameManager(), true)
                elseif c == "phone" then
                    local gm = Core.gameManager()
                    local nh = 0; pcall(function() nh = gm.HasteOrders:GetArrayNum() end)
                    log("PHONE %s %s hasteOrders=%d", tostring(MP and MP.role), phoneSummary(readPhone(gm)), nh)
                elseif c == "xpmix" then
                    -- dlt_ho xpmix <tag> : player XP +5 (InterfaceAddEXP alone), then 0.3 s later (another frame)
                    -- producer XP +100 (InterfaceAddEXP, then a host-only producer returns in the same call).
                    -- Expected on the host: +5 per call.
                    local gm = Core.gameManager()
                    local tag = p[2] or "?"
                    gm:InterfaceAddEXP(5, {}, {})
                    ExecuteWithDelay(300, function() ExecuteInGameThread(function()
                        local g = Core.gameManager()
                        g:InterfaceAddEXP(100, {}, {})
                        g:CheckDealers()
                        log("XPMIX %s done", tag)
                    end) end)
                elseif c == "lists" then
                    -- dlt_ho lists [send|dump|drop|stale]
                    local gm = Core.gameManager()
                    if p[2] == "send" then hostListsTick(true)
                    elseif p[2] == "drop" then
                        -- remove the first location bill locally (joiner test of the re-add path)
                        local b = readBills(gm).lb[1]
                        if b then HO.applyingPay = true; pcall(function() gm:RemoveAllBillsForProperty(StaticFindObject(b.loc)) end); HO.applyingPay = false end
                        log("dev: dropped local bill %s", tostring(b and b.loc))
                    elseif p[2] == "stale" then
                        -- make the joiner's copy stale on purpose (as its own clock would): every field the host owns
                        local n = 0
                        pcall(function() local d = gm.Dealers[1]; d[D_STATS][ST_DEALS] = 999; n = n + 1 end)
                        pcall(function() local b = gm.LocationBills[1]; b[LB_BILLS][1][B_AMT] = 12345; n = n + 1 end)
                        pcall(function() gm.DailyBills[1][B_AMT] = 777; n = n + 1 end)
                        pcall(function() local pd = gm.PassiveDrugs[1]; pd[PD_EMPTY] = 42; n = n + 1 end)
                        log("dev: made %d list fields stale", n)
                        joinLists.reapplyAt = now() + 1.5
                    else
                        local s = readLists(gm)
                        local sm, counts = sums(s)
                        log("LISTS dump d=%s s=%s p=%s b=%s %s", sm.d, sm.s, sm.p, sm.b, counts)
                        log("LISTS dump json %s", json.encode(s):sub(1, 1500))
                    end
                elseif c == "npc" then
                    -- dlt_ho npc : list host-only NPC classes present here (host) / stand-ins shown (joiner)
                    local parts = {}
                    for cls in pairs(NPC_KINDS) do parts[#parts + 1] = cls .. "=" .. #(FindAllOf(cls) or {}) end
                    local np = 0; for _ in pairs(npcJoin.shown) do np = np + 1 end
                    log("NPC %s area=%s standIns=%d", table.concat(parts, " "), area(), np)
                elseif c == "spawnnpc" then
                    -- dlt_ho spawnnpc [police|dealer] : host test - spawn a real NPC 4 m in front of the host
                    local gm = Core.gameManager()
                    local path = p[2] == "dealer" and "/Game/BP/Dealers/NPC_Dealer_base.NPC_Dealer_base_C" or "/Game/BP/Player/Raid/Char_Police.Char_Police_C"
                    local cls = StaticFindObject(path)
                    if not valid(cls) then pcall(LoadAsset, path:match("^(.-)%.")); cls = StaticFindObject(path) end
                    if not valid(cls) then log("dev: no class %s", path); return end
                    -- 2 m ahead and to the side of where the host looks (dlt_mp_dev_front puts a joiner 4 m ahead, facing back)
                    local l, yaw = gm:K2_GetActorLocation(), 0
                    pcall(function() yaw = Core.playerController():GetControlRotation().Yaw end)
                    local yr = math.rad(yaw)
                    local side = p[2] == "dealer" and 130 or -130
                    local xf = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = l.X + math.cos(yr) * 200 - math.sin(yr) * side,
                        Y = l.Y + math.sin(yr) * 200 + math.cos(yr) * side, Z = l.Z + 20 }, Scale3D = { X = 1, Y = 1, Z = 1 } }
                    local gps = Core.gameplayStatics()
                    local a = gps:BeginDeferredActorSpawnFromClass(gm, cls, xf, 1, nil, 0)
                    if valid(a) then gps:FinishSpawningActor(a, xf, 0) end
                    log("dev: spawned %s -> %s", path, tostring(valid(a)))
                elseif c == "probe" and HO.probed then log("PROBE hooks already in")
                elseif c == "probe" then
                    HO.probed = true
                    -- dlt_ho probe : pre/post order of BP hooks + caller (world context) of every money call
                    local LIBP = "/Game/BP/Player/GameManager/GameManagerFunctions.GameManagerFunctions_C"
                    local function ctxName(ctx) local s = "?"; pcall(function() s = ctx:get():GetClass():GetFName():ToString() end); return s end
                    RegisterHook(LIBP .. ":AddMoney", function(_, name, amount, _, ctx)
                        local n = "?"; pcall(function() n = name:get():ToString() end)
                        log("PROBE AddMoney %s '%s' ctx=%s", tostring(amount:get()), n, ctxName(ctx))
                    end)
                    RegisterHook(LIBP .. ":SpendMoney", function(_, name, amount, ctx)
                        local n = "?"; pcall(function() n = name:get():ToString() end)
                        log("PROBE SpendMoney %s '%s' ctx=%s", tostring(amount:get()), n, ctxName(ctx))
                    end)
                    local okh, e = pcall(RegisterHook, GM_CLASS .. ":PayBill", function() log("PROBE PayBill callback 1") end,
                        function() log("PROBE PayBill callback 2") end)
                    log("PROBE hooks in (two-callback form %s %s)", tostring(okh), tostring(e))
                    local gm = Core.gameManager()
                    local nd = 0; pcall(function() nd = gm.Dealers:GetArrayNum() end)
                    local ns = 0; pcall(function() ns = gm.SmuggleOrders:GetArrayNum() end)
                    log("PROBE dealers=%d smuggleOrders=%d customers=%d", nd, ns, #(FindAllOf("NPC_Customer_Base_C") or {}))
                elseif c == "mix" then
                    -- dlt_ho mix <i> : in ONE game-thread call, interleave real player money paths with a host-only
                    -- producer: customer sale (player InterfaceAddMoney, the path NPC_Customer_Base uses) +7,
                    -- a producer payout (library AddMoney by the GameManager, then CheckDealers returns) +1000,
                    -- an NPC purchase (InterfaceSpendMoney) -3, a shop purchase (SpendMoney by a UI widget) -5.
                    -- Expected on the host: -1 per call.
                    local gm = Core.gameManager()
                    local lib = StaticFindObject("/Game/BP/Player/GameManager/GameManagerFunctions.Default__GameManagerFunctions_C")
                    local ui
                    for _, w in ipairs(FindAllOf("UserWidget") or {}) do
                        local on = false; pcall(function() on = w:IsInViewport() end)
                        if valid(w) and on then ui = w; break end
                    end
                    local before = gm.Money
                    local tag = p[2] or "?"
                    gm:InterfaceAddMoney(FText("Test sale " .. tag), 7, false)
                    lib:AddMoney(FText("Test dealer payout " .. tag), 1000, false, gm)
                    gm:CheckDealers()
                    gm:InterfaceSpendMoney(FText("Test NPC buy " .. tag), 3, {})
                    if ui then lib:SpendMoney(FText("Test shop buy " .. tag), 5, ui, {}) end
                    log("MIX %s money %d -> %d (ui=%s)", tag, before, gm.Money, ui and ui:GetClass():GetFName():ToString() or "none")
                elseif c == "sale" then
                    -- dlt_ho sale <price> : a customer deal through the customer's own MakeDeal
                    local cs = FindAllOf("NPC_Customer_Base_C") or {}
                    local cu = cs[1]
                    if not valid(cu) then log("dev: no customer"); return end
                    local before = Core.gameManager().Money
                    local okc, r = pcall(function() return cu:MakeDeal(tonumber(p[2] or "100"), {}) end)
                    log("dev: MakeDeal on %s -> %s %s, money %d -> %d", cu:GetFName():ToString(), tostring(okc), tostring(r), before, Core.gameManager().Money)
                elseif c == "cancel" then
                    -- dlt_ho cancel : run the joiner's raid undo on whatever raid is up (single-window tests)
                    cancelRaid(FindFirstOf("RaidManager_C"), "dev")
                elseif c == "raid" then
                    -- dlt_ho raid quick|full|distributor : start a raid through the game's RaidManager
                    local rm, how = raidManager()
                    local fn = (p[2] == "full" and "FullRaid") or (p[2] == "distributor" and "DistributorRaid") or "QuickRaid"
                    log("dev: %s on %s raid manager", fn, tostring(how))
                    if valid(rm) then rm[fn](rm) end
                elseif c == "propraid" then
                    -- dlt_ho propraid : the game's own "raid this property" path (first owned property)
                    local gm = Core.gameManager()
                    local prop; pcall(function() prop = gm.PurchasedRealEstate[1] end)
                    local okc, r = gmCall("RaidPropertyInValue", prop)
                    log("dev: RaidPropertyInValue(%s) -> %s %s", tostring(classPath(prop)), tostring(okc), tostring(r))
                elseif c == "speed" and p[2] then
                    -- dlt_ho speed <x> : game clock speed (tests: make in-game days pass quickly)
                    local gm = Core.gameManager()
                    log("dev: TimeSpeed %s -> %s", tostring(gm.TimeSpeed), p[2])
                    local m = p[2]:match("^x([%d%.]+)$")
                    gm.TimeSpeed = m and gm.TimeSpeed * tonumber(m) or tonumber(p[2])
                elseif c == "call" and p[2] then
                    local okc, r = gmCall(p[2])
                    log("dev: %s() -> %s %s", p[2], tostring(okc), tostring(r))
                elseif c == "pay" then
                    -- dlt_ho pay : pay the first location bill with the game's PayBill
                    local gm = Core.gameManager()
                    local b = readBills(gm).lb[1]
                    if not b then log("dev: no bills"); return end
                    local s = findBill(gm, b.loc)
                    local before = gm.Money
                    local okc, r = gmCall("PayBill", s)
                    log("dev: PayBill %s -> %s %s, money %d -> %d", b.loc, tostring(okc), tostring(r), before, gm.Money)
                end
            end)
            if not ok then log("dlt_ho error: %s", tostring(err)) end
        end)
        return true
    end)
end

----------------------------------------------------------------- module interface (main.lua)
function HO.init(mp, settings)
    MP, S = mp, settings
    if Core.readFile(Core.DATA .. "hostonly_off.txt") then log("disabled by DLT_Data/hostonly_off.txt"); return end
    MP.on("ho_ev", onEvent)
    MP.on("ho_lists", onLists)
    MP.on("ho_npc", onNpc)
    -- host-authority actions: MP.action (actions.lua) when present, else hostonly's own request/reply messages
    MP.on("ho_aq", CO.onActRequest)
    MP.on("ho_ar", CO.onActReply)
    MP.on("ho_a", CO.onActDone)
    CO.Act.registerAll()
    MP.lock = MP.lock or CO.Lock
    -- right before a map load: handles into the old world are dropped untouched (UI.lua's rule)
    pcall(function()
        require("DLT.ui").onWorldChange(function()
            hostRaid, mirror = nil, nil
            HO.swept = {}
            recentPhone = {}
            phoneSnap = nil
            CO.Board.open, CO.Board.toast = false, nil
        end)
    end)
    LoopInGameThreadWithDelay(200, function()
        if not MP.role or MP.loading then return end
        local ok, err = pcall(CO.boardTick)
        if not ok then log("dealer board lock error: %s", tostring(err)) end
    end)
    MP.hostonly = HO
    HO.registerCommands()
    LoopInGameThreadWithDelay(250, function()
        if MP.role ~= "client" or MP.loading then return end
        local ok, err = pcall(joinerListsTick)
        if not ok then log("joiner lists error: %s", tostring(err)) end
    end)
    LoopInGameThreadWithDelay(200, function()
        if not MP.role or MP.loading then return end
        local ok, err = pcall(function()
            if isHost() then hostNpcTick() elseif MP.role == "client" then joinerNpcTick() end
        end)
        if not ok then log("NPC stand-in error: %s", tostring(err)) end
    end)
    LoopInGameThreadWithDelay(1000, function()
        if not MP.role or MP.loading then return end
        local ok, err = pcall(tick)
        if not ok then log("tick error: %s", tostring(err)) end
    end)
    LoopInGameThreadWithDelay(50, function()
        if MP.role == "client" and not MP.loading then pcall(frameEnd); pcall(HO.flushSpends, false) end
    end)
    log("host-only events ready")
end

function HO.onSessionStart(role)
    calls, hostRaid = {}, nil
    hideMirror()
    joinLists.msg, joinLists.pending, joinLists.reapplyAt = nil, false, nil
    hostLists.sum, hostLists.at = nil, 0
    npcJoin.msg = nil; npcJoin.shown = {}
    npcHost.empty = true
    pcall(CO.coReset)
    log("session %s: host-only systems %s", tostring(role), role == "host" and "run here" or "suppressed here")
end
function HO.onJoinerReady()
    if hostRaid then hostRaidMsg("on") end
    hostLists.sum = nil -- send the lists to the new joiner at once
    CO.H.sig = nil         -- and the haste orders (open request + accepted)
end
function HO.onLevelLoaded() levelAt = now(); hideMirror(); npcJoin.shown = {}; CO.Board.open = false; CO.hideBoardToast() end
function HO.onSessionEnd()
    MP.moneyGate = false
    pcall(frameEnd); hideMirror(); hostRaid = nil; pcall(clearNpcPuppets); joinLists.msg = nil
    pcall(function() if CO.Board.open then CO.Lock.release(CO.BOARD) end end)
    pcall(CO.coReset)
end

return HO
