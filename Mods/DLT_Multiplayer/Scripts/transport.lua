-- Transport: moves string messages between peers.
--   Steam  — SteamCore's UNetworking legacy P2P (SendP2PPacket / ReadP2PPacket), peers = SteamID64 strings.
--   File   — two game instances on one PC exchange messages through files (dev testing only).
-- Both expose: send(peer, msg, reliable), poll() -> { {from=peer, msg=string}, ... }, selfId(), accept(peer)
local Core = require("DLT.core")
local log = Core.logger("DLT_MP.net")

local T = {}

-- FSteamID has no reflected fields; expose its uint64 so it survives the Lua <-> UE boundary.
local steamIdRegistered = false
function T.registerSteamId()
    if steamIdRegistered then return end
    steamIdRegistered = true
    RegisterCustomProperty({ Name = "Id64", Type = PropertyTypes.Int64Property,
        BelongsToClass = "/Script/SteamCore.SteamID", OffsetInternal = 0 })
end
function T.sid(peer) return { Id64 = math.tointeger(tonumber(peer)) } end
function T.peerOf(sidTable) return sidTable and sidTable.Id64 and string.format("%d", sidTable.Id64) or nil end

-- SteamIDs read from a struct REFERENCE (e.g. data:get().SteamIDLobby inside a hook callback) don't get
-- the Id64 property; SteamCore's BreakSteamID turns them into the decimal string instead.
function T.peerOfRef(ref)
    local s
    pcall(function()
        local v = StaticFindObject("/Script/SteamCore.Default__SteamUtilities"):BreakSteamID(ref)
        s = type(v) == "string" and v or v:ToString()
    end)
    if s and s:match("^%d+$") and s ~= "0" then return s end
    local p
    pcall(function() p = T.peerOf(ref) end)
    if p and p ~= "0" then return p end
    return nil
end

local CH_RELIABLE, CH_FAST = 1, 2
local MAX_PART = 60000 -- legacy reliable P2P allows up to 1 MB; keep parts modest

----------------------------------------------------------------- byte helpers
local function toBytes(s)
    local out, n = {}, #s
    local i = 1
    while i <= n do
        local j = math.min(i + 4000, n)
        local chunk = { string.byte(s, i, j) }
        for k = 1, #chunk do out[#out + 1] = chunk[k] end
        i = j + 1
    end
    return out
end

local function fromByteParams(arr)
    local parts, buf = {}, {}
    for i = 1, #arr do
        local b = arr[i]
        buf[#buf + 1] = type(b) == "number" and b or b:get()
        if #buf >= 4000 then parts[#parts + 1] = string.char(table.unpack(buf)); buf = {} end
    end
    if #buf > 0 then parts[#parts + 1] = string.char(table.unpack(buf)) end
    return table.concat(parts)
end

----------------------------------------------------------------- Steam
local Steam = {}
Steam.__index = Steam

function T.steam()
    T.registerSteamId()
    local self = setmetatable({}, Steam)
    self.net = FindFirstOf("Networking")
    self.user = FindFirstOf("User")
    if not (self.net and self.net:IsValid() and self.user and self.user:IsValid()) then
        log("SteamCore subsystems missing — is Steam running?")
        return nil
    end
    self.me = T.peerOf(self.user:GetSteamID())
    self.partial = {} -- reassembly of split messages
    self.sentTo, self.heardFrom, self.accepted = {}, {}, {}
    -- opt-in until tested on two PCs: DLT_Data/fastp2p.txt moves packets through DLTHelper as whole strings instead of
    -- SteamCore's byte-per-table-entry path (same bytes on the wire; the other player needs nothing)
    self.fast = type(DLTH_P2PRead) == "function" and type(DLTH_P2PSend) == "function"
        and Core.readFile(Core.DATA .. "fastp2p.txt") ~= nil
    log("steam transport ready, me=%s%s", tostring(self.me), self.fast and " (fast P2P path: DLTHelper)" or "")
    return self
end

function Steam:selfId() return self.me end

function Steam:accept(peer)
    local ok, r = pcall(function() return self.net:AcceptP2PSessionWithUser(T.sid(peer)) end)
    if not self.accepted[peer] then
        self.accepted[peer] = true
        log("steam: AcceptP2PSessionWithUser(%s) -> %s %s", peer, tostring(ok), tostring(r))
    end
end

local function sendRaw(self, peer, data, reliable)
    local ok, sent = pcall(function()
        if self.fast then
            -- DLTHelper moves the whole string (same bytes, channel and send type as SteamCore's path)
            return DLTH_P2PSend(tostring(peer), data, reliable and 2 or 1, reliable and CH_RELIABLE or CH_FAST)
        end
        return self.net:SendP2PPacket(T.sid(peer), toBytes(data), reliable and 2 or 1, reliable and CH_RELIABLE or CH_FAST)
    end)
    if not ok or not sent then
        -- counted per peer (a dead peer fails every send: log the first 3, then every 500th)
        self.sendFails = self.sendFails or {}
        local n = (self.sendFails[peer] or 0) + 1
        self.sendFails[peer] = n
        if n <= 3 or n % 500 == 0 then log("steam send to %s failed (%s) #%d", peer, tostring(sent), n) end
    elseif not self.sentTo[peer] then self.sentTo[peer] = true; log("steam: first packet sent to %s (%d bytes)", peer, #data) end
    return ok and sent
end

-- Messages larger than MAX_PART are split: "~<id>:<index>/<count>|<part>". The parts are paced: at most
-- PARTS_PER_TICK go out per poll (about 360 KB per frame), so a save transfer doesn't flood Steam's
-- send buffer or stall the frame. The reliable layer above keeps everything in order around them.
local PARTS_PER_TICK = 6
local PARTIAL_TTL = 120 -- seconds before an unfinished split message is thrown away
function Steam:send(peer, msg, reliable)
    if #msg <= MAX_PART then
        if not reliable and #msg > 1200 then
            log("steam: %d-byte unreliable packet is over Steam's 1200-byte limit, sending it reliable", #msg)
            reliable = true
        end
        return sendRaw(self, peer, msg, reliable)
    end
    local id = tostring(math.random(1, 1e9))
    local count = math.ceil(#msg / MAX_PART)
    self.outq = self.outq or {}
    for i = 1, count do
        local part = msg:sub((i - 1) * MAX_PART + 1, i * MAX_PART)
        self.outq[#self.outq + 1] = { peer = peer, data = string.format("~%s:%d/%d|", id, i, count) .. part }
    end
    return true
end

function Steam:pump()
    local q = self.outq
    if not q or #q == 0 then return end
    local n = math.min(PARTS_PER_TICK, #q)
    for i = 1, n do sendRaw(self, q[i].peer, q[i].data, true) end
    table.move(q, n + 1, #q + n, 1)
end

function Steam:minRto() return 1000 end -- Steam's reliable mode rarely needs our retransmits

function Steam:poll()
    pcall(self.pump, self)
    local out = {}
    local t = os.clock()
    if not self.partialCheck or t - self.partialCheck > 10 then
        self.partialCheck = t
        for key, p in pairs(self.partial) do
            if t - (p.at or t) > PARTIAL_TTL then
                self.partial[key] = nil
                log("steam: dropped an unfinished %d-part message (%d parts arrived)", p.n, p.got)
            end
        end
    end
    for _, ch in ipairs({ CH_RELIABLE, CH_FAST }) do
        for _ = 1, 512 do -- everything that is waiting, every tick
            local msg, peer
            if self.fast then
                local okF, p, d = pcall(DLTH_P2PRead, ch)
                if not okF or not p or not d then break end
                peer, msg = p, d
            else
                local sz = {}
                local ok, avail = pcall(function() return self.net:IsP2PPacketAvailable(sz, ch) end)
                if not ok or not avail or (sz.MessageSize or 0) <= 0 then break end
                local data, from = {}, {}
                local okR, r = pcall(function() return self.net:ReadP2PPacket(data, from, sz.MessageSize, ch) end)
                if not okR or not r then break end
                msg, peer = fromByteParams(data), T.peerOf(from)
            end
            if peer and not self.heardFrom[peer] then self.heardFrom[peer] = true; log("steam: first packet received from %s", peer) end
            local id, i, n, part = msg:match("^~(%d+):(%d+)/(%d+)|(.*)$")
            if id then
                local key = peer .. id
                local p = self.partial[key] or { n = tonumber(n), got = 0, parts = {}, at = os.clock() }
                self.partial[key] = p
                if not p.parts[tonumber(i)] then p.parts[tonumber(i)] = part; p.got = p.got + 1 end
                if p.got == p.n then
                    self.partial[key] = nil
                    out[#out + 1] = { from = peer, msg = table.concat(p.parts) }
                end
            else
                out[#out + 1] = { from = peer, msg = msg }
            end
        end
    end
    return out
end

----------------------------------------------------------------- File (dev)
local File = {}
File.__index = File

-- Message files are numbered per direction. The numbers are kept in small counter files so a
-- joiner that leaves and joins again (new transport) carries on where the host expects it.
local function readNum(path) return tonumber(Core.readFile(path) or "") or 0 end

-- Makes sure a folder exists without spawning a console (SteamCore's file writer creates folders).
local function ensureDir(dir)
    if Core.writeFile(dir .. "probe.tmp", "") then os.remove(dir .. "probe.tmp"); return true end
    pcall(function()
        StaticFindObject("/Script/SteamCore.Default__SteamUtilities"):WriteBytesToFile(true, dir .. "probe.tmp", { 0 })
    end)
    local ok = Core.writeFile(dir .. "probe.tmp", "")
    os.remove(dir .. "probe.tmp")
    return ok
end

-- Folder two game windows on ONE PC use to talk (dev test pairs, and two windows on the same Steam
-- account, where Steam P2P to yourself never arrives):
--   DLT_Data/netdir.txt (test pairs) > C:/DLT-mod/net/ (dev PC) > <game>/Saved/DLT_net/ (player installs)
function T.netDir()
    local nd = (Core.readFile(Core.DATA .. "netdir.txt") or ""):gsub("%s+$", "")
    if nd ~= "" then
        if not nd:find("[/\\]$") then nd = nd .. "/" end
        return nd
    end
    if Core.writeFile("C:/DLT-mod/net/probe.tmp", "") then
        os.remove("C:/DLT-mod/net/probe.tmp")
        return "C:/DLT-mod/net/"
    end
    local saved
    pcall(function() saved = Core.ksl():GetProjectSavedDirectory():ToString() end)
    local dir = ((saved and saved ~= "") and saved or "../../Saved/"):gsub("\\", "/")
    if not dir:find("/$") then dir = dir .. "/" end
    dir = dir .. "DLT_net/"
    ensureDir(dir)
    return dir
end

-- otherId: the id the other side uses for itself (a same-account joiner knows the host by its SteamID,
-- which is also what the host calls itself in world/station messages). Only two parties share a folder.
function T.file(role, otherId)
    local self = setmetatable({ me = role, other = role == "host" and "client" or "host", seq = 0, readSeq = 0 }, File)
    self.peerName = otherId or self.other
    self.dir = T.netDir()
    log("file transport folder: %s", self.dir)
    self.seqPath = self.dir .. "seq_" .. self.other .. ".txt"  -- last number I wrote to the other side
    self.readPath = self.dir .. "read_" .. role .. ".txt"      -- last number I read
    if role == "host" then
        -- a host starts a fresh run: clear stale messages and every counter
        local i = 1
        while os.remove(string.format("%s%s_%08d.msg", self.dir, role, i)) do i = i + 1 end
        for _, n in ipairs({ "seq_host", "seq_client", "read_host", "read_client" }) do os.remove(self.dir .. n .. ".txt") end
        log("file transport ready as host (cleared %d stale)", i - 1)
    else
        self.seq, self.readSeq = readNum(self.seqPath), readNum(self.readPath)
        -- skip anything the host wrote to an earlier session of ours
        while Core.readFile(string.format("%s%s_%08d.msg", self.dir, role, self.readSeq + 1)) do
            os.remove(string.format("%s%s_%08d.msg", self.dir, role, self.readSeq + 1))
            self.readSeq = self.readSeq + 1
        end
        Core.writeFile(self.readPath, tostring(self.readSeq))
        log("file transport ready as client (send #%d, read #%d)", self.seq, self.readSeq)
    end
    return self
end
function File:selfId() return self.me end
function File:accept() end
function File:minRto() return 200 end
-- Core.writeFile writes "<name>.tmp" and renames it, so the reader never sees a half-written file.
-- A failed write does not use up its number (the reader would wait for it forever).
function File:send(peer, msg)
    if peer == self.me then return false end
    local n = self.seq + 1
    if not Core.writeFile(string.format("%s%s_%08d.msg", self.dir, self.other, n), msg) then return false end
    self.seq = n
    Core.writeFile(self.seqPath, tostring(n))
    return true
end
local function fileExists(path)
    local f = io.open(path, "rb")
    if f then f:close(); return true end
    return false
end
function File:poll()
    local out = {}
    for _ = 1, 512 do
        local path = string.format("%s%s_%08d.msg", self.dir, self.me, self.readSeq + 1)
        local s = Core.readFile(path)
        if not s then
            -- a missing number with later files present (a lost write on the other side): skip it after
            -- 300 ms; the reliable layer above retransmits whatever was in it
            local t = os.clock()
            if not self.gapCheck or t - self.gapCheck > 0.1 then
                self.gapCheck = t
                local nextAt
                for k = 2, 5 do
                    if fileExists(string.format("%s%s_%08d.msg", self.dir, self.me, self.readSeq + k)) then nextAt = k; break end
                end
                if nextAt then
                    self.gapSince = self.gapSince or t
                    if t - self.gapSince > 0.3 then
                        log("file transport: #%d never arrived, skipping to #%d", self.readSeq + 1, self.readSeq + nextAt)
                        self.readSeq = self.readSeq + nextAt - 1
                        self.gapSince = nil
                    end
                else
                    self.gapSince = nil
                end
            end
            break
        end
        self.gapSince = nil
        self.readSeq = self.readSeq + 1
        os.remove(path)
        out[#out + 1] = { from = self.peerName, msg = s }
    end
    if #out > 0 then Core.writeFile(self.readPath, tostring(self.readSeq)) end
    return out
end

----------------------------------------------------------------- Host: Steam + same-PC listener
-- A Steam host also listens on the local folder, so a second window on the SAME Steam account
-- (Steam can't open P2P to its own SteamID) can still join with the lobby code.
-- File peers are called "client"/"host"; everything else is a SteamID and goes over Steam.
local Multi = {}
Multi.__index = Multi
function T.multi(steam, file)
    return setmetatable({ steam = steam, file = file }, Multi)
end
function Multi:selfId() return self.steam:selfId() end
function Multi:accept(peer) if peer ~= "client" then self.steam:accept(peer) end end
function Multi:send(peer, msg, reliable)
    if peer == "client" or peer == "host" then return self.file:send(peer, msg, reliable) end
    return self.steam:send(peer, msg, reliable)
end
function Multi:poll()
    local out = self.steam:poll()
    for _, p in ipairs(self.file:poll()) do out[#out + 1] = p end
    return out
end
function Multi:minRto(peer) if peer == "client" or peer == "host" then return 200 end return 1000 end

----------------------------------------------------------------- Reliable, ordered channel
-- R = T.reliable(inner) wraps a raw transport (steam / file / multi) with the same interface
-- (send, poll, selfId, accept) plus flush(), forget(peer), stats().
--
-- reliable = true (default for game state): per-peer sequence numbers, cumulative + selective acks
--   (piggybacked on outgoing packets, otherwise one small ack packet per tick), retransmit after an
--   adaptive timeout (srtt + 4*rttvar, min 200 ms on the file transport / 1 s on Steam, doubling per try),
--   in-order delivery through a receive buffer, duplicates dropped. Exactly once, in order.
-- reliable = false (pos/time ticks): sent as is, latest-wins, may be lost.
--
-- Sends are queued and go out on flush() (main.lua's pump calls it every frame), bundled: many small
-- messages in one packet/file. Bundles stay under 48 KB; a bigger message goes alone (Steam splits it
-- into 60 KB parts underneath). Unreliable bundles stay under Steam's 1200-byte unreliable limit;
-- a bigger unreliable message goes over the reliable lane (still not retransmitted by us).
--
-- Streams: each sender picks a random stream id per peer. A receiver that sees a NEW stream from a
-- peer it already knew treats that peer as restarted: it resets its own stream to that peer too.
-- Every data frame carries the sender's lowest unacked seq; a fresh receiver that gets frames whose
-- earlier seqs were acked by someone else (its previous instance) answers "N" (new stream please).
--
-- Wire: packet = "\2" .. frames
--   R<stream>,<seq>,<low>,<len>:<payload>   reliable data
--   U<len>:<payload>                        unreliable data
--   A<stream>,<cum>[,<sack>...];            ack of the peer's stream (cum = all <= cum received)
--   N<stream>;                              unknown stream, restart it
-- A packet that doesn't start with "\2" (older mod) is passed up as an unreliable message.
local MARK = "\2"
local BUNDLE = 48000
local UNREL_MAX = 1100
local MAX_UNACKED = 4096
local RX_WINDOW = 8192
local MAX_RETX_PER_FLUSH = 256

local Rel = {}
Rel.__index = Rel

local function clockMs() return os.clock() * 1000 end
-- Stream id = <instance hex> "g" <counter>. The instance part changes only when the transport is
-- created again (game restart / new session), so a receiver can tell "peer restarted" (new instance:
-- reset my stream to it as well) from "peer started a new stream" (overflow / N: nothing to do).
local function newStream(self)
    self.streamN = (self.streamN or 0) + 1
    return self.inst .. "g" .. self.streamN
end
local function instOf(stream) return stream and stream:match("^(%x+)g") end

function T.reliable(inner)
    local self = setmetatable({ inner = inner, peers = {}, dropRate = 0,
        inst = string.format("%06x%04x", math.random(0, 0xffffff), (math.floor(os.time()) + math.random(0, 0xffff)) % 0x10000),
        totals = { sentMsgs = 0, recvMsgs = 0, retrans = 0, dups = 0, ooo = 0, packetsOut = 0, packetsIn = 0,
                   bytesOut = 0, bytesIn = 0, simDropped = 0, resets = 0, nacks = 0, legacy = 0, overflow = 0 },
        rate = { at = clockMs(), sent = 0, recv = 0, outPerSec = 0, inPerSec = 0 } }, Rel)
    return self
end

function Rel:selfId() return self.inner:selfId() end
function Rel:accept(peer) if self.inner.accept then return self.inner:accept(peer) end end

local function minRtoFor(self, peer)
    local f = self.inner.minRto
    return f and f(self.inner, peer) or 300
end

local function peerState(self, peer)
    local p = self.peers[peer]
    if not p then
        p = { tx = { stream = newStream(self), nextSeq = 1, low = 1, unacked = {}, count = 0, bytes = 0, fresh = {} },
              rx = nil, retired = {}, ackDue = false, nackDue = {}, unrel = {},
              srtt = nil, rttvar = nil, lastRtt = nil, minRto = minRtoFor(self, peer),
              st = { sent = 0, recv = 0, retrans = 0, dups = 0, ooo = 0, simDropped = 0 } }
        self.peers[peer] = p
    end
    return p
end

-- keep = true: everything not yet acked is sent again, in order, on the new stream (the peer forgot us,
-- e.g. it timed us out, but it is the same instance: nothing may be lost). keep = false: the peer is a NEW
-- instance (restart / rejoin), so messages meant for the old one are dropped.
local function resetTx(self, p, why, keep)
    local old = p.tx
    p.tx = { stream = newStream(self), nextSeq = 1, low = 1, unacked = {}, count = 0, bytes = 0, fresh = {} }
    self.totals.resets = self.totals.resets + 1
    local carried = 0
    if keep and old then
        local tx = p.tx
        for seq = old.low, old.nextSeq - 1 do
            local e = old.unacked[seq]
            if e then
                local n = { seq = tx.nextSeq, data = e.data, tries = 0 }
                tx.unacked[n.seq] = n
                tx.nextSeq = tx.nextSeq + 1
                tx.count = tx.count + 1
                tx.bytes = tx.bytes + #e.data
                tx.fresh[#tx.fresh + 1] = n
                carried = carried + 1
            end
        end
    end
    log("reliable: new stream to peer (%s), %d unacked message(s) carried over", why, carried)
end

function Rel:forget(peer) self.peers[peer] = nil end
-- Reliable messages not yet acked (all peers). A transport that is being closed is kept pumping until 0.
function Rel:unacked()
    local n = 0
    for _, p in pairs(self.peers) do n = n + p.tx.count end
    return n
end

function Rel:send(peer, msg, reliable)
    if not peer or type(msg) ~= "string" then return false end
    local p = peerState(self, peer)
    self.totals.sentMsgs = self.totals.sentMsgs + 1
    self.rate.sent = self.rate.sent + 1
    p.st.sent = p.st.sent + 1
    if reliable == false then
        if #msg > UNREL_MAX then
            self.totals.oversize = (self.totals.oversize or 0) + 1
            if not self.oversizeLogged or self.totals.oversize % 100 == 0 then
                self.oversizeLogged = true
                log("reliable: unreliable message of %d bytes (%s...) is over %d; it goes over the reliable lane (x%d)",
                    #msg, msg:sub(1, 24), UNREL_MAX, self.totals.oversize)
            end
        end
        p.unrel[#p.unrel + 1] = msg
        return true
    end
    local tx = p.tx
    if tx.count >= MAX_UNACKED then
        -- the peer has not acked thousands of messages: it is gone or stuck. Start over rather than grow forever.
        self.totals.overflow = self.totals.overflow + 1
        log("reliable: %d unacked messages to %s, resetting the stream", tx.count, tostring(peer))
        resetTx(self, p, "overflow")
        tx = p.tx
    end
    local seq = tx.nextSeq
    tx.nextSeq = seq + 1
    local e = { seq = seq, data = msg, tries = 0 }
    tx.unacked[seq] = e
    tx.count = tx.count + 1
    tx.bytes = tx.bytes + #msg
    tx.fresh[#tx.fresh + 1] = e
    return true
end

local function rtoOf(p, e)
    local base = p.srtt and (p.srtt + 4 * (p.rttvar or 0)) or (p.minRto * 2)
    if base < p.minRto then base = p.minRto end
    base = base + #e.data / 100 -- big messages (saves) take longer to move: +1 ms per 100 bytes
    local r = base * (2 ^ math.min(e.tries - 1, 4))
    return math.min(r, 8000)
end

local function ackFrame(p)
    local rx = p.rx
    if not rx then return "" end
    local s = { "A", rx.stream, ",", tostring(rx.expected - 1) }
    if rx.nbuf > 0 then
        local list = {}
        for seq in pairs(rx.buf) do list[#list + 1] = seq end
        table.sort(list)
        for i = 1, math.min(#list, 48) do s[#s + 1] = "," .. list[i] end
    end
    s[#s + 1] = ";"
    return table.concat(s)
end

local function rawSend(self, peer, p, pkt, reliableLane)
    if self.dropRate > 0 and math.random() < self.dropRate then
        self.totals.simDropped = self.totals.simDropped + 1
        p.st.simDropped = p.st.simDropped + 1
        return true
    end
    self.totals.packetsOut = self.totals.packetsOut + 1
    self.totals.bytesOut = self.totals.bytesOut + #pkt
    local ok, r = pcall(self.inner.send, self.inner, peer, pkt, reliableLane)
    if not ok then log("reliable: inner send error %s", tostring(r)); return false end
    return r
end

local function flushPeer(self, peer, p, t)
    local tx = p.tx
    local head = ""
    if p.ackDue then head = ackFrame(p) end
    for s in pairs(p.nackDue) do head = head .. "N" .. s .. ";" end
    p.nackDue = {}
    local headSent = false
    -- reliable frames: new ones, then retransmits that are due
    local list = tx.fresh
    tx.fresh = {}
    local retx = 0
    if tx.count > #list then
        for seq = tx.low, tx.nextSeq - 1 do
            local e = tx.unacked[seq]
            if e and e.sentAt and t - e.sentAt >= rtoOf(p, e) then
                list[#list + 1] = e
                retx = retx + 1
                if retx >= MAX_RETX_PER_FLUSH then break end
            end
        end
    end
    local buf, size = {}, 0
    local function out()
        if #buf == 0 then return end
        local pkt = MARK .. (headSent and "" or head) .. table.concat(buf)
        headSent = true
        rawSend(self, peer, p, pkt, true)
        buf, size = {}, 0
    end
    for _, e in ipairs(list) do
        if tx.unacked[e.seq] == e then
            local f = "R" .. tx.stream .. "," .. e.seq .. "," .. tx.low .. "," .. #e.data .. ":" .. e.data
            if size > 0 and size + #f > BUNDLE then out() end
            buf[#buf + 1] = f
            size = size + #f
            if e.tries > 0 then
                self.totals.retrans = self.totals.retrans + 1
                p.st.retrans = p.st.retrans + 1
            else
                e.firstAt = t
            end
            e.tries = e.tries + 1
            e.sentAt = t
        end
    end
    out()
    -- unreliable frames: small bundles; big ones over the reliable lane
    local ubuf, usize = {}, 0
    local function uout(lane)
        if #ubuf == 0 then return end
        local pkt = MARK .. (headSent and "" or head) .. table.concat(ubuf)
        headSent = true
        rawSend(self, peer, p, pkt, lane or #pkt > UNREL_MAX)
        ubuf, usize = {}, 0
    end
    for _, m in ipairs(p.unrel) do
        local f = "U" .. #m .. ":" .. m
        if usize > 0 and usize + #f + #head > UNREL_MAX then uout() end
        ubuf[#ubuf + 1] = f
        usize = usize + #f
    end
    uout()
    p.unrel = {}
    if not headSent and head ~= "" then rawSend(self, peer, p, MARK .. head, false); headSent = true end
    if headSent then p.ackDue = false end
end

function Rel:flush()
    local t = clockMs()
    for peer, p in pairs(self.peers) do
        local ok, err = pcall(flushPeer, self, peer, p, t)
        if not ok then log("reliable: flush error %s", tostring(err)) end
    end
    -- messages per second
    local r = self.rate
    if t - r.at >= 1000 then
        local dt = (t - r.at) / 1000
        r.outPerSec, r.inPerSec = r.sent / dt, r.recv / dt
        r.sent, r.recv, r.at = 0, 0, t
    end
end

local function onAck(self, p, stream, cum, sacks, t)
    local tx = p.tx
    if stream ~= tx.stream then return end
    local function done(seq)
        local e = tx.unacked[seq]
        if not e then return end
        if e.tries == 1 and e.firstAt then -- Karn: only first transmissions give an RTT sample
            local s = t - e.firstAt
            p.lastRtt = s
            if not p.srtt then p.srtt, p.rttvar = s, s / 2
            else
                p.rttvar = 0.75 * p.rttvar + 0.25 * math.abs(p.srtt - s)
                p.srtt = 0.875 * p.srtt + 0.125 * s
            end
        end
        tx.unacked[seq] = nil
        tx.count = tx.count - 1
        tx.bytes = tx.bytes - #e.data
    end
    if cum >= tx.nextSeq then cum = tx.nextSeq - 1 end
    for seq = tx.low, cum do done(seq) end
    for _, s in ipairs(sacks) do done(s) end
    local low = tx.low
    while low < tx.nextSeq and not tx.unacked[low] do low = low + 1 end
    tx.low = low
end

-- Data frame from peer; returns payloads now deliverable (in order).
local function onData(self, peer, p, stream, seq, low, payload, out)
    local rx = p.rx
    if not rx or rx.stream ~= stream then
        if p.retired[stream] then return end -- an old stream of a peer that restarted
        if low > 1 then
            -- the sender thinks seqs < low were received, but not by this instance: it must start over
            p.nackDue[stream] = true
            self.totals.nacks = self.totals.nacks + 1
            return
        end
        if rx then
            p.retired[rx.stream] = true
            -- a new instance of the peer has none of my old stream: start mine over too (before the
            -- handlers of this packet reply, so the reply goes on the new stream)
            if instOf(rx.stream) ~= instOf(stream) then resetTx(self, p, "peer restarted") end
        end
        rx = { stream = stream, expected = 1, buf = {}, nbuf = 0 }
        p.rx = rx
    end
    p.ackDue = true
    if seq < rx.expected or rx.buf[seq] then
        self.totals.dups = self.totals.dups + 1
        p.st.dups = p.st.dups + 1
        return
    end
    if seq > rx.expected + RX_WINDOW then return end
    if seq ~= rx.expected then
        rx.buf[seq] = payload
        rx.nbuf = rx.nbuf + 1
        self.totals.ooo = self.totals.ooo + 1
        p.st.ooo = p.st.ooo + 1
        return
    end
    out[#out + 1] = { from = peer, msg = payload }
    rx.expected = rx.expected + 1
    while rx.buf[rx.expected] do
        out[#out + 1] = { from = peer, msg = rx.buf[rx.expected] }
        rx.buf[rx.expected] = nil
        rx.nbuf = rx.nbuf - 1
        rx.expected = rx.expected + 1
    end
end

local function parsePacket(self, peer, pkt, out, t)
    local p = peerState(self, peer)
    local i, n = 2, #pkt
    while i <= n do
        local k = pkt:sub(i, i)
        if k == "R" then
            local s, seq, low, len, j = pkt:match("^R(%w+),(%d+),(%d+),(%d+):()", i)
            if not s then log("reliable: bad frame from %s", tostring(peer)); return end
            len = tonumber(len)
            onData(self, peer, p, s, tonumber(seq), tonumber(low), pkt:sub(j, j + len - 1), out)
            i = j + len
        elseif k == "U" then
            local len, j = pkt:match("^U(%d+):()", i)
            if not len then log("reliable: bad frame from %s", tostring(peer)); return end
            len = tonumber(len)
            out[#out + 1] = { from = peer, msg = pkt:sub(j, j + len - 1) }
            i = j + len
        elseif k == "A" then
            local body, j = pkt:match("^A([%w,]+);()", i)
            if not body then return end
            local parts = {}
            for x in body:gmatch("[^,]+") do parts[#parts + 1] = x end
            local sacks = {}
            for q = 3, #parts do sacks[#sacks + 1] = tonumber(parts[q]) end
            onAck(self, p, parts[1], tonumber(parts[2]) or 0, sacks, t)
            i = j
        elseif k == "N" then
            local s, j = pkt:match("^N(%w+);()", i)
            if not s then return end
            if s == p.tx.stream then resetTx(self, p, "peer asked for a new stream", true) end
            i = j
        else
            log("reliable: unknown frame '%s' from %s", k, tostring(peer))
            return
        end
    end
end

function Rel:poll()
    local raw = self.inner:poll()
    local out, t = {}, clockMs()
    for _, pkt in ipairs(raw) do
        self.totals.packetsIn = self.totals.packetsIn + 1
        self.totals.bytesIn = self.totals.bytesIn + #pkt.msg
        if pkt.msg:sub(1, 1) == MARK then
            local ok, err = pcall(parsePacket, self, pkt.from, pkt.msg, out, t)
            if not ok then log("reliable: parse error %s", tostring(err)) end
        else
            self.totals.legacy = self.totals.legacy + 1
            out[#out + 1] = pkt
        end
    end
    self.totals.recvMsgs = self.totals.recvMsgs + #out
    self.rate.recv = self.rate.recv + #out
    for _, m in ipairs(out) do
        local p = self.peers[m.from]
        if p then p.st.recv = p.st.recv + 1 end
    end
    return out
end

-- Snapshot for dlt_mp_net: totals, rates and per-peer RTT / queues.
function Rel:stats()
    local peers = {}
    for peer, p in pairs(self.peers) do
        peers[peer] = { srtt = p.srtt, rttvar = p.rttvar, lastRtt = p.lastRtt, unacked = p.tx.count, unackedBytes = p.tx.bytes,
            rxBuffered = p.rx and p.rx.nbuf or 0, rxExpected = p.rx and p.rx.expected or 0, txNext = p.tx.nextSeq,
            st = p.st }
    end
    return { totals = self.totals, outPerSec = self.rate.outPerSec, inPerSec = self.rate.inPerSec, peers = peers,
        dropRate = self.dropRate }
end

return T
