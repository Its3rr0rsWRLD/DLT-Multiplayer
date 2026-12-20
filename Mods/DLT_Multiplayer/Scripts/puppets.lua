-- Puppets: visible stand-ins for remote players, moved smoothly toward their last reported position.
local Core = require("DLT.core")
local log = Core.logger("DLT_MP.puppet")

local P = { list = {}, debug = false }
local SPAWN_CLASS = "/Script/Engine.SkeletalMeshActor"

-- The hazmat mesh uses the Mixamo skeleton, which faces +Y; actors face +X. Rotate the
-- mesh so the puppet looks where the partner's camera looks.
local YAW_OFFSET = -90
local TAG_HEIGHT = 205      -- cm above the feet
local TAG_MAX_DIST = 3000   -- name tags hide beyond 30 m
local now = os.clock

local function quat(yaw)
    local r = math.rad((yaw or 0) / 2)
    return { X = 0, Y = 0, Z = math.sin(r), W = math.cos(r) }
end
local function transform(x, y, z, yaw)
    return { Translation = { X = x, Y = y, Z = z }, Rotation = quat(yaw), Scale3D = { X = 1, Y = 1, Z = 1 } }
end

-- The player pawn has no body (first person), so partners use the game's own
-- hazmat-suit character (same mesh + anim BP as the customer NPCs).
local MESH = "/Game/Assets/Models/Characters/SK_Chr_hazmat.SK_Chr_hazmat"
local ANIM = "/Game/Assets/Anims/CharacterAnims/AnimBP/CharacterAnimBP.CharacterAnimBP_C"

local function load(path) return Core.load(path) end -- cached per world by Core.find

-- The game's anim BP reads velocity from a pawn, which a puppet doesn't have, so we
-- play its WalkBlendSpace directly and feed it our own right/forward speed.
-- WalkBlendSpace (read from the cooked asset): X = sideways speed, Y = forward speed,
-- both in cm/s on -600..600; idle at 0,0, jog forward samples at Y 150/250/400,
-- backward at -250/-500, diagonals at X +-200.
local BLEND = "/Game/Assets/Anims/CharacterAnims/Animations/WalkBlendSpace.WalkBlendSpace"
local axis = nil -- { {min,max}, {min,max} }

local function readAxes(bs)
    if axis then return end
    axis = { { -600, 600 }, { -600, 600 } }
    -- BlendParameters is a fixed C array; UE4SS may not expose it, so this is best effort
    local read = 0
    pcall(function()
        local arr = bs.BlendParameters
        for i = 1, 2 do
            local p
            pcall(function() p = arr[i] end)
            if p ~= nil then
                local mn, mx = tonumber(p.Min), tonumber(p.Max)
                if mn and mx and mx > mn then axis[i] = { mn, mx }; read = read + 1 end
            end
        end
    end)
    log("walk blend axes: X %s..%s, Y %s..%s (%s)", axis[1][1], axis[1][2], axis[2][1], axis[2][2],
        read == 2 and "from asset" or "built-in values")
end

-- The single-node anim instance that plays the blend space. GetSingleNodeInstance isn't
-- callable through UE4SS, but in single-node mode GetAnimInstance returns the same object.
local function nodeInstance(actor)
    local comp = actor.SkeletalMeshComponent
    local inst
    pcall(function() inst = comp:GetAnimInstance() end)
    if not (inst and inst:IsValid()) then pcall(function() inst = comp.AnimScriptInstance end) end
    if inst and inst:IsValid() then return inst end
    return nil
end

-- Fallback when the blend space can't be driven: play the matching jog/idle clip.
local CLIPS = "/Game/Assets/Anims/CharacterAnims/Animations/"
local function playClip(p, bx, by)
    local name
    if bx == 0 and by == 0 then name = "/Game/Assets/Anims/Anim_idle.Anim_idle"
    elseif math.abs(by) >= math.abs(bx) then name = by > 0 and "Jog_Forward" or "Jog_Backward"
    else name = bx > 0 and "Jog_Strafe_Right" or "Jog_Strafe_Left" end
    if not name:find("/") then name = CLIPS .. name .. "." .. name end
    if p.clip == name then return end
    p.clip = name
    local anim = load(name)
    if anim then pcall(function() p.actor.SkeletalMeshComponent:PlayAnimation(anim, true) end) end
end

-- Maps a speed in cm/s onto a blend axis (assets use either -1..1 or raw speed).
local function toAxis(i, cms)
    local a = axis and axis[i] or { -600, 600 }
    local v = a[2] <= 1.5 and (cms / 400) or cms
    return math.max(a[1], math.min(a[2], v))
end

-- Render copy: a PoseableMeshComponent shows the body. Each tick it copies the (hidden but still
-- animating) skeletal pose, then bends spine/neck/head by the partner's look pitch.
local LOOK_BONES = { { "Spine1", 0.15 }, { "Spine2", 0.2 }, { "Neck", 0.25 }, { "Head", 0.4 } }
P.LOOK_SIGN = 1      -- flips if the pitch axis turns out mirrored
P.LOOK_AXIS = "X"    -- component-space axis the body pitches about (mesh faces +Y)
P.LOOK_UP_MAX, P.LOOK_DOWN_MAX = 38, -45 -- total bend; the camera can go to +-90
local function q2r(q)
    local st = q.Z * q.X - q.W * q.Y
    local yy, yx = 2 * (q.W * q.Z + q.X * q.Y), 1 - 2 * (q.Y * q.Y + q.Z * q.Z)
    local deg = 180 / math.pi
    local yaw = math.atan(yy, yx) * deg
    if st < -0.4999995 then
        return { Pitch = -90, Yaw = yaw, Roll = (-yaw - 2 * math.atan(q.X, q.W) * deg) }
    elseif st > 0.4999995 then
        return { Pitch = 90, Yaw = yaw, Roll = (yaw - 2 * math.atan(q.X, q.W) * deg) }
    end
    return { Pitch = math.asin(2 * st) * deg, Yaw = yaw,
             Roll = math.atan(-2 * (q.W * q.X + q.Y * q.Z), 1 - 2 * (q.X * q.X + q.Y * q.Y)) * deg }
end
P.q2r = q2r

local function makePose(actor, mesh)
    local pcls = StaticFindObject("/Script/Engine.PoseableMeshComponent")
    if not (pcls and mesh) then return nil, "no PoseableMeshComponent class" end
    local pm
    local ok, err = pcall(function()
        pm = actor:AddComponentByClass(pcls, false,
            { Translation = { X = 0, Y = 0, Z = 0 }, Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Scale3D = { X = 1, Y = 1, Z = 1 } }, false)
    end)
    if not (ok and pm and pm:IsValid()) then return nil, "AddComponentByClass: " .. tostring(err) end
    local set = pcall(function() pm:SetSkinnedAssetAndUpdate(mesh, true) end)
    if not set then set = pcall(function() pm:SetSkeletalMesh(mesh, true) end) end
    if not set then return nil, "could not set mesh on poseable" end
    pcall(function() pm:SetCollisionEnabled(0) end)
    pcall(function() pm:SetCollisionProfileName(FName("NoCollision"), true) end)
    -- hidden until the first real animated pose has been copied (no T-pose flash on spawn / level change)
    pcall(function() pm:SetVisibility(false, false) end)
    return pm
end

local bonesLogged = false
local function logBones(pm)
    if bonesLogged then return end
    bonesLogged = true
    pcall(function()
        local n, names = pm:GetNumBones(), {}
        for i = 0, n - 1 do names[#names + 1] = pm:GetBoneName(i):ToString() end
        log("skeleton bones (%d): %s", n, table.concat(names, " "))
    end)
end

-- Procedural carry pose for the right arm (used when no shipped hold clip is playing): each bone
-- is turned by the shortest arc from where it points now (toward its child bone) to a target
-- direction in component space. The mesh faces +Y, up is +Z, the character's right is -X.
-- Arm poses by name (grips.lua picks one per item). Each entry: bone, child bone, target direction.
P.POSES = {
    carry_front = { -- in front of the stomach, elbow bent ~90
        { "RightArm", "RightForeArm", { X = -0.25, Y = 0.35, Z = -1 } },
        { "RightForeArm", "RightHand", { X = 0.25, Y = 1, Z = 0.2 } },
    },
    carry_low = { -- hanging at the side, arm mostly down, a slight bend
        { "RightArm", "RightForeArm", { X = -0.2, Y = 0.05, Z = -1 } },
        { "RightForeArm", "RightHand", { X = -0.05, Y = 0.35, Z = -1 } },
    },
    two_hand = { -- both forearms forward, hands together in front
        { "RightArm", "RightForeArm", { X = -0.2, Y = 0.4, Z = -1 } },
        { "RightForeArm", "RightHand", { X = 0.45, Y = 1, Z = 0.15 } },
        { "LeftArm", "LeftForeArm", { X = 0.2, Y = 0.4, Z = -1 } },
        { "LeftForeArm", "LeftHand", { X = -0.45, Y = 1, Z = 0.15 } },
    },
}
P.ARM = P.POSES.carry_front
-- Sets the arm pose a puppet uses while holding: "carry_front" | "carry_low" | "two_hand".
function P.setArmPose(p, name) p.armPose = P.POSES[name] and name or "carry_front" end
P.ARM_PROCEDURAL = true
local function norm(v)
    local l = math.sqrt(v.X * v.X + v.Y * v.Y + v.Z * v.Z)
    if l < 1e-6 then return nil end
    return { X = v.X / l, Y = v.Y / l, Z = v.Z / l }
end
local function aimBone(pm, bone, child, want)
    local b, c = FName(bone), FName(child)
    local pb, pc = pm:GetBoneLocationByName(b, 1), pm:GetBoneLocationByName(c, 1)
    local a = norm({ X = pc.X - pb.X, Y = pc.Y - pb.Y, Z = pc.Z - pb.Z })
    local w = norm(want)
    if not (a and w) then return end
    local d = a.X * w.X + a.Y * w.Y + a.Z * w.Z
    if d > 0.9999 then return end
    local q = { X = a.Y * w.Z - a.Z * w.Y, Y = a.Z * w.X - a.X * w.Z, Z = a.X * w.Y - a.Y * w.X, W = 1 + d }
    local l = math.sqrt(q.X * q.X + q.Y * q.Y + q.Z * q.Z + q.W * q.W)
    q = { X = q.X / l, Y = q.Y / l, Z = q.Z / l, W = q.W / l }
    local cur = pm:GetBoneRotationByName(b, 1)
    local nq = P.qmul(q, P.rotQuat({ Pitch = cur.Pitch, Yaw = cur.Yaw, Roll = cur.Roll }))
    pm:SetBoneRotationByName(b, P.q2r(nq), 1)
end

-- ---------------------------------------------------------------------------------------------
-- Grip IK: the held item sits at a fixed spot in front of the body (component space) and each
-- holding hand is placed ON its outside surface (targets come from the item's bounds, see
-- buildItem), solved as a two-bone arm (law of cosines, elbow pushed toward a pole that points
-- down/out/back), then the hand bone is turned so the fingers point along fd and the palm faces nd.
local function vsub(a, b) return { X = a.X - b.X, Y = a.Y - b.Y, Z = a.Z - b.Z } end
local function vadd(a, b) return { X = a.X + b.X, Y = a.Y + b.Y, Z = a.Z + b.Z } end
local function vmul(a, s) return { X = a.X * s, Y = a.Y * s, Z = a.Z * s } end
local function vdot(a, b) return a.X * b.X + a.Y * b.Y + a.Z * b.Z end
local function vcross(a, b) return { X = a.Y * b.Z - a.Z * b.Y, Y = a.Z * b.X - a.X * b.Z, Z = a.X * b.Y - a.Y * b.X } end
local function vlen(a) return math.sqrt(vdot(a, a)) end
P.vec = { sub = vsub, add = vadd, mul = vmul, dot = vdot, cross = vcross, len = vlen, norm = norm }
P.ARMS = { R = { "RightArm", "RightForeArm", "RightHand", "RightHandMiddle1", "RightHandIndex1" },
           L = { "LeftArm", "LeftForeArm", "LeftHand", "LeftHandMiddle1", "LeftHandIndex1" } }
P.POLE = { R = { X = -0.6, Y = -0.5, Z = -1 }, L = { X = 0.6, Y = -0.5, Z = -1 } } -- elbows down, out, back
P.PALM_SIGN = { R = 1, L = -1 } -- flips the computed palm normal if palms come out backwards
local function boneLoc(pm, n) local v = pm:GetBoneLocationByName(FName(n), 1); return { X = v.X, Y = v.Y, Z = v.Z } end
P.boneLoc = boneLoc
local function arc(a, b)
    local d = vdot(a, b)
    if d > 0.99999 then return { X = 0, Y = 0, Z = 0, W = 1 } end
    local c = vcross(a, b)
    if d < -0.99999 then c = math.abs(a.X) < 0.9 and vcross(a, { X = 1, Y = 0, Z = 0 }) or vcross(a, { X = 0, Y = 1, Z = 0 }); d = -1 end
    local q = { X = c.X, Y = c.Y, Z = c.Z, W = 1 + d }
    local l = math.sqrt(q.X * q.X + q.Y * q.Y + q.Z * q.Z + q.W * q.W)
    return { X = q.X / l, Y = q.Y / l, Z = q.Z / l, W = q.W / l }
end
local function axisAngle(ax, ang)
    local s = math.sin(ang / 2)
    return { X = ax.X * s, Y = ax.Y * s, Z = ax.Z * s, W = math.cos(ang / 2) }
end
local function turnBone(pm, bone, q)
    local cur = pm:GetBoneRotationByName(FName(bone), 1)
    local nq = P.qmul(q, P.rotQuat({ Pitch = cur.Pitch, Yaw = cur.Yaw, Roll = cur.Roll }))
    pm:SetBoneRotationByName(FName(bone), P.q2r(nq), 1)
end
local function solveArm(pm, side, T, fd, nd)
    local b = P.ARMS[side]
    local S, E, H = boneLoc(pm, b[1]), boneLoc(pm, b[2]), boneLoc(pm, b[3])
    local L1, L2 = vlen(vsub(E, S)), vlen(vsub(H, E))
    local st = vsub(T, S)
    local d = vlen(st)
    if d < 1e-3 or L1 < 1 or L2 < 1 then return end
    local u = vmul(st, 1 / d)
    d = math.max(math.abs(L1 - L2) + 1, math.min(d, L1 + L2 - 0.5))
    local a = (L1 * L1 - L2 * L2 + d * d) / (2 * d)
    local h = math.sqrt(math.max(0, L1 * L1 - a * a))
    local pole = P.POLE[side]
    local pp = norm(vsub(pole, vmul(u, vdot(pole, u)))) or { X = 0, Y = 0, Z = -1 }
    local Ew = vadd(vadd(S, vmul(u, a)), vmul(pp, h))
    aimBone(pm, b[1], b[2], vsub(Ew, S))
    aimBone(pm, b[2], b[3], vsub(vadd(S, vmul(u, d)), boneLoc(pm, b[2])))
    if not fd then return end
    -- 1) palm direction by TWISTING THE FOREARM about its own axis (supination / pronation), so the
    --    wrist never takes the roll (a twisted Hand bone skins into a flat "candy wrapper")
    local function palmN()
        local Hn, M, I = boneLoc(pm, b[3]), boneLoc(pm, b[4]), boneLoc(pm, b[5])
        local f = norm(vsub(M, Hn))
        if not f then return nil end
        local n = norm(vcross(vsub(I, M), f))
        return n and vmul(n, P.PALM_SIGN[side]) or nil
    end
    local Ea, Ha = boneLoc(pm, b[2]), boneLoc(pm, b[3])
    local ax = norm(vsub(Ha, Ea))
    local n = nd and palmN()
    if ax and n then
        local w = norm(vsub(nd, vmul(ax, vdot(nd, ax))))
        local nn = norm(vsub(n, vmul(ax, vdot(n, ax))))
        if w and nn then
            local ang = math.atan(vdot(vcross(nn, w), ax), vdot(nn, w))
            ang = math.max(-math.rad(P.MAX_TWIST), math.min(math.rad(P.MAX_TWIST), ang))
            turnBone(pm, b[2], axisAngle(ax, ang))
        end
    end
    -- 2) fingers toward fd by BENDING the wrist, clamped (no extra twist on the hand)
    local Hn, M = boneLoc(pm, b[3]), boneLoc(pm, b[4])
    local f, want = norm(vsub(M, Hn)), norm(fd)
    if not (f and want and ax) then return end
    local cur = math.acos(math.max(-1, math.min(1, vdot(f, ax))))       -- current wrist bend
    local lim = math.rad(P.MAX_WRIST)
    local wantAng = math.acos(math.max(-1, math.min(1, vdot(want, ax))))
    if wantAng > lim then -- pull the wanted finger direction back inside the cone around the forearm
        local perp = norm(vsub(want, vmul(ax, vdot(want, ax))))
        if perp then want = norm(vadd(vmul(ax, math.cos(lim)), vmul(perp, math.sin(lim)))) end
    end
    if want then turnBone(pm, b[3], arc(f, want)) end
    -- 3) check
    local f2 = norm(vsub(boneLoc(pm, b[4]), boneLoc(pm, b[3])))
    local bend = f2 and math.deg(math.acos(math.max(-1, math.min(1, vdot(f2, ax))))) or 0
    P.lastWrist = P.lastWrist or {}
    P.lastWrist[side] = bend
    if bend > 50 and (P.wristWarn or 0) < 20 then
        P.wristWarn = (P.wristWarn or 0) + 1
        log("WRIST %s bend %.0f deg (was %.0f) mode %s", side, bend, math.deg(cur), tostring(P.curMode))
    end
end
P.MAX_WRIST, P.MAX_TWIST = 40, 120
P.solveArm = solveArm

-- The palm surface: middle of the palm, pushed out along the palm normal by its thickness.
local function palmPoint(pm, side)
    local b = P.ARMS[side]
    local H, M, I = boneLoc(pm, b[3]), boneLoc(pm, b[4]), boneLoc(pm, b[5])
    local f = norm(vsub(M, H))
    if not f then return nil end
    local n = norm(vcross(vsub(I, M), f))
    if not n then return nil end
    n = vmul(n, P.PALM_SIGN[side])
    return vadd(vadd(vmul(H, 0.4), vmul(M, 0.6)), vmul(n, P.PALM_SURFACE))
end
P.PALM_SURFACE = 1.8
P.THIGH_R, P.TORSO_W, P.TORSO_D = 10, 17, 14
-- Moves the held item so its contact points sit on the palms (closed loop: measured after the IK,
-- so wrist clamps and arm reach limits can't leave the item floating above the hand).
local function fitContact(p, pm)
    local ct = p.contact
    if not (ct and p.prop and p.prop:IsValid()) then return end
    local sum, n = { X = 0, Y = 0, Z = 0 }, 0
    local D = p.chestD or { X = 0, Y = 0, Z = 0 } -- crouch: the item rides down with the chest
    for side, pt in pairs(ct.pts) do
        local palm = palmPoint(pm, side)
        if palm then sum = vadd(sum, vsub(palm, vadd(pt, D))); n = n + 1 end
    end
    if n == 0 then return end
    local d = vmul(sum, 1 / n)
    if ct.mode == "under" then d = { X = 0, Y = 0, Z = d.Z } end -- two hands: only the height
    if ct.mode == "sides" then d = { X = 0, Y = 0, Z = d.Z } end   -- squeezed between the palms: only the height
    local m = vlen(d)
    if not p.contactLogged and m < 0.3 then
        p.contactLogged = true
        log("contact %s: palm on item (moved %.1f cm in total)", ct.mode, vlen(vsub(ct.off, ct.off0 or ct.off)))
    end
    if m < 0.3 then return end
    ct.off0 = ct.off0 or { X = ct.off.X, Y = ct.off.Y, Z = ct.off.Z }
    if m > 4 then d = vmul(d, 4 / m) end
    ct.off = vadd(ct.off, d)
    if vlen(vsub(ct.off, ct.off0)) > 20 then ct.off = vsub(ct.off, d); return end -- never run away
    for side, pt in pairs(ct.pts) do ct.pts[side] = vadd(pt, d) end
    pcall(function() p.prop.StaticMeshComponent:K2_SetRelativeLocation(vadd(ct.off, D), false, {}, true) end)
end

-- Crouched, a free arm puts its hand on the knee (shin bone origin), blended in with the crouch.
function P.restOnKnee(pm, side, leg, w)
    local b = P.ARMS[side]
    local K = boneLoc(pm, leg)
    local out = side == "R" and -1 or 1 -- right is -X
    local T = { X = K.X + out * 3, Y = K.Y + 7, Z = K.Z + 6 }
    local H = boneLoc(pm, b[3])
    T = vadd(H, vmul(vsub(T, H), math.min(1, w)))
    solveArm(pm, side, T, { X = 0, Y = 0.7, Z = -1 }, { X = 0, Y = 0, Z = -1 })
end

-- Fingers (this skeleton has Thumb, Index and Middle chains, 4 bones each): curled around a handle,
-- softer for a pinch, straight for a flat palm. Curl turns each joint toward the palm normal.
P.FINGERS = {
    grip  = { Index = { 60, 70, 45 }, Middle = { 65, 75, 45 }, Thumb = { 20, 30, 25 } },
    pinch = { Index = { 40, 45, 30 }, Middle = { 50, 55, 35 }, Thumb = { 30, 35, 25 } },
}
P.FINGER_MODE = { handle = "grip", pinch_top = "pinch", palm = "flat", under = "flat", sides = "flat", side = "grip" }
local function palmFrame(pm, side)
    local b = P.ARMS[side]
    local H, M, I = boneLoc(pm, b[3]), boneLoc(pm, b[4]), boneLoc(pm, b[5])
    local f = norm(vsub(M, H))
    if not f then return nil end
    local n = norm(vcross(vsub(I, M), f))
    if not n then return nil end
    return f, vmul(n, P.PALM_SIGN[side])
end
-- ---------------------------------------------------------------------------------------------
-- Finger contact: for grips that touch a face of the item (side, sides, under, palm) each finger is
-- curled joint by joint until its next segment would enter the item's box (inflated by the glove's
-- finger radius), the way VR grab systems conform fingers to a collider (per-joint overlap tests).
-- Solved once per held item (cached angles, re-solved after the item settles or the hand moves),
-- then applied every frame on top of the straightened fingers.
P.FINGER_R, P.CURL_STEP = 1.3, 5
P.CURL_MAX = { Index = { 95, 100, 80 }, Middle = { 95, 100, 80 }, Thumb = { 55, 60, 50 } }
P.CONTACT_MODES = { side = true, sides = true, under = true, palm = true }
local function qrotL(q, v)
    local tx = 2 * (q.Y * v.Z - q.Z * v.Y)
    local ty = 2 * (q.Z * v.X - q.X * v.Z)
    local tz = 2 * (q.X * v.Y - q.Y * v.X)
    return { X = v.X + q.W * tx + (q.Y * tz - q.Z * ty), Y = v.Y + q.W * ty + (q.Z * tx - q.X * tz),
             Z = v.Z + q.W * tz + (q.X * ty - q.Y * tx) }
end
local function rotAbout(pt, J, ax, ang) return vadd(J, qrotL(axisAngle(ax, ang), vsub(pt, J))) end
-- how far a component-space point (sphere of radius r) is inside the held item's box; <= 0 = outside
function P.itemDepth(p, pt, r)
    local b = p.itemBox
    if not b then return -1 end
    local off = (p.contact and p.contact.off) or p.itemOff or { X = 0, Y = 0, Z = 0 }
    local v = vsub(pt, vadd(off, p.chestD or { X = 0, Y = 0, Z = 0 }))
    v = qrotL({ X = -b.hq.X, Y = -b.hq.Y, Z = -b.hq.Z, W = b.hq.W }, v)
    local d = math.huge
    for _, k in ipairs({ "X", "Y", "Z" }) do
        local inK = math.min(v[k] / b.s - b.mn[k], b.mx[k] - v[k] / b.s) * b.s + (r or 0)
        if inK < d then d = inK end
    end
    return d
end
local function fingerBones(pre, finger) local t = {}; for j = 1, 4 do t[j] = pre .. "Hand" .. finger .. j end; return t end
-- curl angles (deg) for one straightened finger: largest per-joint curl that keeps the segments outside the item
local function solveFinger(pm, p, bones, n, maxA, maxBack)
    local J = {}
    for j = 1, 4 do J[j] = boneLoc(pm, bones[j]) end
    local fd = norm(vsub(J[2], J[1]))
    local ax = fd and norm(vcross(fd, n))
    if not ax then return nil end
    local function hits(pts, from)
        for k = from, 4 do
            if P.itemDepth(p, pts[k], P.FINGER_R) > 0 then return true end
            if k > from and P.itemDepth(p, vmul(vadd(pts[k], pts[k - 1]), 0.5), P.FINGER_R) > 0 then return true end
        end
        return false
    end
    local out, pts = {}, { J[1], J[2], J[3], J[4] }
    for j = 1, 3 do
        local best, a = 0, 0
        local trial
        -- already through the item straight? open the joint backwards first (30 deg, the thumb 85)
        if hits(pts, j + 1) then
            for back = -P.CURL_STEP, -(maxBack or 30), -P.CURL_STEP do
                trial = {}
                for k = 1, 4 do trial[k] = k > j and rotAbout(pts[k], pts[j], ax, math.rad(back)) or pts[k] end
                if not hits(trial, j + 1) then best = back; break end
            end
        else
            while a + P.CURL_STEP <= maxA[j] do
                a = a + P.CURL_STEP
                trial = {}
                for k = 1, 4 do trial[k] = k > j and rotAbout(pts[k], pts[j], ax, math.rad(a)) or pts[k] end
                if hits(trial, j + 1) then break end
                best = a
            end
        end
        for k = j + 1, 4 do pts[k] = rotAbout(pts[k], pts[j], ax, math.rad(best)) end
        out[j] = best
    end
    return out
end
function P.fingers(pm, p, ik)
    if not ik then return end
    local fmode = P.FINGER_MODE[p.ikMode or ""]
    if not fmode then return end
    local contact = P.CONTACT_MODES[p.ikMode or ""] and p.itemBox ~= nil
    -- (re)solve once the item has settled on the palms (fitContact moves it for a few frames)
    p.fingerTicks = (p.fingerTicks or 0) + 1
    if contact and (p.fingerTicks == 3 or p.fingerTicks == 10) then p.curl = {} end
    for side in pairs(ik) do
        local pre = side == "R" and "Right" or "Left"
        local f, n = palmFrame(pm, side)
        if f and n then
            for _, finger in ipairs({ "Index", "Middle", "Thumb" }) do
                local bones = fingerBones(pre, finger)
                if contact or fmode == "flat" then
                    -- straighten along the hand first (the thumb keeps its own spread)
                    if finger ~= "Thumb" then for j = 1, 3 do aimBone(pm, bones[j], bones[j + 1], f) end end
                end
                local ang
                if contact and p.curl then
                    p.curl[side] = p.curl[side] or {}
                    if p.curl[side][finger] == nil then
                        p.curl[side][finger] = solveFinger(pm, p, bones, n, P.CURL_MAX[finger], finger == "Thumb" and 85 or 30) or false
                    end
                    ang = p.curl[side][finger] or nil
                elseif not contact and fmode ~= "flat" then
                    ang = P.FINGERS[fmode][finger]
                end
                if ang then
                    for j = 1, 3 do
                        if ang[j] ~= 0 then
                            local A, B = boneLoc(pm, bones[j]), boneLoc(pm, bones[j + 1])
                            local fd = norm(vsub(B, A))
                            local ax = fd and norm(vcross(fd, n))
                            if ax then turnBone(pm, bones[j], axisAngle(ax, math.rad(ang[j]))) end
                        end
                    end
                end
            end
        end
    end
    -- review metric (dev): deepest finger joint inside the item, logged once per held item
    if contact and p.curl and not p.depthLogged and p.fingerTicks >= 12 then
        p.depthLogged = true
        local worst, at = -99, ""
        for side in pairs(ik) do
            local pre = side == "R" and "Right" or "Left"
            for _, finger in ipairs({ "Index", "Middle", "Thumb" }) do
                for j = 2, 4 do
                    local nm = pre .. "Hand" .. finger .. j
                    local d = P.itemDepth(p, boneLoc(pm, nm), P.FINGER_R)
                    if d > worst then worst, at = d, nm end
                end
            end
            local pp = palmPoint(pm, side)
            if pp then
                local d = P.itemDepth(p, pp, 0)
                if d > worst then worst, at = d, pre .. "Palm" end
            end
        end
        log("GRIPCHECK %s depth %.1f cm at %s", tostring(P.curMode), worst, at)
    end
end

-- held item actors are hidden while the puppet is hidden or its body hasn't been shown yet
function P.heldHidden(p) return not p.visible or p.camInside or (p.pose ~= nil and not p.poseShown) end
function P.showHeld(p)
    local hide = P.heldHidden(p)
    for _, a in ipairs({ p.prop, table.unpack(p.parts or {}) }) do
        if a and a:IsValid() then pcall(function() a:SetActorHiddenInGame(hide) end) end
    end
end

-- Crouch (no crouch clip ships with the game: pak-list has none, so it is procedural): the hips drop
-- and move back a little, the spine leans forward, and each leg is solved as a two-bone chain so the
-- feet stay exactly where the walk pose put them, knees bent forward. w = 0..1 blend weight.
-- Returns how far the chest (Spine2) moved, so held items and hand targets can follow it.
P.CROUCH_DROP, P.CROUCH_BACK, P.CROUCH_LEAN = 40, 5, 12 -- cm, cm, degrees
P.LEGS = { L = { "LeftUpLeg", "LeftLeg", "LeftFoot" }, R = { "RightUpLeg", "RightLeg", "RightFoot" } }
P.KNEE_POLE = { L = { X = 0.25, Y = 1, Z = 0 }, R = { X = -0.25, Y = 1, Z = 0 } } -- forward (+Y), a bit outward
local function crouchPose(pm, w)
    local feet, footRot = {}, {}
    for side, b in pairs(P.LEGS) do
        feet[side] = boneLoc(pm, b[3])
        footRot[side] = pm:GetBoneRotationByName(FName(b[3]), 1)
    end
    local chest0 = boneLoc(pm, "Spine2")
    local hips = boneLoc(pm, "Hips")
    pm:SetBoneLocationByName(FName("Hips"),
        { X = hips.X, Y = hips.Y - P.CROUCH_BACK * w, Z = hips.Z - P.CROUCH_DROP * w }, 1)
    -- lean forward: the mesh faces +Y, so forward is a negative turn about X (the look pitch uses +X for up)
    local a = -math.rad(P.CROUCH_LEAN * w) / 2
    local armRot = {}
    for _, bn in ipairs({ "LeftArm", "RightArm" }) do armRot[bn] = pm:GetBoneRotationByName(FName(bn), 1) end
    local cur = pm:GetBoneRotationByName(FName("Spine"), 1)
    local d = { X = 0, Y = 0, Z = 0, W = math.cos(a) }
    d[P.LOOK_AXIS] = math.sin(a) * P.LOOK_SIGN
    pm:SetBoneRotationByName(FName("Spine"), q2r(P.qmul(d, P.rotQuat({ Pitch = cur.Pitch, Yaw = cur.Yaw, Roll = cur.Roll }))), 1)
    -- arms keep hanging straight down instead of swinging forward with the lean
    for bn, r in pairs(armRot) do pm:SetBoneRotationByName(FName(bn), { Pitch = r.Pitch, Yaw = r.Yaw, Roll = r.Roll }, 1) end
    for side, b in pairs(P.LEGS) do
        local S, E, H, T = boneLoc(pm, b[1]), boneLoc(pm, b[2]), boneLoc(pm, b[3]), feet[side]
        local L1, L2 = vlen(vsub(E, S)), vlen(vsub(H, E))
        local st = vsub(T, S)
        local dist = vlen(st)
        if dist > 1e-3 and L1 > 1 and L2 > 1 then
            local u = vmul(st, 1 / dist)
            dist = math.max(math.abs(L1 - L2) + 1, math.min(dist, L1 + L2 - 0.1))
            local ca = (L1 * L1 - L2 * L2 + dist * dist) / (2 * dist)
            local h = math.sqrt(math.max(0, L1 * L1 - ca * ca))
            local pole = P.KNEE_POLE[side]
            local pp = norm(vsub(pole, vmul(u, vdot(pole, u)))) or { X = 0, Y = 1, Z = 0 }
            local K = vadd(vadd(S, vmul(u, ca)), vmul(pp, h))
            aimBone(pm, b[1], b[2], vsub(K, S))
            aimBone(pm, b[2], b[3], vsub(T, boneLoc(pm, b[2])))
            -- the foot keeps its animated orientation (flat on the floor), toes follow as its child
            local r = footRot[side]
            pm:SetBoneRotationByName(FName(b[3]), { Pitch = r.Pitch, Yaw = r.Yaw, Roll = r.Roll }, 1)
        end
    end
    return vsub(boneLoc(pm, "Spine2"), chest0)
end
P.crouchPose = crouchPose

-- Held item placement relative to the body, shifted by the crouch's chest offset (D).
local function shiftHeld(p, D)
    local base = (p.contact and p.contact.off) or p.itemOff
    if not (base and p.prop and p.prop:IsValid()) then return end
    local key = string.format("%.1f %.1f %.1f %.1f %.1f %.1f", D.X, D.Y, D.Z, base.X, base.Y, base.Z)
    if key == p.shiftKey then return end
    p.shiftKey = key
    pcall(function() p.prop.StaticMeshComponent:K2_SetRelativeLocation(vadd(base, D), false, {}, true) end)
end

local function updatePose(p)
    local pm, src = p.pose, p.actor.SkeletalMeshComponent
    if not (pm and pm:IsValid() and src and src:IsValid()) then return end
    pm:CopyPoseFromSkeletalComponent(src)
    if not p.poseShown then
        -- show the body only once the source has animated for a few ticks (its first frames are the
        -- reference T-pose); the held item stays hidden with it
        p.poseTicks = (p.poseTicks or 0) + 1
        if p.poseTicks >= 4 then
            p.poseShown = true
            pcall(function() pm:SetVisibility(true, true) end)
            P.showHeld(p)
        end
    end
    local holding = p.prop and p.prop:IsValid()
    local ik = holding and p.ik
    -- crouch first (legs, hips, lean); everything above the waist then works from the lowered chest
    local D = { X = 0, Y = 0, Z = 0 }
    local cw = p.crouchW or 0
    if cw > 0.001 then D = crouchPose(pm, cw * cw * (3 - 2 * cw)) end -- smoothstep
    if holding and (cw > 0.001 or p.crouchShifted) then shiftHeld(p, D) end
    p.crouchShifted = cw > 0.001
    p.chestD = D
    local function arms()
        if ik then
            for side, tg in pairs(ik) do solveArm(pm, side, vadd(tg.T, D), tg.fd, tg.nd) end
            fitContact(p, pm)
        end
        -- crouched: a free arm rests its hand on the knee instead of hanging to the floor
        if cw > 0.05 then
            for side, legs in pairs({ R = "RightLeg", L = "LeftLeg" }) do
                if not (ik and ik[side]) then
                    pcall(P.restOnKnee, pm, side, legs, cw)
                end
            end
        end
        pcall(P.fingers, pm, p, ik)
    end
    if holding and not ik and P.ARM_PROCEDURAL and not p.holdMontage then
        for _, a in ipairs(P.POSES[p.armPose or ""] or P.ARM) do aimBone(pm, a[1], a[2], a[3]) end
    end
    local pitch = math.max(P.LOOK_DOWN_MAX, math.min(P.LOOK_UP_MAX, p.pitch or 0)) * P.LOOK_SIGN
    if math.abs(pitch) < 0.5 then
        arms()
        return
    end
    -- the arms hang from Spine2: keep their component-space angle so bending the spine doesn't
    -- swing them (the holding arm does follow the chest, so the item tilts with the look)
    local keep = {}
    if not (ik and ik.L) then keep[#keep + 1] = "LeftArm" end
    if not holding then keep[#keep + 1] = "RightArm" end
    local saved = {}
    for _, bn in ipairs(keep) do saved[bn] = pm:GetBoneRotationByName(FName(bn), 1) end
    for _, b in ipairs(LOOK_BONES) do
        local name = FName(b[1])
        local cur = pm:GetBoneRotationByName(name, 1) -- component space
        local a = math.rad(pitch * b[2]) / 2
        local d = { X = 0, Y = 0, Z = 0, W = math.cos(a) }
        d[P.LOOK_AXIS] = math.sin(a)
        local nq = P.qmul(d, P.rotQuat({ Pitch = cur.Pitch, Yaw = cur.Yaw, Roll = cur.Roll }))
        pm:SetBoneRotationByName(name, q2r(nq), 1)
    end
    for bn, r in pairs(saved) do
        pm:SetBoneRotationByName(FName(bn), { Pitch = r.Pitch, Yaw = r.Yaw, Roll = r.Roll }, 1)
    end
    arms()
end

local function dress(actor)
    local comp = actor.SkeletalMeshComponent
    if not (comp and comp:IsValid()) then return end
    local mesh, bs = load(MESH), load(BLEND)
    if mesh then
        if not pcall(function() comp:SetSkeletalMeshAsset(mesh) end) then
            pcall(function() comp:SetSkeletalMesh(mesh, true) end)
        end
    else log("puppet mesh not found") end
    -- Preferred: the NPCs' own anim BP. Its graph is WalkBlendSpace(Right, Forward) -> "DefaultSlot",
    -- layered from Spine1 up with an "UpperBody" slot (names read from the cooked asset), so a hold
    -- pose can play on the arms while the legs keep walking. It only reads velocity when it has a
    -- pawn owner (TryGetPawnOwner -> IsValid), so on a puppet we write Right/Forward ourselves.
    local abp = load(ANIM)
    if abp and not P.noAbp then
        local ok, aerr = pcall(function()
            comp:SetAnimationMode(0, true) -- anim blueprint
            comp:SetAnimInstanceClass(abp)
        end)
        -- the instance may only appear on the next tick; the tick checks its class and falls back
        if ok then
            if bs then readAxes(bs) end
            pcall(function()
                comp:SetVisibility(true, true)
                comp:SetCollisionEnabled(0)
                comp.bEnableUpdateRateOptimizations = false
            end)
            log("puppet uses CharacterAnimBP (upper-body slot available)")
            return true
        end
        log("CharacterAnimBP not usable on puppet (%s), falling back to single-node walk", tostring(aerr))
    end
    if bs then
        readAxes(bs)
        pcall(function() comp:SetAnimationMode(1, true) end) -- single node
        pcall(function() comp:PlayAnimation(bs, true) end)
    else
        local anim = load(ANIM)
        if anim then pcall(function() comp:SetAnimInstanceClass(anim) end) end
    end
    pcall(function()
        comp:SetVisibility(true, true)
        comp:SetCollisionEnabled(0)
        comp.bEnableUpdateRateOptimizations = false -- keep animating when small on screen
    end)
end

-- Line trace on the Visibility channel. Returns hit (bool) and the hit table (filled by
-- UE4SS as an out param), or nil if the call isn't available.
local traceBroken = false
local function trace(from, to, ignore)
    if traceBroken then return nil end
    local hit, out = nil, {}
    local ok, err = pcall(function()
        hit = Core.ksl():LineTraceSingle(Core.playerController(), from, to, 0, false, ignore or {}, 0, out, true,
            { R = 1, G = 0, B = 0, A = 1 }, { R = 0, G = 1, B = 0, A = 1 }, 0)
    end)
    if not ok then traceBroken = true; log("line trace unavailable: %s", tostring(err)); return nil end
    return hit, out
end

local function hitZ(out)
    local z
    pcall(function() z = out.ImpactPoint.Z end)
    if z == nil then pcall(function() z = out.Location.Z end) end
    return tonumber(z)
end

-- Floating name tag above the puppet.
local function makeTag(name, x, y, z)
    local cls = StaticFindObject("/Script/Engine.TextRenderActor")
    local gps, pc = Core.gameplayStatics(), Core.playerController()
    local tag = gps:BeginDeferredActorSpawnFromClass(pc, cls, transform(x, y, z + TAG_HEIGHT, 0), 1, nil, 0)
    if not (tag and tag:IsValid()) then return nil end
    gps:FinishSpawningActor(tag, transform(x, y, z + TAG_HEIGHT, 0), 0)
    pcall(function()
        local tr = tag.TextRender
        tr:SetText(FText(name))
        tr:SetHorizontalAlignment(1) -- center
        tr:SetVerticalAlignment(2)   -- text bottom sits on the anchor
        tr:SetWorldSize(16)
        tr:SetTextRenderColor({ R = 140, G = 220, B = 90, A = 255 })
        tr:SetCastShadow(false)
    end)
    pcall(function() tag:SetActorEnableCollision(false) end)
    return tag
end

-- ---------------------------------------------------------------------------------------------
-- Held items. The sender describes its held actor as every visible StaticMeshComponent with its
-- transform relative to the actor (actor scale left out) and its material overrides (the baggie's
-- weed colour is a MaterialInstanceDynamic: parent material + vector params). The receiver
-- rebuilds the item from plain StaticMeshActors under one root in the right hand: no gameplay
-- class is spawned, so nothing can touch money, inventory or the save.
--   "v2#<ItemClass>#<part>;<part>..."   part = mesh|x,y,z|qx,qy,qz,qw|sx,sy,sz|<mat>!<mat>
--   mat = slot:path  or  slot:parentPath:Param=r,g,b,a:Param2=...   (MID)
-- A plain mesh path (old senders) still works.
local function forEach(arr, fn) -- UE4SS gives TArrays from properties but plain tables from some calls
    if type(arr) == "table" then for i, v in ipairs(arr) do fn(i, v) end return end
    Core.forEach(arr, function(i, e) fn(i, e:get()) end)
end
P.forEach = forEach
-- All scene components of an actor: its root plus the Blueprint-made and instance components
-- (TArray properties, which UE4SS iterates reliably; K2_GetComponentsByClass returns wrappers).
local function actorComponents(a)
    local list, seen = {}, {}
    local function add(c)
        pcall(function()
            if c and c:IsValid() then
                local k = c:GetAddress()
                if not seen[k] then seen[k] = true; list[#list + 1] = c end
            end
        end)
    end
    pcall(function() add(a.RootComponent) end)
    for _, prop in ipairs({ "BlueprintCreatedComponents", "InstanceComponents" }) do
        pcall(function() Core.forEach(a[prop], function(_, e) add(e:get()) end) end)
    end
    return list
end
P.actorComponents = actorComponents
local function rotQuat(r) -- FRotator (deg) -> quat, same formula as FRotator::Quaternion
    local d = math.pi / 360
    local sp, cp = math.sin(r.Pitch * d), math.cos(r.Pitch * d)
    local sy, cy = math.sin(r.Yaw * d), math.cos(r.Yaw * d)
    local sr, cr = math.sin(r.Roll * d), math.cos(r.Roll * d)
    return { X = cr * sp * sy - sr * cp * cy, Y = -cr * sp * cy - sr * cp * sy,
             Z = cr * cp * sy - sr * sp * cy, W = cr * cp * cy + sr * sp * sy }
end
local function qmul(a, b)
    return { X = a.W * b.X + a.X * b.W + a.Y * b.Z - a.Z * b.Y, Y = a.W * b.Y - a.X * b.Z + a.Y * b.W + a.Z * b.X,
             Z = a.W * b.Z + a.X * b.Y - a.Y * b.X + a.Z * b.W, W = a.W * b.W - a.X * b.X - a.Y * b.Y - a.Z * b.Z }
end
local function qinv(q) return { X = -q.X, Y = -q.Y, Z = -q.Z, W = q.W } end
P.qmul, P.rotQuat = qmul, rotQuat
local function qrot(q, v)
    local tx = 2 * (q.Y * v.Z - q.Z * v.Y)
    local ty = 2 * (q.Z * v.X - q.X * v.Z)
    local tz = 2 * (q.X * v.Y - q.Y * v.X)
    return { X = v.X + q.W * tx + (q.Y * tz - q.Z * ty), Y = v.Y + q.W * ty + (q.Z * tx - q.X * tz),
             Z = v.Z + q.W * tz + (q.X * ty - q.Y * tx) }
end
local function vec(v) return { X = v.X, Y = v.Y, Z = v.Z } end
local function rot(r) return { Pitch = r.Pitch, Yaw = r.Yaw, Roll = r.Roll } end
local function pathName(o) return Core.ksl():GetPathName(o):ToString() end
local function num(x) local s = string.format("%.3f", x):gsub("0+$", ""):gsub("%.$", ""); return s == "-0" and "0" or s end

-- Sender side (called from main.lua): description string of the actor in my hands, "" if none.
-- Building items (Object_base_C and its wall variant) are only "held" while the player places them:
-- the held actor IS the game's green placement ghost, so the partner sees empty hands instead.
local PLACEABLE = { Object_base_C = true, Object_WallItem_Base_C = true }
function P.isPlacing(actor)
    local placing = false
    pcall(function()
        local c = actor:GetClass()
        for _ = 1, 16 do
            if not (c and c:IsValid()) then break end
            if PLACEABLE[c:GetFName():ToString()] then placing = true; break end
            c = c:GetSuperStruct()
        end
    end)
    return placing
end
local function ghostMaterial(c)
    local ghost = false
    pcall(function()
        for i = 0, math.min(c:GetNumMaterials(), 8) - 1 do
            local m = c:GetMaterial(i)
            local nm = (m and m:IsValid()) and m:GetFullName() or ""
            if nm:find("Placement") or nm:find("Ghost") or nm:find("Hologram") then ghost = true; break end
        end
    end)
    return ghost
end

-- ghost = true (world.lua's placement ghost): the placing object itself, every mesh part, no materials
function P.describeHeld(actor, ghost)
    if not (actor and actor:IsValid()) then return "" end
    if not ghost and P.isPlacing(actor) then return "" end
    local aLoc, aQ = vec(actor:K2_GetActorLocation()), rotQuat(rot(actor:K2_GetActorRotation()))
    local iaQ = qinv(aQ)
    local parts = {}
    local comps = actorComponents(actor)
    forEach(comps, function(_, c)
        pcall(function()
            if not (c and c:IsValid() and c:IsVisible() and not c.bHiddenInGame) then return end
            local sm = c.StaticMesh
            if not (sm and sm:IsValid()) then return end
            -- skip the game's icon / label planes (not the item's body)
            local smName = sm:GetFName():ToString()
            if smName:find("Icon") or smName:find("Plane") or smName:find("Preview") then return end
            if not ghost and ghostMaterial(c) then return end -- a placement preview, never the real item
            local thin = false
            pcall(function()
                local bb, sc = sm:GetBoundingBox(), c:K2_GetComponentScale()
                local dx, dy, dz = (bb.Max.X - bb.Min.X) * math.abs(sc.X), (bb.Max.Y - bb.Min.Y) * math.abs(sc.Y), (bb.Max.Z - bb.Min.Z) * math.abs(sc.Z)
                thin = math.min(dx, dy, dz) < 0.3
            end)
            if thin then return end
            local l = vec(c:K2_GetComponentLocation())
            local rel = qrot(iaQ, { X = l.X - aLoc.X, Y = l.Y - aLoc.Y, Z = l.Z - aLoc.Z })
            local q = qmul(iaQ, rotQuat(rot(c:K2_GetComponentRotation())))
            local s = vec(c:K2_GetComponentScale())
            local mats = {}
            local n = 0
            if not ghost then pcall(function() n = c:GetNumMaterials() end) end
            for i = 0, math.min(n, 8) - 1 do
                pcall(function()
                    local m = c:GetMaterial(i)
                    if not (m and m:IsValid()) then return end
                    local base = sm:GetMaterial(i)
                    if base and base:IsValid() and base:GetAddress() == m:GetAddress() then return end
                    if m:GetClass():GetFName():ToString() == "MaterialInstanceDynamic" then
                        local spec = { i .. ":" .. pathName(m.Parent) }
                        pcall(function()
                            Core.forEach(m.VectorParameterValues, function(_, pv)
                                local v = pv:get()
                                local c4 = v.ParameterValue
                                spec[#spec + 1] = string.format("%s=%s,%s,%s,%s", v.ParameterInfo.Name:ToString(),
                                    num(c4.R), num(c4.G), num(c4.B), num(c4.A))
                            end)
                        end)
                        -- scalar params too (e.g. how full the bag / box is drawn); sent as "s.Name=v"
                        pcall(function()
                            Core.forEach(m.ScalarParameterValues, function(_, pv)
                                local v = pv:get()
                                spec[#spec + 1] = string.format("s.%s=%s", v.ParameterInfo.Name:ToString(), num(v.ParameterValue))
                            end)
                        end)
                        mats[#mats + 1] = table.concat(spec, ":")
                    else
                        mats[#mats + 1] = i .. ":" .. pathName(m)
                    end
                end)
            end
            -- per-instance custom primitive data (materials can read it; not a material parameter)
            local cpd = {}
            pcall(function()
                Core.forEach(c.CustomPrimitiveData.Data, function(_, e) cpd[#cpd + 1] = num(e:get()) end)
            end)
            if #cpd > 0 then mats[#mats + 1] = "cpd:" .. table.concat(cpd, ",") end
            -- instanced meshes (the bags in a baggie box): one part per instance, so the box in the partner's
            -- hands is as full as the real one (it showed one bag: the component's own transform only)
            local ni = 0
            pcall(function() ni = c:GetInstanceCount() or 0 end)
            if type(ni) == "number" and ni > 0 then
                local added = 0
                for i = 0, math.min(ni, 24) - 1 do
                    pcall(function()
                        local xf = {}
                        c:GetInstanceTransform(i, xf, true)
                        local tr, rq, sc = xf.Translation, xf.Rotation, xf.Scale3D
                        if not (tr and rq and sc) then return end
                        local r2 = qrot(iaQ, { X = tr.X - aLoc.X, Y = tr.Y - aLoc.Y, Z = tr.Z - aLoc.Z })
                        local q2 = qmul(iaQ, { X = rq.X, Y = rq.Y, Z = rq.Z, W = rq.W })
                        parts[#parts + 1] = table.concat({ pathName(sm),
                            num(r2.X) .. "," .. num(r2.Y) .. "," .. num(r2.Z),
                            num(q2.X) .. "," .. num(q2.Y) .. "," .. num(q2.Z) .. "," .. num(q2.W),
                            num(sc.X) .. "," .. num(sc.Y) .. "," .. num(sc.Z), table.concat(mats, "!") }, "|")
                        added = added + 1
                    end)
                end
                if added > 0 then return end
            end
            parts[#parts + 1] = table.concat({ pathName(sm),
                num(rel.X) .. "," .. num(rel.Y) .. "," .. num(rel.Z),
                num(q.X) .. "," .. num(q.Y) .. "," .. num(q.Z) .. "," .. num(q.W),
                num(s.X) .. "," .. num(s.Y) .. "," .. num(s.Z), table.concat(mats, "!") }, "|")
        end)
    end)
    if #parts == 0 then return "" end
    return "v2#" .. actor:GetClass():GetFName():ToString() .. "#" .. table.concat(parts, ";")
end

-- How each kind of item sits in the right hand (RightHandSocket space). grip = "center" puts the
-- middle of the item's bounds in the hand, "origin" the actor's own pivot (the watering can's
-- pivot is its handle). rot = Pitch/Yaw/Roll applied to the item, off = cm, max = longest side cap.
P.HAND = {
    default = { grip = "center", rot = { 0, 0, 0 }, off = { 0, 0, 0 }, max = 40 },
    { match = "WateringCan", grip = "origin", rot = { 0, 0, 0 }, off = { 0, 0, 0 }, max = 60 },
    { match = "Baggie", grip = "center", rot = { 0, 0, 0 }, off = { 0, 0, 0 }, max = 30 },
    { match = "Seeds", grip = "center", rot = { 0, 0, 0 }, off = { 0, 0, 0 }, max = 25 },
}
-- grips.lua (grip agent's table: item class -> { loc, rot, scale, pose }) wins when present.
local okGrips, Grips = pcall(require, "grips")
if not okGrips then Grips = nil end
local function v3n(t, a, b, c)
    if type(t) ~= "table" then return { 0, 0, 0 } end
    return { tonumber(t[a] or t[1]) or 0, tonumber(t[b] or t[2]) or 0, tonumber(t[c] or t[3]) or 0 }
end
local function gripFor(cls)
    if not Grips then return nil end
    local g
    pcall(function()
        if type(Grips.forClass) == "function" then g = Grips.forClass(cls)
        elseif type(Grips.lookup) == "function" then g = Grips.lookup(cls)
        elseif type(Grips.get) == "function" then g = Grips.get(cls)
        else g = Grips[cls] end
    end)
    if type(g) ~= "table" then return nil end
    local loc = g.loc and (g.loc.X and v3n(g.loc, "X", "Y", "Z") or v3n(g.loc, "x", "y", "z")) or { 0, 0, 0 }
    local rot = g.rot and (g.rot.Pitch and v3n(g.rot, "Pitch", "Yaw", "Roll") or v3n(g.rot, "p", "y", "r")) or { 0, 0, 0 }
    local cat
    pcall(function() if type(Grips.categoryOf) == "function" then cat = Grips.categoryOf(cls) end end)
    -- a dev override (grips_dev.lua) may carry only the socket values: keep the category's hands
    if g.hands == nil and cat then pcall(function() g = setmetatable({ hands = Grips.categories[cat].hands }, { __index = g }) end) end
    return { grip = g.grip or "origin", off = loc, rot = rot, max = tonumber(g.max) or 60, scale = tonumber(g.scale),
             pose = g.pose, hands = g.hands, cat = cat }
end
local function handFor(cls)
    local g = gripFor(cls)
    if g then return g end
    for _, h in ipairs(P.HAND) do if cls:find(h.match, 1, true) then return h end end
    return P.HAND.default
end

local function handComp(p)
    if p.pose and p.pose:IsValid() then return p.pose end
    return p.actor.SkeletalMeshComponent
end

-- How the hands hold an item (grips.lua `hands` field wins): under = both palms up under the
-- bottom, sides = both palms on the left/right faces, handle = right fist at `at` (item-local) or
-- the top, pinch_top = right hand pinching the top centre, palm = right hand flat under it.
P.HANDS_BY_CAT = { baggie = "pinch_top", watering_can = "handle", propane = "handle", tool = "handle",
                   seeds = "palm", small = "palm", weed = "palm", package = "under", baggie_box = "under",
                   big_box = "under", meth_tray = "under" }
-- where the item's anchor goes, component space (mesh faces +Y, right is -X, feet at Z 0)
-- under: bottom face at waist / lower chest; handle and pinch_top: hand hanging at the right side
P.HOLDPT = { under = { 0, 34, 93 }, sides = { 0, 36, 105 }, handle = { -25, 8, 80 }, side = { -15, 30, 92 },
             pinch_top = { -26, 8, 82 }, palm = { -14, 30, 98 } }
P.PALM_LEN, P.PALM_THICK, P.ITEM_YAW, P.CHEST_Y = 7, 2.5, 0, 17
P.PINCH_IN, P.PINCH_UP = 5, 10 -- pinch 5 cm in from the inner top corner; hand bone height above the seam (10: only the finger ends hold the top; 0 put the whole hand over the bag's top third, 2026-12-19)
local function handsMode(cls, hand, size)
    local h = P.devHands or hand.hands
    if type(h) == "string" then return h, {} end
    if type(h) == "table" and h.mode then return h.mode, h end
    local m = hand.cat and P.HANDS_BY_CAT[hand.cat]
    if not m then
        if cls:find("Baggie", 1, true) and not cls:find("Box", 1, true) then m = "pinch_top"
        elseif cls:find("WateringCan", 1, true) then m = "handle"
        elseif cls:find("Seed", 1, true) then m = "palm"
        else m = size > 30 and "under" or "palm" end
    end
    return m, {}
end

local function placeWithHands(p, root, cls, hand, mn, mx, s)
    local V = P.vec
    local mode, opts = handsMode(cls, hand, math.max(mx.X - mn.X, mx.Y - mn.Y, mx.Z - mn.Z) * s)
    if not P.HOLDPT[mode] then return false end
    P.curMode, P.wristWarn = cls .. "/" .. mode, 0
    -- item orientation in BODY space (grips `hands.rot`), not the socket-space `rot`: 0,0,0 = upright,
    -- item X across the body; yaw 90 turns item X forward (spouts, long sides)
    local ir = type(opts.rot) == "table" and opts.rot or { 0, 0, 0 }
    local hq = qmul(rotQuat({ Pitch = 0, Yaw = P.ITEM_YAW, Roll = 0 }),
        rotQuat({ Pitch = ir[1] or 0, Yaw = ir[2] or 0, Roll = ir[3] or 0 }))
    local hoff = type(opts.off) == "table" and opts.off or { 0, 0, 0 }
    local cmn, cmx = { X = 1e9, Y = 1e9, Z = 1e9 }, { X = -1e9, Y = -1e9, Z = -1e9 }
    local corners = {}
    for _, cx in ipairs({ mn.X, mx.X }) do for _, cy in ipairs({ mn.Y, mx.Y }) do for _, cz in ipairs({ mn.Z, mx.Z }) do
        local v = qrot(hq, { X = cx * s, Y = cy * s, Z = cz * s })
        corners[#corners + 1] = v
        for _, k in ipairs({ "X", "Y", "Z" }) do
            if v[k] < cmn[k] then cmn[k] = v[k] end
            if v[k] > cmx[k] then cmx[k] = v[k] end
        end
    end end end
    local c = { X = (cmn.X + cmx.X) / 2, Y = (cmn.Y + cmx.Y) / 2, Z = (cmn.Z + cmx.Z) / 2 }
    log("hands %s rot %s,%s,%s: mesh box (%.1f %.1f %.1f)..(%.1f %.1f %.1f), body-space box (%.1f %.1f %.1f)..(%.1f %.1f %.1f) [X across, Y forward, Z up]",
        P.curMode, tostring(ir[1]), tostring(ir[2]), tostring(ir[3]), mn.X, mn.Y, mn.Z, mx.X, mx.Y, mx.Z,
        cmn.X, cmn.Y, cmn.Z, cmx.X, cmx.Y, cmx.Z)
    -- the item's real lowest region (after its tilt): average of the box corners within 1 cm of the bottom
    local low, nl = { X = 0, Y = 0, Z = 0 }, 0
    for _, v in ipairs(corners) do
        if v.Z <= cmn.Z + 1 then low = { X = low.X + v.X, Y = low.Y + v.Y, Z = low.Z + v.Z }; nl = nl + 1 end
    end
    low = nl > 0 and { X = low.X / nl, Y = low.Y / nl, Z = cmn.Z } or { X = c.X, Y = c.Y, Z = cmn.Z }
    local anchor
    if mode == "palm" then anchor = low
    elseif mode == "under" then anchor = { X = c.X, Y = c.Y, Z = cmn.Z }
    elseif mode == "sides" then anchor = c
    elseif mode == "side" then anchor = { X = cmn.X, Y = c.Y, Z = c.Z + (tonumber(opts.hz) or 0) } -- its right face, palm on it
    elseif mode == "handle" and type(opts.at) == "table" then
        anchor = qrot(hq, { X = (opts.at.x or opts.at[1] or 0) * s, Y = (opts.at.y or opts.at[2] or 0) * s, Z = (opts.at.z or opts.at[3] or 0) * s })
    elseif mode == "pinch_top" then anchor = { X = cmx.X - P.PINCH_IN, Y = c.Y, Z = cmx.Z }
    else anchor = { X = c.X, Y = c.Y, Z = cmx.Z } end
    local hp = P.HOLDPT[mode]
    local off = { X = hp[1] + (hoff[1] or 0) - anchor.X, Y = hp[2] + (hoff[2] or 0) - anchor.Y,
                  Z = hp[3] + (hoff[3] or 0) - anchor.Z }
    -- two-hand items: the near face sits just in front of the chest, not at a fixed distance
    if mode == "under" or mode == "sides" then off.Y = P.CHEST_Y + (hoff[2] or 0) - cmn.Y end
    -- body avoidance: an item carried at the side stays outside the right thigh, one in front stays in front of the torso
    pcall(function()
        local pm0 = p.pose
        local hip, knee = P.boneLoc(pm0, "RightUpLeg"), P.boneLoc(pm0, "RightLeg")
        local R = P.THIGH_R
        local x0, x1, y0, y1, z0, z1 = cmn.X + off.X, cmx.X + off.X, cmn.Y + off.Y, cmx.Y + off.Y, cmn.Z + off.Z, cmx.Z + off.Z
        local lz0, lz1 = math.min(hip.Z, knee.Z) - 8, math.max(hip.Z, knee.Z) + 6
        local ly0, ly1 = math.min(hip.Y, knee.Y) - R, math.max(hip.Y, knee.Y) + R
        local lx0, lx1 = math.min(hip.X, knee.X) - R, math.max(hip.X, knee.X) + R
        if z0 < lz1 and z1 > lz0 and y0 < ly1 and y1 > ly0 and x0 < lx1 and x1 > lx0 and mode == "pinch_top" then
            -- a bag hanging from the fingers clears the thigh by hanging just in front of it: pushed out sideways it
            -- ended up a hand's width outside the fingers (2026-12-19 review), the hand can't follow that far
            local push = ly1 - y0 + 1
            off.Y = off.Y + push
            log("hands %s: %.1f cm forward of the thigh", P.curMode, push)
        elseif z0 < lz1 and z1 > lz0 and y0 < ly1 and y1 > ly0 and x0 < lx1 and x1 > lx0 and mode ~= "under" and mode ~= "sides" then
            local push = x1 - lx0 + 1.5 -- right is -X: move the whole item out past the thigh
            off.X = off.X - push
            log("hands %s: %.1f cm out from the thigh", P.curMode, push)
        end
        local sp = P.boneLoc(pm0, "Spine1")
        if (mode == "palm" or mode == "side") and x1 > sp.X - P.TORSO_W and x0 < sp.X + P.TORSO_W and z0 < sp.Z + 40 and y0 < sp.Y + P.TORSO_D then
            local push = sp.Y + P.TORSO_D - y0 + 1
            off.Y = off.Y + push
            log("hands %s: %.1f cm forward off the torso", P.curMode, push)
        end
    end)
    local function target(surface, fd, nd)
        local f, n = V.norm(fd), V.norm(nd)
        return { T = V.sub(V.sub(surface, V.mul(f, P.PALM_LEN)), V.mul(n, P.PALM_THICK)), fd = f, nd = n }
    end
    local function targets()
        local t = {}
        local A = V.add(anchor, off)
        if mode == "under" then
            local hw = math.max(6, (cmx.X - cmn.X) / 2 * (tonumber(opts.spread) or 1) - 4)
            local z, y = cmn.Z + off.Z, c.Y + off.Y
            t.R = target({ X = c.X + off.X - hw, Y = y, Z = z }, { X = 0, Y = 1, Z = 0 }, { X = 0, Y = 0, Z = 1 })
            t.L = target({ X = c.X + off.X + hw, Y = y, Z = z }, { X = 0, Y = 1, Z = 0 }, { X = 0, Y = 0, Z = 1 })
        elseif mode == "sides" then
            local y, z = c.Y + off.Y + (tonumber(opts.hy) or 0), c.Z + off.Z + (tonumber(opts.hz) or 0) -- hy/hz: hands back/forward, lower/higher than the centre
            t.R = target({ X = cmn.X + off.X, Y = y, Z = z }, { X = 0, Y = 1, Z = 0 }, { X = 1, Y = 0, Z = 0 })
            t.L = target({ X = cmx.X + off.X, Y = y, Z = z }, { X = 0, Y = 1, Z = 0 }, { X = -1, Y = 0, Z = 0 })
        elseif mode == "side" then
            -- one hand on the item's right face, fingers wrapping it front to back (palm toward the item)
            t.R = target(A, { X = 0, Y = 1, Z = 0 }, { X = 1, Y = 0, Z = 0 })
        elseif mode == "handle" then
            -- forearm hanging, wrist straight: fingers down along the arm, palm toward the thigh
            t.R = target(A, { X = 0, Y = 0.15, Z = -1 }, { X = 1, Y = 0, Z = 0 })
        elseif mode == "pinch_top" then
            -- carried by the top corner nearest the body: the hand is just BEHIND the bag (palm
            -- forward, fingers down) so only the fingertips overlap the top ~5 cm, the face stays
            -- visible from the front and the bag hangs outward, clear of the thigh
            local ax = cmx.X - P.PINCH_IN + off.X
            local top = cmx.Z + off.Z
            t.R = { T = { X = ax, Y = cmn.Y + off.Y - P.PALM_THICK, Z = top + P.PINCH_UP },
                    fd = { X = 0, Y = 0, Z = -1 }, nd = { X = 0, Y = 1, Z = 0 } }
        else -- palm
            t.R = target(A, { X = 0, Y = 1, Z = 0 }, { X = 0, Y = 0, Z = 1 })
        end
        return t
    end
    local t = targets()
    -- reach: if a hand can't get there, bring the item toward the chest instead of over-stretching
    local pm, worst, dir = p.pose, 0, nil
    for side, tg in pairs(t) do
        local b = P.ARMS[side]
        local S = V.sub(P.boneLoc(pm, b[1]), p.chestD or { X = 0, Y = 0, Z = 0 }) -- standing shoulder, even mid-crouch
        local L = V.len(V.sub(P.boneLoc(pm, b[2]), P.boneLoc(pm, b[1]))) + V.len(V.sub(P.boneLoc(pm, b[3]), P.boneLoc(pm, b[2])))
        local ex = V.len(V.sub(tg.T, S)) - 0.95 * L
        if L > 10 and ex > worst then worst, dir = ex, V.norm(V.sub(S, tg.T)) end
    end
    if worst > 0 and dir then
        -- two-hand items only slide toward the chest; one-hand items move straight toward the shoulder
        if t.L then off.Y = off.Y - worst else off = V.add(off, V.mul(dir, worst)) end
        t = targets()
    end
    root:K2_AttachToComponent(pm, FName("None"), 2, 2, 2, false)
    root.StaticMeshComponent:K2_SetRelativeTransform({ Translation = off, Rotation = hq, Scale3D = { X = s, Y = s, Z = s } }, false, {}, true)
    p.ik, p.ikMode = t, mode
    p.itemOff, p.shiftKey = off, nil -- crouching shifts the item from here (shiftHeld)
    -- contact: the points on the item the palms must touch (component space); updatePose moves the
    -- item so they sit exactly on the real palm surfaces after the IK and wrist limits
    p.itemBox = { hq = hq, s = s, mn = mn, mx = mx }
    p.curl, p.fingerTicks, p.depthLogged = nil, 0, false
    p.contact = nil
    if mode == "side" then
        p.contact = { mode = mode, off = off, pts = { R = V.add(anchor, off) } }
    elseif mode == "sides" then
        p.contact = { mode = mode, off = off, pts = { R = { X = cmn.X + off.X, Y = t.R.T.Y, Z = t.R.T.Z }, L = { X = cmx.X + off.X, Y = t.L.T.Y, Z = t.L.T.Z } } }
    elseif mode == "palm" then
        p.contact = { mode = mode, off = off, pts = { R = V.add(low, off) } }
    elseif mode == "under" then
        p.contact = { mode = mode, off = off, pts = {
            R = { X = t.R.T.X + t.R.fd.X * P.PALM_LEN, Y = t.R.T.Y + t.R.fd.Y * P.PALM_LEN, Z = cmn.Z + off.Z },
            L = { X = t.L.T.X + t.L.fd.X * P.PALM_LEN, Y = t.L.T.Y + t.L.fd.Y * P.PALM_LEN, Z = cmn.Z + off.Z } } }
    end
    p.contactLogged = false
    return true
end

local function splitNums(s)
    local t = {}
    for x in (s or ""):gmatch("[^,]+") do t[#t + 1] = tonumber(x) or 0 end
    return t
end

local function spawnMeshActor(p)
    local gps, pc = Core.gameplayStatics(), Core.playerController()
    local cls = StaticFindObject("/Script/Engine.StaticMeshActor")
    local t = transform(p.x, p.y, p.z, 0)
    local a = gps:BeginDeferredActorSpawnFromClass(pc, cls, t, 1, nil, 0)
    if not (a and a:IsValid()) then return nil end
    gps:FinishSpawningActor(a, t, 0)
    local smc = a.StaticMeshComponent
    smc:SetMobility(2)
    smc:SetCollisionEnabled(0)
    pcall(function() smc:SetCastShadow(true) end)
    a:SetActorEnableCollision(false)
    return a
end

local function buildItem(p, desc)
    local cls, body = desc:match("^v2#([^#]*)#(.*)$")
    if not body then log("bad held description"); return end
    local hand = handFor(cls)
    p.itemOff, p.shiftKey = nil, nil
    local root = spawnMeshActor(p)
    if not root then return end
    p.prop, p.parts = root, {}
    local mn, mx = { X = 1e9, Y = 1e9, Z = 1e9 }, { X = -1e9, Y = -1e9, Z = -1e9 }
    local built = 0
    for part in body:gmatch("[^;]+") do
        local f = {}
        for x in (part .. "|"):gmatch("([^|]*)|") do f[#f + 1] = x end
        local mesh = load(f[1] or "")
        if mesh then
            local l, q, s = splitNums(f[2]), splitNums(f[3]), splitNums(f[4])
            local loc = { X = l[1] or 0, Y = l[2] or 0, Z = l[3] or 0 }
            local quat = { X = q[1] or 0, Y = q[2] or 0, Z = q[3] or 0, W = q[4] or 1 }
            local sc = { X = s[1] or 1, Y = s[2] or 1, Z = s[3] or 1 }
            local a = spawnMeshActor(p)
            if a then
                local smc = a.StaticMeshComponent
                smc:SetStaticMesh(mesh)
                for m in (f[5] or ""):gmatch("[^!]+") do
                    pcall(function()
                        if m:sub(1, 4) == "cpd:" then
                            local vals = splitNums(m:sub(5))
                            for i, v in ipairs(vals) do smc:SetCustomPrimitiveDataFloat(i - 1, v) end
                            return
                        end
                        local fields = {}
                        for x in m:gmatch("[^:]+") do fields[#fields + 1] = x end
                        local slot, mat = tonumber(fields[1]), load(fields[2] or "")
                        if not (slot and mat) then return end
                        if #fields > 2 then
                            local mid = smc:CreateDynamicMaterialInstance(slot, mat, FName("None"))
                            for k = 3, #fields do
                                local name, vals = fields[k]:match("^([^=]+)=(.*)$")
                                local c = splitNums(vals)
                                if name and name:sub(1, 2) == "s." then
                                    if mid and mid:IsValid() then mid:SetScalarParameterValue(FName(name:sub(3)), c[1] or 0) end
                                elseif name and mid and mid:IsValid() then
                                    mid:SetVectorParameterValue(FName(name), { R = c[1] or 0, G = c[2] or 0, B = c[3] or 0, A = c[4] or 1 })
                                end
                            end
                        else
                            smc:SetMaterial(slot, mat)
                        end
                    end)
                end
                a:K2_AttachToComponent(root.StaticMeshComponent, FName("None"), 2, 2, 2, false)
                smc:K2_SetRelativeTransform({ Translation = loc, Rotation = quat, Scale3D = sc }, false, {}, true)
                p.parts[#p.parts + 1] = a
                built = built + 1
                log("  part %d %s rel loc(%.1f %.1f %.1f) q(%.2f %.2f %.2f %.2f) scale(%.2f %.2f %.2f)", built,
                    tostring(f[1]):match("[^/]+$") or "?", loc.X, loc.Y, loc.Z, quat.X, quat.Y, quat.Z, quat.W, sc.X, sc.Y, sc.Z)
                -- item-space bounds of this part
                pcall(function()
                    local bb = mesh:GetBoundingBox()
                    for _, cx in ipairs({ bb.Min.X, bb.Max.X }) do
                        for _, cy in ipairs({ bb.Min.Y, bb.Max.Y }) do
                            for _, cz in ipairs({ bb.Min.Z, bb.Max.Z }) do
                                local v = qrot(quat, { X = cx * sc.X, Y = cy * sc.Y, Z = cz * sc.Z })
                                for _, k in ipairs({ "X", "Y", "Z" }) do
                                    local w = v[k] + loc[k]
                                    if w < mn[k] then mn[k] = w end
                                    if w > mx[k] then mx[k] = w end
                                end
                            end
                        end
                    end
                end)
            end
        else
            log("held part mesh not found: %s", tostring(f[1]))
        end
    end
    if built == 0 then return end
    -- fit: cap the longest side, put the grip point in the hand
    local size = math.max(mx.X - mn.X, mx.Y - mn.Y, mx.Z - mn.Z)
    local s = 1
    if size > 0 and size < 1e8 and size > hand.max then s = hand.max / size end
    if hand.scale then s = hand.scale end
    P.setArmPose(p, P.devArmPose or hand.pose or "carry_front")
    p.ik = nil
    if p.pose and p.pose:IsValid() and size < 1e8 and not P.noIK then
        local ok, err = pcall(placeWithHands, p, root, cls, hand, mn, mx, s)
        if ok and err ~= false then
            for _, a in ipairs({ root, table.unpack(p.parts) }) do pcall(function() a:SetActorHiddenInGame(P.heldHidden(p)) end) end
            log("held %s: %d part(s), size %.0f cm, scale %.2f, hands %s", cls, built, size, s, tostring(p.ikMode))
            return
        end
        log("hand placement failed (%s), using the hand socket", tostring(err))
        p.ik = nil
    end
    local hq = rotQuat({ Pitch = hand.rot[1], Yaw = hand.rot[2], Roll = hand.rot[3] })
    local g = { X = 0, Y = 0, Z = 0 }
    if hand.grip == "center" and size < 1e8 then g = { X = (mn.X + mx.X) / 2, Y = (mn.Y + mx.Y) / 2, Z = (mn.Z + mx.Z) / 2 } end
    local gr = qrot(hq, { X = g.X * s, Y = g.Y * s, Z = g.Z * s })
    local t = { Translation = { X = hand.off[1] - gr.X, Y = hand.off[2] - gr.Y, Z = hand.off[3] - gr.Z },
                Rotation = hq, Scale3D = { X = s, Y = s, Z = s } }
    root:K2_AttachToComponent(handComp(p), FName("RightHandSocket"), 2, 2, 2, false)
    root.StaticMeshComponent:K2_SetRelativeTransform(t, false, {}, true)
    for _, a in ipairs({ root, table.unpack(p.parts) }) do pcall(function() a:SetActorHiddenInGame(P.heldHidden(p)) end) end
    log("held %s: %d part(s), size %.0f cm, scale %.2f", cls, built, size, s)
end

-- What the partner holds: a static mesh copied from their held item, in the right hand.
local function setHeld(p, meshPath)
    if meshPath == nil or meshPath == p.held then return end
    if p.heldRetryAt and meshPath ~= "" and os.clock() < p.heldRetryAt then return end -- (a failed build: once a second)
    p.heldRetryAt = nil
    p.held = meshPath
    for _, a in ipairs(p.parts or {}) do if Core.valid(a) then pcall(function() a:K2_DestroyActor() end) end end
    p.parts = nil
    if Core.valid(p.prop) then pcall(function() p.prop:K2_DestroyActor() end) end
    p.prop = nil
    if meshPath == "" then return end
    if meshPath:sub(1, 3) == "v2#" then
        local ok, err = pcall(buildItem, p, meshPath)
        if not ok then log("held item build failed: %s", tostring(err)) end
        -- nothing built (puppet or meshes not ready yet, e.g. right after a join): forget it, so the next update
        -- (held is re-sent every 2 s) tries again. It used to stay invisible until the item changed.
        if not (Core.valid(p.prop) or (p.parts and #p.parts > 0)) then
            p.held = nil
            p.heldRetryAt = os.clock() + 1
            p.heldFails = (p.heldFails or 0) + 1
            if p.heldFails == 1 or p.heldFails % 20 == 0 then log("held item not built yet (%d tries), retrying", p.heldFails) end
        else
            p.heldFails = 0
        end
        return
    end
    local mesh = load(meshPath)
    if not mesh then log("held mesh not found: %s", meshPath); return end
    pcall(function()
        local gps, pc = Core.gameplayStatics(), Core.playerController()
        local cls = StaticFindObject("/Script/Engine.StaticMeshActor")
        local t = transform(p.x, p.y, p.z, 0)
        local prop = gps:BeginDeferredActorSpawnFromClass(pc, cls, t, 1, nil, 0)
        gps:FinishSpawningActor(prop, t, 0)
        local smc = prop.StaticMeshComponent
        smc:SetMobility(2) -- movable
        smc:SetStaticMesh(mesh)
        smc:SetCollisionEnabled(0)
        prop:SetActorEnableCollision(false)
        -- snap to the hand socket of the puppet (EAttachmentRule.SnapToTarget = 2)
        prop:K2_AttachToComponent(handComp(p), FName("RightHandSocket"), 2, 2, 1, false)
        prop:SetActorHiddenInGame(P.heldHidden(p))
        p.prop = prop
    end)
end

local function dressSingle(actor) P.noAbp = true; dress(actor) end

-- Arms while holding: a shipped clip on the anim BP's "UpperBody" slot (Spine1 and up), so the
-- legs keep the walk blend. at = start time (s), freeze = hold that frame as a still pose.
P.HOLD = { anim = CLIPS .. "HoldingBox.HoldingBox", at = 0, freeze = false, rate = 1 }
local UPPER = "UpperBody"
local function holdPose(p, inst)
    local want = p.prop ~= nil and p.prop:IsValid() and P.HOLD.anim ~= "none"
    local key = want and (P.HOLD.anim .. tostring(P.HOLD.at) .. tostring(P.HOLD.freeze)) or nil
    if key == p.holdKey then return end
    if (p.holdFails or 0) > 3 then return end
    if want then
        local anim = load(P.HOLD.anim)
        if not anim then p.holdFails = 99; log("hold anim missing: %s", P.HOLD.anim); return end
        local ok, m = pcall(function()
            return inst:PlaySlotAnimationAsDynamicMontage(anim, FName(UPPER), 0.25, 0.25, P.HOLD.rate, 100000, -1, P.HOLD.at or 0)
        end)
        if not ok then p.holdFails = (p.holdFails or 0) + 1; log("hold pose failed: %s", tostring(m)); return end
        if P.HOLD.freeze and m and m:IsValid() then pcall(function() inst:Montage_Pause(m) end) end
        p.holdMontage = m
        log("hold pose on: %s", P.HOLD.anim)
    else
        pcall(function() inst:StopSlotAnimation(0.25, FName(UPPER)) end)
        p.holdMontage = nil
    end
    p.holdKey = key
end

-- ---------------------------------------------------------------------------------------------
-- NPC looks. The game's NPCs (dealers, police, goons, customers) are modular characters: several
-- skeletal meshes on the shared Mixamo skeleton, with per-NPC material instances (random colours).
-- P.describeNpc(actor) = "n1#" .. parts joined by ";", part = skeletalMeshPath|mat!mat (same material
-- encoding as held items). The receiver puts part 1 on the puppet body and adds the others as
-- skeletal meshes that follow the body's pose (leader pose).
local function matSpec(i, m, base)
    if not (m and m:IsValid()) then return nil end
    if base and base:IsValid() and base:GetAddress() == m:GetAddress() then return nil end
    if m:GetClass():GetFName():ToString() == "MaterialInstanceDynamic" then
        local spec = { i .. ":" .. pathName(m.Parent) }
        pcall(function() Core.forEach(m.VectorParameterValues, function(_, pv) local v = pv:get(); local c4 = v.ParameterValue
            spec[#spec + 1] = string.format("%s=%s,%s,%s,%s", v.ParameterInfo.Name:ToString(), num(c4.R), num(c4.G), num(c4.B), num(c4.A)) end) end)
        pcall(function() Core.forEach(m.ScalarParameterValues, function(_, pv) local v = pv:get()
            spec[#spec + 1] = string.format("s.%s=%s", v.ParameterInfo.Name:ToString(), num(v.ParameterValue)) end) end)
        return table.concat(spec, ":")
    end
    return i .. ":" .. pathName(m)
end
local function applyMats(comp, list)
    for m in (list or ""):gmatch("[^!]+") do
        pcall(function()
            local fields = {}
            for x in m:gmatch("[^:]+") do fields[#fields + 1] = x end
            local slot, mat = tonumber(fields[1]), load(fields[2] or "")
            if not (slot and mat) then return end
            if #fields > 2 then
                local mid = comp:CreateDynamicMaterialInstance(slot, mat, FName("None"))
                for k = 3, #fields do
                    local name, vals = fields[k]:match("^([^=]+)=(.*)$")
                    local c = splitNums(vals)
                    if name and mid and mid:IsValid() then
                        if name:sub(1, 2) == "s." then mid:SetScalarParameterValue(FName(name:sub(3)), c[1] or 0)
                        else mid:SetVectorParameterValue(FName(name), { R = c[1] or 0, G = c[2] or 0, B = c[3] or 0, A = c[4] or 1 }) end
                    end
                end
            else
                comp:SetMaterial(slot, mat)
            end
        end)
    end
end
local function skelOf(m)
    local s = ""
    pcall(function() s = m.Skeleton:GetFName():ToString() end)
    return s
end

-- short asset paths for the wire: "/Game/A/B.B" -> "~A/B"
local function shortPath(o)
    local s = pathName(o)
    local pkg, leaf = s:match("^(.-)%.([^%.]+)$")
    if pkg and pkg:match("([^/]+)$") == leaf then s = pkg end
    return (s:gsub("^/Game/", "~"))
end
local function longPath(s)
    s = (s or ""):gsub("^~", "/Game/")
    if not s:find("%.") then s = s .. "." .. (s:match("([^/]+)$") or "") end
    return s
end

-- part kinds:  k|mesh|mats                          skeletal mesh following the body's pose (clothes)
--              s|mesh|socket|x,y,z|p,y,r|sx,sy,sz|mats   static mesh on a socket/bone (hair, hat, beard)
--              a|mesh|socket|x,y,z|p,y,r|sx,sy,sz|mats   skeletal mesh on a socket (pistol)
-- The character's own Mesh comes first as "k".
function P.describeNpc(actor)
    if not (actor and actor:IsValid()) then return nil end
    local main
    pcall(function() main = actor.Mesh end)
    local mainAddr = main and main:IsValid() and main:GetAddress() or nil
    local parts = {}
    local comps = actorComponents(actor)
    -- the Character's native Mesh isn't in the Blueprint component lists
    if mainAddr then
        local have = false
        for _, c in ipairs(comps) do if c:GetAddress() == mainAddr then have = true end end
        if not have then table.insert(comps, 1, main) end
    end
    for _, c in ipairs(comps) do
        pcall(function()
            local vis = true
            pcall(function() vis = c:IsVisible() end)
            pcall(function() if c.bHiddenInGame == true then vis = false end end)
            if vis == false then return end
            local skm, sm
            pcall(function() skm = c.SkeletalMesh end)
            if not (skm and skm:IsValid()) then skm = nil; pcall(function() skm = c:GetSkeletalMeshAsset() end) end
            if not (skm and skm:IsValid()) then skm = nil; pcall(function() sm = c.StaticMesh end) end
            local asset = skm or sm
            if not (asset and asset:IsValid()) then return end
            local mats, n = {}, 0
            pcall(function() n = c:GetNumMaterials() end)
            for i = 0, math.min(n, 8) - 1 do
                pcall(function()
                    local base
                    if skm then pcall(function() base = skm.Materials[i + 1].MaterialInterface end)
                    else pcall(function() base = sm:GetMaterial(i) end) end
                    local s = matSpec(i, c:GetMaterial(i), base)
                    if s then mats[#mats + 1] = s end
                end)
            end
            local mstr = table.concat(mats, "!")
            local isMain = mainAddr and c:GetAddress() == mainAddr
            local sock = "None"
            pcall(function() sock = c.AttachSocketName:ToString() end)
            local parentIsMain = false
            pcall(function() parentIsMain = c:GetAttachParent():GetAddress() == mainAddr end)
            if isMain then
                table.insert(parts, 1, "k|" .. shortPath(asset) .. "|" .. mstr)
            elseif skm and sock == "None" then
                parts[#parts + 1] = "k|" .. shortPath(asset) .. "|" .. mstr
            elseif parentIsMain or sock ~= "None" then
                local l, r, s = c.RelativeLocation, c.RelativeRotation, c.RelativeScale3D
                parts[#parts + 1] = table.concat({ skm and "a" or "s", shortPath(asset), sock,
                    num(l.X) .. "," .. num(l.Y) .. "," .. num(l.Z), num(r.Pitch) .. "," .. num(r.Yaw) .. "," .. num(r.Roll),
                    num(s.X) .. "," .. num(s.Y) .. "," .. num(s.Z), mstr }, "|")
            end
        end)
    end
    if #parts == 0 then return nil end
    return "n1#" .. table.concat(parts, ";")
end

-- For hostonly.lua's NPC sender: the look of an NPC, only when it should go out (first sighting, then
-- every 8 s against packet loss), at most 2 per 0.25 s so a crowd doesn't make one huge message.
local npcLooks, lookBudget, lookWindow = {}, 0, 0
function P.npcLookFor(actor)
    local ok, res = pcall(function()
        local key = string.format("%x", actor:GetAddress())
        local e = npcLooks[key]
        local t = now()
        if t - lookWindow > 0.25 then lookWindow, lookBudget = t, 0 end
        if e and t - e.at < 8 then return nil end
        if lookBudget >= 2 then return nil end
        if not e then e = { desc = P.describeNpc(actor) }; npcLooks[key] = e end
        e.at = t
        lookBudget = lookBudget + 1
        return e.desc
    end)
    return ok and res or nil
end

local function addPart(p, cls, leader)
    local c = p.actor:AddComponentByClass(StaticFindObject(cls), false,
        { Translation = { X = 0, Y = 0, Z = 0 }, Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Scale3D = { X = 1, Y = 1, Z = 1 } }, false)
    if not (c and c:IsValid()) then return nil end
    pcall(function() c:SetCollisionEnabled(0) end)
    pcall(function() c:SetVisibility(leader ~= p.pose or p.poseShown == true, false) end)
    p.lookParts[#p.lookParts + 1] = c
    return c
end
local function setSkm(c, skm)
    if not pcall(function() c:SetSkinnedAssetAndUpdate(skm, true) end) then pcall(function() c:SetSkeletalMeshAsset(skm) end) end
end

-- true only for a valid SkeletalMeshComponent (exact class or a subclass), never a PoseableMeshComponent
local skmClass
function P.poseLeaderOk(c)
    if not (c and Core.valid(c)) then return false end
    skmClass = skmClass or StaticFindObject("/Script/Engine.SkeletalMeshComponent")
    if not skmClass then return false end
    local ok, is = pcall(function() return c:IsA(skmClass) end)
    return ok and is == true
end

local function applyLook(p, look)
    p.look = look
    for _, c in ipairs(p.lookParts or {}) do if Core.valid(c) then pcall(function() c:K2_DestroyComponent(c) end) end end
    p.lookParts = {}
    local body = look:match("^n1#(.*)$")
    if not body then return end
    local src, pm = p.actor.SkeletalMeshComponent, p.pose
    local leader = (pm and pm:IsValid()) and pm or src
    local mySkel = skelOf(load(MESH))
    local n, first = 0, true
    for part in body:gmatch("[^;]+") do
        local f = {}
        for x in (part .. "|"):gmatch("([^|]*)|") do f[#f + 1] = x end
        local kind, asset = f[1], load(longPath(f[2]))
        if not asset then
            log("npc look: asset not found %s", tostring(f[2]))
        elseif kind == "k" then
            if skelOf(asset) ~= mySkel then
                log("npc look: %s uses skeleton %s, not %s; skipped", f[2], skelOf(asset), mySkel)
            elseif first then
                for _, c in ipairs({ src, pm }) do
                    if c and c:IsValid() then setSkm(c, asset); applyMats(c, f[3]) end
                end
                -- A new mesh on the animated body resets its animation: the stand-in froze in the T-pose (dealers
                -- walking in T-posed on the joiner, user 2026-12-19 21:07). Start the walk again on the new mesh.
                pcall(function()
                    if p.abp then
                        local abp = load(ANIM)
                        if abp then src:SetAnimationMode(0, true); src:SetAnimInstanceClass(abp) end
                        p.inst = nil -- (the tick picks up the new anim instance)
                    else
                        local bs = load(BLEND)
                        src:SetAnimationMode(1, true)
                        if bs then src:PlayAnimation(bs, true) end
                        p.clip = nil -- (playClip starts its clip again)
                    end
                end)
                n = n + 1
            else
                pcall(function()
                    local c = addPart(p, "/Script/Engine.SkeletalMeshComponent", leader)
                    if not c then return end
                    setSkm(c, asset)
                    c:K2_AttachToComponent(leader, FName("None"), 2, 2, 2, false)
                    -- The pose leader MUST be a SkeletalMeshComponent: with the PoseableMeshComponent (pm) as leader the
                    -- engine casts it to SkeletalMeshComponent without a null check and crashes (friend's crash
                    -- 2026-12-19 18:01: SetLeaderPoseComponent -> read 0x8d0, ~20 min in when a host NPC stand-in with a
                    -- multi-part look came near). The hidden source mesh animates the same pose; the part stays attached
                    -- to pm so it moves and shows with the body (it just doesn't get pm's look-pitch bend).
                    if P.poseLeaderOk(src) then
                        pcall(function() c:SetLeaderPoseComponent(src, true, false) end)
                    else
                        log("npc look: no skeletal pose leader for %s; part left unposed", tostring(f[2]))
                    end
                    applyMats(c, f[3])
                    n = n + 1
                end)
            end
            first = false
        elseif kind == "s" or kind == "a" then
            pcall(function()
                local c = addPart(p, kind == "s" and "/Script/Engine.StaticMeshComponent" or "/Script/Engine.SkeletalMeshComponent", leader)
                if not c then return end
                if kind == "s" then c:SetStaticMesh(asset) else setSkm(c, asset) end
                c:K2_AttachToComponent(leader, FName(f[3] ~= "" and f[3] or "None"), 2, 2, 2, false)
                local l, r, s = splitNums(f[4]), splitNums(f[5]), splitNums(f[6])
                c:K2_SetRelativeLocationAndRotation({ X = l[1] or 0, Y = l[2] or 0, Z = l[3] or 0 },
                    { Pitch = r[1] or 0, Yaw = r[2] or 0, Roll = r[3] or 0 }, false, {}, true)
                c:SetRelativeScale3D({ X = s[1] or 1, Y = s[2] or 1, Z = s[3] or 1 })
                applyMats(c, f[7])
                n = n + 1
            end)
        end
    end
    log("npc look for %s: %d part(s) applied (%d bytes)", tostring(p.name), n, #look)
end
P.applyLook = applyLook


function P.spawn(peer, name, x, y, z, yaw)
    local cls = StaticFindObject(SPAWN_CLASS)
    local gps, pc = Core.gameplayStatics(), Core.playerController()
    if not (cls and pc) then return nil end
    local t = transform(x, y, z, (yaw or 0) + YAW_OFFSET)
    local actor = gps:BeginDeferredActorSpawnFromClass(pc, cls, t, 1, nil, 0)
    if not (actor and actor:IsValid()) then log("spawn failed for %s", peer); return nil end
    gps:FinishSpawningActor(actor, t, 0)
    local abpMode = dress(actor)
    local p = { actor = actor, abp = abpMode == true, name = name, x = x, y = y, z = z, yaw = yaw or 0, fwd = 0, right = 0,
                tx = x, ty = y, tz = z, tyaw = yaw or 0, visible = true, tagShown = false,
                groundOff = 0, nextGround = 0, nextOcclude = 0, occluded = false, last = now(), born = now(),
                tag = makeTag(name or "Partner", x, y, z) }
    if not P.noPose then
        local pm, why = makePose(actor, load(MESH))
        if pm then
            pcall(function()
                local src = actor.SkeletalMeshComponent
                src.VisibilityBasedAnimTickOption = 0 -- AlwaysTickPoseAndRefreshBones: keeps animating while hidden
                src:SetVisibility(false, false)
            end)
            p.pose = pm
            logBones(pm)
        else
            log("poseable mesh unavailable (%s): no look pitch", tostring(why))
        end
    end
    pcall(function() p.tag:SetActorHiddenInGame(true) end) -- updateTag shows it once the body is shown
    P.list[peer] = p
    log("spawned puppet for %s (%s)", tostring(name), peer)
    return p
end

-- pos = { x, y, z (feet), yaw (look yaw), held = static mesh path / "" for empty hands / nil = unchanged }
function P.update(peer, name, pos)
    local p = P.list[peer]
    if not (p and Core.valid(p.actor)) then
        if p then P.remove(peer) end
        p = P.spawn(peer, name, pos.x, pos.y, pos.z, pos.yaw)
        if not p then return end
    end
    -- (where the body is comes from the snapshot buffer, P.push / P.sample; this only sets name, look and held)
    if name and name ~= p.name and p.tag and p.tag:IsValid() then
        pcall(function() p.tag.TextRender:SetText(FText(name)) end)
    end
    p.name = name
    if pos.look and pos.look ~= p.look then
        local ok, err = pcall(applyLook, p, pos.look)
        if not ok then log("npc look failed: %s", tostring(err)) end
    end
    setHeld(p, pos.held)
end

local function showTag(p, on)
    if p.tagShown == on or not (p.tag and p.tag:IsValid()) then return end
    p.tagShown = on
    if P.debug or (p.tagLogs or 0) < 10 then
        p.tagLogs = (p.tagLogs or 0) + 1
        log("tag %s %s", tostring(p.name), on and "shown" or "hidden")
    end
    pcall(function() p.tag:SetActorHiddenInGame(not on) end)
end

function P.setVisible(peer, on)
    local p = P.list[peer]
    if p and Core.valid(p.actor) and p.visible ~= on then
        p.visible = on
        pcall(function() p.actor:SetActorHiddenInGame(not on) end)
        P.showHeld(p)
        if not on then showTag(p, false) end -- tick shows it again when it should be seen
    end
end

function P.remove(peer)
    local p = P.list[peer]
    if not p then return end
    for _, a in ipairs(p.parts or {}) do
        if Core.valid(a) then pcall(function() a:K2_DestroyActor() end) end
    end
    -- (not ipairs over {prop, tag, actor}: with no held item prop is nil and ipairs would stop there,
    -- leaving the body and name tag behind)
    for _, k in ipairs({ "prop", "tag", "actor" }) do
        local a = p[k]
        if Core.valid(a) then pcall(function() a:K2_DestroyActor() end) end
    end
    P.list[peer] = nil
end

function P.clear() for peer in pairs(P.list) do P.remove(peer) end end

-- A new world destroys every puppet actor; forget the handles without touching them (reading a
-- handle from the previous world can crash).
pcall(function()
    require("DLT.ui").onWorldChange(function()
        P.list = {}
        P.devLoop = nil
    end)
end)

local logBudget, nextLog = 40, 0

-- Keeps the feet on the floor: small correction from a downward trace (the sender's Z
-- is the capsule bottom, standing or crouched, which can be a few cm off on slopes and stairs).
local function ground(p, t, ignore)
    if t < p.nextGround then return end
    p.nextGround = t + 0.25
    local hit, out = trace({ X = p.x, Y = p.y, Z = p.z + 70 }, { X = p.x, Y = p.y, Z = p.z - 150 }, ignore)
    local gz = hit and hitZ(out)
    local off = gz and (gz - p.z) or 0
    if math.abs(off) > 40 then off = 0 end -- odd geometry: trust the sender
    p.groundTarget = off
end

-- My camera inside (or brushing) a partner's body: hide that body, so its inside faces don't streak
-- across my view (the "yellow ribbon" when both players stand on the same spot, e.g. at a shelf).
local function updateCamInside(p, cam)
    if not (cam and p.pose and p.pose:IsValid() and p.poseShown) then return end
    local dx, dy = cam.X - p.x, cam.Y - p.y
    local fz = p.z + (p.groundOff or 0)
    local inside = dx * dx + dy * dy < P.CAM_INSIDE_R * P.CAM_INSIDE_R and cam.Z > fz - 20 and cam.Z < fz + 200
    if inside == (p.camInside or false) then return end
    p.camInside = inside
    pcall(function() p.pose:SetVisibility(not inside, true) end)
    for _, a in ipairs({ p.prop, table.unpack(p.parts or {}) }) do
        if a and a:IsValid() then pcall(function() a:SetActorHiddenInGame(inside or P.heldHidden(p)) end) end
    end
end
P.CAM_INSIDE_R = 45

local function updateTag(p, t, cam, ignore)
    pcall(updateCamInside, p, cam)
    if not (p.tag and p.tag:IsValid()) then return end
    if not (p.visible and cam) then showTag(p, false); return end
    local hx, hy, hz = p.x, p.y, p.z + p.groundOff + TAG_HEIGHT - P.CROUCH_DROP * (p.crouchW or 0)
    local dx, dy, dz = cam.X - hx, cam.Y - hy, cam.Z - hz
    local dist = math.sqrt(dx * dx + dy * dy + dz * dz)
    if t >= p.nextOcclude then
        p.nextOcclude = t + 0.1
        -- the label follows the BODY: hidden only when both head and chest are blocked
        -- (a door-frame header over a visible partner doesn't count)
        local fz = p.z + p.groundOff
        local blocked = trace(cam, { X = p.x, Y = p.y, Z = fz + 165 }, ignore) == true
            and trace(cam, { X = p.x, Y = p.y, Z = fz + 120 }, ignore) == true
        if blocked then
            p.blockedSince = p.blockedSince or t
            -- hide after 0.5 s, so edges and thin poles walked past don't flicker it
            p.occluded = t - p.blockedSince >= 0.5
        else
            p.blockedSince, p.occluded = nil, false -- show again right away
        end
    end
    -- held back with the body (4-tick rule), and hidden while my camera is inside the puppet
    local on = dist < TAG_MAX_DIST and not p.occluded and (p.pose == nil or p.poseShown) and not p.camInside
    showTag(p, on)
    if not on then return end
    pcall(function()
        -- grows a little with distance so it stays readable, but never huge up close
        local size = math.max(14, math.min(30, dist * 0.011))
        if not p.tagSize or math.abs(size - p.tagSize) > 0.5 then
            p.tagSize = size
            p.tag.TextRender:SetWorldSize(size)
        end
        p.tag:K2_SetActorLocationAndRotation({ X = hx, Y = hy, Z = hz },
            { Pitch = 0, Yaw = math.deg(math.atan(dy, dx)), Roll = 0 }, false, {}, true)
    end)
end

----------------------------------------------------------------- remote-player netcode (snapshot interpolation)
-- The usual remote-player model (Source / Quake 3 / Valve's "Source Multiplayer Networking", Gaffer On Games
-- "Snapshot Interpolation"): the sender stamps every 30 Hz snapshot with its own clock (ms) and velocity; the
-- receiver keeps the snapshots in a buffer and draws the partner INTERP_MS in the past, between the two snapshots
-- around that moment (cubic Hermite on position + velocity, so the path and speed are continuous). The clock
-- offset sender -> receiver is the lowest (arrival - stamp) seen, drifting up slowly, so jitter goes into the
-- buffer instead of the motion. A late packet: extrapolate with the last velocity for up to EXTRAP_MS, then hold.
-- A teleport (flag, or a jump no walk can make) clears the buffer and snaps. Drawn every frame (P.tick from a
-- 1 ms loop = once per engine tick).
P.INTERP_MS = 100
P.EXTRAP_MS = 200
P.TELEPORT_CM = 400
P.buf = {}
local function nowMs() return os.clock() * 1000 end
local function angLerp(a, b, u) local d = ((b - a + 540) % 360) - 180; return a + d * u end

-- m: a "pos" message { ts (sender ms), x, y, z (feet), vx, vy, vz, yaw, pitch, crouch, tp? }
function P.push(peer, m)
    local r = nowMs()
    local b = P.buf[peer]
    if not b then b = { s = {} }; P.buf[peer] = b end
    local ts = tonumber(m.ts) or r
    local s = b.s
    local last = s[#s]
    if last and ts <= last.ts then
        if ts > last.ts - 3000 then return end -- late / duplicate: dropped (latest wins)
        b.s, s, last, b.off = {}, {}, nil, nil  -- the sender's clock restarted (new game)
    end
    local off = r - ts
    if b.off == nil or off < b.off then b.off = off
    else b.off = b.off + (off - b.off) * 0.01 end -- drift / route change: follow slowly (~3 s)
    local snap = { ts = ts, x = tonumber(m.x) or 0, y = tonumber(m.y) or 0, z = tonumber(m.z) or 0,
                   vx = tonumber(m.vx) or 0, vy = tonumber(m.vy) or 0, vz = tonumber(m.vz) or 0,
                   yaw = tonumber(m.yaw) or 0, pitch = tonumber(m.pitch) or 0,
                   crouch = (m.crouch == true or m.crouch == 1) and 1 or 0 }
    if m.interp then b.interp = tonumber(m.interp) end
    if m.vx == nil and last then -- a sender without velocity (NPC stand-ins): from the previous snapshot
        local dt = (ts - last.ts) / 1000
        if dt > 0.01 and dt < 1 then
            snap.vx, snap.vy, snap.vz = (snap.x - last.x) / dt, (snap.y - last.y) / dt, (snap.z - last.z) / dt
        end
    end
    local tp = m.tp == true
    if last and not tp then
        local dx, dy, dz = snap.x - last.x, snap.y - last.y, snap.z - last.z
        local gap = math.max(0.033, (ts - last.ts) / 1000)
        -- farther than ~2x sprint speed allows over the gap (plus a margin): a teleport / door
        if dx * dx + dy * dy + dz * dz > (P.TELEPORT_CM + 1500 * gap) ^ 2 then tp = true end
    end
    if tp then
        b.s = { snap }
        b.snap = true
    else
        s[#s + 1] = snap
        if #s > 64 then table.remove(s, 1) end
    end
    b.recv = r
end

-- Where to draw the partner now: { x, y, z, vx, vy, yaw, pitch, crouch, snap, late } or nil (nothing yet).
function P.sample(peer)
    local b = P.buf[peer]
    if not (b and b.s[1] and b.off) then return nil end
    local s = b.s
    local rt = nowMs() - b.off - (b.interp or P.INTERP_MS)
    while s[3] and s[2].ts <= rt do table.remove(s, 1) end -- keep the one at/before rt
    if s[2] and s[2].ts <= rt then table.remove(s, 1) end
    local a, c = s[1], s[2]
    local o = { snap = b.snap, crouch = a.crouch, pitch = a.pitch, yaw = a.yaw }
    b.snap = nil
    if c and rt >= a.ts then
        local T = (c.ts - a.ts) / 1000
        local u = (rt - a.ts) / (c.ts - a.ts)
        if T > 0.35 then
            -- a long gap (lost packets): straight line, no stale-velocity curve
            o.x, o.y, o.z = a.x + (c.x - a.x) * u, a.y + (c.y - a.y) * u, a.z + (c.z - a.z) * u
            o.vx, o.vy = (c.x - a.x) / T, (c.y - a.y) / T
        else
            local u2, u3 = u * u, u * u * u
            local h00, h10, h01, h11 = 2 * u3 - 3 * u2 + 1, u3 - 2 * u2 + u, -2 * u3 + 3 * u2, u3 - u2
            o.x = h00 * a.x + h10 * T * a.vx + h01 * c.x + h11 * T * c.vx
            o.y = h00 * a.y + h10 * T * a.vy + h01 * c.y + h11 * T * c.vy
            o.z = h00 * a.z + h10 * T * a.vz + h01 * c.z + h11 * T * c.vz
            o.vx, o.vy = a.vx + (c.vx - a.vx) * u, a.vy + (c.vy - a.vy) * u
        end
        o.yaw = angLerp(a.yaw, c.yaw, u)
        o.pitch = a.pitch + (c.pitch - a.pitch) * u
        o.crouch = u < 0.5 and a.crouch or c.crouch
        return o
    end
    if rt <= a.ts then
        o.x, o.y, o.z, o.vx, o.vy = a.x, a.y, a.z, 0, 0
        if not c then o.vx, o.vy = a.vx, a.vy end
        return o
    end
    -- newest snapshot is older than the render time: extrapolate, at most EXTRAP_MS, then hold still
    local late = rt - a.ts
    local dt = math.min(late, P.EXTRAP_MS) / 1000
    o.x, o.y, o.z = a.x + a.vx * dt, a.y + a.vy * dt, a.z
    if late <= P.EXTRAP_MS then o.vx, o.vy = a.vx, a.vy else o.vx, o.vy = 0, 0 end
    o.late = late
    return o
end
function P.forget(peer) P.buf[peer] = nil end

-- dev / test: log what the puppet draws with the shared wall clock, for the latency measurement
local latLog = { on = false, next = 0 }
P.latLog = latLog
local function wallMs()
    local v
    pcall(function() v = math.floor(Core.kml():UtcNow().Ticks / 10000) end)
    return v
end
P.wallMs = wallMs

-- Called every frame: puts each puppet where the snapshot buffer says it is now.
function P.tick()
    local MP = rawget(_G, "DLT_MP")
    if MP and MP.loading then return end
    local t = now()
    local cam, gm
    pcall(function() cam = Core.playerController().PlayerCameraManager:GetCameraLocation() end)
    if cam then cam = { X = cam.X, Y = cam.Y, Z = cam.Z } end
    gm = Core.gameManager()
    for peer, p in pairs(P.list) do
        if Core.valid(p.actor) then
            local dt = math.max(0.001, math.min(0.25, t - (p.last or t)))
            p.last = t
            local vx, vy = 0, 0
            local smp = P.sample(peer)
            if smp then
                if smp.snap then p.nextGround = 0; p.fwd, p.right = 0, 0 end
                p.x, p.y, p.z, p.yaw = smp.x, smp.y, smp.z, smp.yaw
                p.tpitch, p.tcrouch = smp.pitch, smp.crouch
                vx, vy = smp.vx, smp.vy
                if latLog.on and t >= latLog.next then
                    latLog.next = t + 0.02
                    log("LAT R %s %.1f %.1f %.1f", tostring(wallMs()), p.x, p.y, smp.late or -1)
                end
            end
            local ignore = { p.actor }
            if Core.valid(p.tag) then ignore[#ignore + 1] = p.tag end
            if Core.valid(p.prop) then ignore[#ignore + 1] = p.prop end
            for _, a in ipairs(p.parts or {}) do if Core.valid(a) then ignore[#ignore + 1] = a end end
            if gm then ignore[#ignore + 1] = gm end
            if p.visible then ground(p, t, ignore) end
            p.groundOff = p.groundOff + ((p.groundTarget or 0) - p.groundOff) * math.min(1, dt / 0.1)
            -- local-space speed (cm/s) for the walk blend space: the interpolated velocity, eased over ~60 ms
            -- (frame-rate independent) so a start/stop doesn't pop the blend
            local yr = math.rad(p.yaw)
            local fwd = vx * math.cos(yr) + vy * math.sin(yr)
            local right = -vx * math.sin(yr) + vy * math.cos(yr)
            local k = math.min(1, dt / 0.06)
            p.fwd = p.fwd + (fwd - p.fwd) * k
            p.right = p.right + (right - p.right) * k
            local bx, by = 0, 0 -- below ~35 cm/s settle into the idle pose instead of shuffling
            if p.fwd * p.fwd + p.right * p.right >= 35 * 35 then bx, by = toAxis(1, p.right), toAxis(2, p.fwd) end
            if p.abp then
                local okA, errA = pcall(function()
                    local inst = p.inst
                    if not (inst and inst:IsValid()) then inst = nodeInstance(p.actor); p.inst = inst; p.holdMontage = nil; p.holdKey = nil end
                    if not inst then
                        if t - (p.born or t) > 1.5 then error("no anim instance") end
                        return
                    end
                    if not p.abpOk then
                        local cn = inst:GetClass():GetFName():ToString()
                        if not cn:find("CharacterAnimBP") then error("anim instance is " .. cn) end
                        p.abpOk = true
                        log("CharacterAnimBP running on puppet")
                    end
                    inst.Right = bx
                    inst.Forward = by
                    holdPose(p, inst)
                end)
                if not okA then p.abp = false; log("anim BP unusable (%s), using single-node walk", tostring(errA)); dressSingle(p.actor); p.inst = nil
                    if p.pose then pcall(function() p.actor.SkeletalMeshComponent:SetVisibility(false, false) end) end
                end
            elseif not p.blendErr then
                local okB, errB = pcall(function()
                    local inst = p.inst
                    if not (inst and inst:IsValid()) then inst = nodeInstance(p.actor); p.inst = inst end
                    if inst then inst:SetBlendSpacePosition({ X = bx, Y = by, Z = 0 }) end
                end)
                if not okB then p.blendErr = true; log("walk blend input unavailable (%s), using clips", tostring(errB)) end
            end
            if p.blendErr then playClip(p, bx, by) end
            p.pitch = p.tpitch or 0 -- already interpolated
            -- crouch blends in/out over ~0.15 s
            local cw, ct = p.crouchW or 0, p.tcrouch or 0
            if cw ~= ct then
                local step = dt / 0.15
                p.crouchW = ct > cw and math.min(ct, cw + step) or math.max(ct, cw - step)
                if (p.crouchLogs or 0) < 6 and (p.crouchW == 0 or p.crouchW == 1) then
                    p.crouchLogs = (p.crouchLogs or 0) + 1
                    log("puppet %s %s", tostring(p.name), p.crouchW == 1 and "crouched" or "stood up")
                end
            end
            if p.pose then
                local okP, errP = pcall(updatePose, p)
                if not okP then
                    log("pose copy failed (%s), showing the plain mesh", tostring(errP))
                    pcall(function() p.pose:K2_DestroyComponent(p.pose) end)
                    p.pose = nil
                    pcall(function() p.actor.SkeletalMeshComponent:SetVisibility(true, false) end)
                    local d = p.held; p.held = nil; setHeld(p, d)
                end
            end
            if logBudget > 0 and t >= nextLog and (P.debug or bx ~= 0 or by ~= 0) then
                nextLog, logBudget = t + 0.5, logBudget - 1
                log("blend %s: right=%.0f fwd=%.0f -> X=%.1f Y=%.1f yaw=%.0f ground=%.1f",
                    tostring(p.name), p.right, p.fwd, bx, by, p.yaw, p.groundOff)
            end
            pcall(function()
                p.actor:K2_SetActorLocationAndRotation({ X = p.x, Y = p.y, Z = p.z + p.groundOff },
                    { Pitch = 0, Yaw = p.yaw + YAW_OFFSET, Roll = 0 }, false, {}, true)
            end)
            updateTag(p, t, cam, ignore)
        else
            P.remove(peer)
        end
    end
end

-- Dev: a fake partner 4 m in front of you that runs through idle / strafe / back / forward /
-- turn-away / walk-away, so puppets can be checked with one game. Optional arg: a static
-- mesh path to hold, e.g. dlt_mp_dev_puppet /Game/Assets/Models/Other/SM_Prop_SmallWateringCan.SM_Prop_SmallWateringCan
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_puppet", function(_, params)
    -- args: [held: mesh path | "self" = what I hold now | "-" = nothing] [distance cm] ["still" | "turn"]
    local held = params and params[1]
    local dist = params and tonumber(params[2]) or 400
    local mode = params and params[3]
    local devPitch = params and tonumber(params[4]) or 0
    if held == "-" then held = nil end
    ExecuteInGameThread(function()
        local gm, pc = Core.gameManager(), Core.playerController()
        if not (gm and pc) then log("dev_puppet: not in game"); return end
        if held == "self" then held = P.describeHeld and P.describeHeld(gm.HoldingItem) or ""; log("dev_puppet: holding %s", held) end
        local mp, mc = (held or ""):match("^mesh:([^:]+):?(.*)$")
        if mp then -- any mesh as a test item: mesh:<static mesh path>[:<ItemClass>]
            if not mp:find("%.") then mp = mp .. "." .. mp:match("([^/]+)$") end
            held = "v2#" .. (mc ~= "" and mc or "TestItem_C") .. "#" .. mp .. "|0,0,0|0,0,0,1|1,1,1|"
        end
        local pat = held and held:match("^find:(.+)$")
        if pat then
            -- any item actor in the world whose class name contains the pattern (no need to hold it)
            local found
            pcall(function()
                for _, a in ipairs(FindAllOf(pat) or {}) do if a:IsValid() then found = a; break end end
            end)
            if not found then pcall(function()
                for _, a in ipairs(FindAllOf("Actor") or {}) do
                    if a:IsValid() and a:GetClass():GetFName():ToString():find(pat, 1, true) then found = a; break end
                end
            end) end
            held = found and P.describeHeld(found) or ""
            log("dev_puppet: %s -> %s", pat, held ~= "" and held or "not found")
        end
        local l, cy = gm:K2_GetActorLocation(), 0
        pcall(function() cy = pc:GetControlRotation().Yaw end)
        local r = math.rad(cy)
        local ox, oy, oz = l.X + math.cos(r) * dist, l.Y + math.sin(r) * dist, l.Z - 90
        if P.devLoop then pcall(CancelDelayedAction, P.devLoop); P.devLoop = nil end
        P.remove("dev"); P.forget("dev")
        local t0, h = now(), nil
        local px, py = 0, 0 -- offset from the start point
        local last = t0
        h = LoopInGameThreadWithDelay(33, function()
            local t, dt = now() - t0, now() - last
            last = now()
            local face = cy + 180 -- facing the camera
            local mf, mr = 0, 0     -- forward / right speed in cm/s (puppet frame)
            local crouch = false
            if mode == "crouch" then
                -- front standing / front crouched / side crouched / side standing, 3 s each
                face = (t < 6) and (cy + 180) or (cy + 90)
                crouch = t >= 3 and t < 9
            elseif mode == "crouchwalk" then
                -- crouched, side view, walking forward then back
                face, crouch = cy + 90, t >= 1
                if t >= 3 and t < 9 then mf = (t < 6) and 120 or -120 end
            elseif mode == "side" then
                face = cy + 90 -- side view, standing still
            elseif mode == "nod" then
                face = cy + 90 -- side view, looking up / level / down in turn (3 s each)
                devPitch = (t < 3) and 45 or (t < 6) and 0 or -45
            elseif mode == "still" then
                -- stand facing the camera; slow turn to show the side after 6 s
                if t >= 6 then face = cy + 180 - math.min(60, (t - 6) * 30) end
            elseif mode == "walk" then
                if t >= 2 and t < 8 then mr = (t < 5) and 200 or -200 end
            elseif t < 3 then
            elseif t < 5 then mr = 250
            elseif t < 7 then mr = -250
            elseif t < 9 then mf = -200
            elseif t < 11 then mf = 200
            elseif t < 14 then
            elseif t < 17 then face = cy
            elseif t < 20 then face, mf = cy, 250
            elseif t < 22.5 then face, mr = cy, 250 end -- sidestep (behind a wall if there is one)
            local fr = math.rad(face)
            local wvx, wvy = mf * math.cos(fr) - mr * math.sin(fr), mf * math.sin(fr) + mr * math.cos(fr)
            px = px + wvx * dt
            py = py + wvy * dt
            -- keep my camera level on the puppet for screenshots
            if mode then pcall(function() pc:SetControlRotation({ Pitch = -6, Yaw = cy, Roll = 0 }) end) end
            local snap = { x = ox + px, y = oy + py, z = oz, yaw = face, held = held, pitch = devPitch, crouch = crouch, look = P.devLook,
                           vx = wvx, vy = wvy, vz = 0, ts = nowMs() }
            P.push("dev", snap)
            P.update("dev", "Partner (dev)", snap) -- (drawn every frame by the puppet loop)
            if t >= (mode and 12 or 25) then CancelDelayedAction(h); P.remove("dev"); P.forget("dev"); log("dev_puppet: done") end
        end)
        P.devLoop = h
        log("dev_puppet: started at %.0f %.0f", ox, oy)
    end)
    return true
end)

-- Dev: dumps the visual parts of held / hotbar items. dlt_mp_dev_heldinfo [hotbar slot to switch to]
local function pathOf(o)
    local s = "nil"
    pcall(function() s = (o and o:IsValid()) and o:GetFullName() or "nil" end)
    return s
end
local function v3(v) return v and string.format("(%.2f %.2f %.2f)", v.X or 0, v.Y or 0, v.Z or 0) or "?" end
local function r3(r) return r and string.format("(P%.1f Y%.1f R%.1f)", r.Pitch, r.Yaw, r.Roll) or "?" end
function P.devDump(a, tag)
    if not (a and a:IsValid()) then log("[%s] none", tag); return end
    log("[%s] actor %s", tag, pathOf(a))
    pcall(function()
        local root = a.RootComponent
        log("[%s] root %s parent=%s socket=%s relLoc=%s relRot=%s relScale=%s worldScale=%s", tag, pathOf(root), pathOf(root:GetAttachParent()),
            tostring(root.AttachSocketName:ToString()), v3(root.RelativeLocation),
            r3(root.RelativeRotation), v3(root.RelativeScale3D), v3(root:K2_GetComponentScale()))
    end)
    pcall(function() log("[%s] ItemWidth=%s ItemHeight=%s CustomBounds=%s", tag, tostring(a.ItemWidth), tostring(a.ItemHeight), v3(a.CustomBounds)) end)
    local comps
    comps = actorComponents(a)
    if not comps then log("[%s] no component list", tag); return end
    forEach(comps, function(_, c)
        local ok, err = pcall(function()
            local par = "-"
            pcall(function() par = c:GetAttachParent():GetFName():ToString() end)
            log("[%s]  %s <%s> par=%s vis=%s hid=%s rel=%s %s %s", tag, c:GetFName():ToString(), c:GetClass():GetFName():ToString(),
                par, tostring(c:IsVisible()), tostring(c.bHiddenInGame), v3(c.RelativeLocation), r3(c.RelativeRotation), v3(c.RelativeScale3D))
            local sm
            pcall(function() sm = c.StaticMesh end)
            if sm and sm:IsValid() then
                local b = ""
                pcall(function() local bb = sm:GetBoundingBox(); b = "min" .. v3(bb.Min) .. " max" .. v3(bb.Max) end)
                log("[%s]    mesh=%s %s", tag, pathOf(sm), b)
                local n = 0
                pcall(function() n = c:GetNumMaterials() end)
                for i = 0, n - 1 do
                    pcall(function()
                        local m = c:GetMaterial(i)
                        local extra = ""
                        pcall(function() extra = " parent=" .. pathOf(m.Parent) end)
                        pcall(function()
                            Core.forEach(m.VectorParameterValues, function(_, pv)
                                local v = pv:get()
                                extra = extra .. string.format(" %s=(%.2f,%.2f,%.2f)", v.ParameterInfo.Name:ToString(), v.ParameterValue.R, v.ParameterValue.G, v.ParameterValue.B)
                            end)
                        end)
                        log("[%s]    mat%d=%s%s", tag, i, pathOf(m), extra)
                    end)
                end
            end
        end)
        if not ok then log("[%s]  comp err %s", tag, tostring(err)) end
    end)
end
-- Dev tuning: dlt_mp_dev_hand <match|default> <grip> <pitch> <yaw> <roll> <offX> <offY> <offZ> [max]
--             dlt_mp_dev_holdanim <clip name under CharacterAnims/Animations> [start s] [freeze]
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_hand", function(_, a)
    local h = { grip = a[2] or "center", rot = { tonumber(a[3]) or 0, tonumber(a[4]) or 0, tonumber(a[5]) or 0 },
                off = { tonumber(a[6]) or 0, tonumber(a[7]) or 0, tonumber(a[8]) or 0 }, max = tonumber(a[9]) or 40 }
    if a[1] == "default" then P.HAND.default = h
    else
        h.match = a[1]
        local done = false
        for i, x in ipairs(P.HAND) do if x.match == a[1] then P.HAND[i] = h; done = true end end
        if not done then table.insert(P.HAND, 1, h) end
    end
    log("hand %s set", tostring(a[1]))
    for _, p in pairs(P.list) do local d = p.held; p.held = nil; ExecuteInGameThread(function() setHeld(p, d) end) end
    return true
end)
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_hands", function(_, a)
    -- dlt_mp_dev_hands <mode|auto> [pitch yaw roll]
    P.devHands = a[1] ~= "auto" and a[1] or nil
    if P.devHands and a[2] then
        P.devHands = { mode = a[1], rot = { tonumber(a[2]) or 0, tonumber(a[3]) or 0, tonumber(a[4]) or 0 } }
        if a[5] then P.devHands.at = { tonumber(a[5]) or 0, tonumber(a[6]) or 0, tonumber(a[7]) or 0 } end
        if a[8] then P.devHands.off = { tonumber(a[8]) or 0, tonumber(a[9]) or 0, tonumber(a[10]) or 0 } end
    end
    log("hands override %s %s", type(P.devHands) == "table" and P.devHands.mode or tostring(P.devHands),
        type(P.devHands) == "table" and table.concat(P.devHands.rot, ",") or "")
    for _, p in pairs(P.list) do local d = p.held; p.held = nil; ExecuteInGameThread(function() pcall(setHeld, p, d) end) end
    return true
end)
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_armpose", function(_, a)
    P.devArmPose = a[1] ~= "auto" and a[1] or nil
    for _, p in pairs(P.list) do if P.devArmPose then P.setArmPose(p, P.devArmPose) end end
    log("arm pose override %s", tostring(P.devArmPose))
    return true
end)
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_holdanim", function(_, a)
    local n = a[1] or "HoldingBox"
    P.HOLD = { anim = (n == "none" or n:find("/")) and n or (CLIPS .. n .. "." .. n), at = tonumber(a[2]) or 0, freeze = a[3] == "freeze", rate = 1 }
    log("hold anim %s at %s freeze %s", P.HOLD.anim, tostring(P.HOLD.at), tostring(P.HOLD.freeze))
    return true
end)

-- Dev: material / custom-primitive-data dump of the item in my hands vs the dev puppet's copy.
local function matLines(tag, comps)
    local out = {}
    for _, c in ipairs(comps) do
        pcall(function()
            local sm = c.StaticMesh
            if not (sm and sm:IsValid()) then return end
            local base = sm:GetFName():ToString()
            local n = 0
            pcall(function() n = c:GetNumMaterials() end)
            for i = 0, n - 1 do
                pcall(function()
                    local m = c:GetMaterial(i)
                    local cn = m:GetClass():GetFName():ToString()
                    local par = ""
                    pcall(function() par = m.Parent:GetFName():ToString() end)
                    local ps = {}
                    pcall(function() Core.forEach(m.ScalarParameterValues, function(_, pv) local v = pv:get()
                        ps[#ps + 1] = string.format("%s=%.3f", v.ParameterInfo.Name:ToString(), v.ParameterValue) end) end)
                    pcall(function() Core.forEach(m.VectorParameterValues, function(_, pv) local v = pv:get(); local q = v.ParameterValue
                        ps[#ps + 1] = string.format("%s=(%.2f,%.2f,%.2f,%.2f)", v.ParameterInfo.Name:ToString(), q.R, q.G, q.B, q.A) end) end)
                    pcall(function() Core.forEach(m.TextureParameterValues, function(_, pv) local v = pv:get()
                        ps[#ps + 1] = string.format("%s=tex:%s", v.ParameterInfo.Name:ToString(), v.ParameterValue:GetFName():ToString()) end) end)
                    out[#out + 1] = string.format("%s slot%d %s <%s> parent=%s %s", base, i, m:GetFName():ToString(), cn, par, table.concat(ps, " "))
                end)
            end
            local cpd = {}
            pcall(function() Core.forEach(c.CustomPrimitiveData.Data, function(_, e) cpd[#cpd + 1] = string.format("%.3f", e:get()) end) end)
            out[#out + 1] = string.format("%s cpd=[%s] scale=%s hidden=%s", base, table.concat(cpd, ","),
                v3(c:K2_GetComponentScale()), tostring(c.bHiddenInGame))
        end)
    end
    for _, l in ipairs(out) do log("[matdiff %s] %s", tag, l) end
    return out
end
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_matdiff", function()
    ExecuteInGameThread(function()
        local gm = Core.gameManager()
        local a = matLines("orig", actorComponents(gm.HoldingItem))
        local p = P.list.dev
        local comps = {}
        if p then for _, x in ipairs(p.parts or {}) do if x:IsValid() then comps[#comps + 1] = x.StaticMeshComponent end end end
        local b = matLines("copy", comps)
        local seen = {}
        for _, l in ipairs(b) do seen[l:gsub("MaterialInstanceDynamic_%d+", "MID")] = true end
        for _, l in ipairs(a) do if not seen[l:gsub("MaterialInstanceDynamic_%d+", "MID")] then log("[matdiff DIFF] orig only: %s", l) end end
    end)
    return true
end)

-- Dev: copy the look of the first NPC found (optionally of a given class) onto the dev puppet.
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_npclook", function(_, a)
    local classes = a[1] and { a[1] } or { "NPC_Dealer_base_C", "Char_Police_C", "Char_DistrGoon_C", "Char_Landlord_C",
        "NPC_Customer_HasteOrder_C", "NPC_Customer_Base_C", "Worker_base_New_C" }
    ExecuteInGameThread(function()
        local counts = {}
        for _, cls in ipairs(classes) do
            local list = FindAllOf(cls) or {}
            counts[#counts + 1] = cls .. "=" .. #list
            for _, actor in ipairs(list) do
                if actor:IsValid() and not P.devLook then
                    P.devLook = P.describeNpc(actor)
                    log("npclook from %s: %s", actor:GetFullName(), tostring(P.devLook))
                end
            end
        end
        log("npclook candidates: %s", table.concat(counts, " "))
    end)
    return true
end)

-- Dev: logs the loaded save slot and quits at once unless it is a DLTTEST copy.
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_slotguard", function()
    ExecuteInGameThread(function()
        local s = "?"
        pcall(function() s = FindFirstOf("DrugGI_C").SaveSlotName:ToString() end)
        local dir = "?"
        pcall(function() dir = Core.ksl():GetProjectSavedDirectory():ToString() end)
        log("slotguard: loaded slot %s, saved dir %s", s, dir)
        -- test pairs run with -saveddirsuffix=pN: their Saved_pN folder only holds DLTTEST copies
        if not (s:find("DLTTEST") or dir:find("Saved_p%d")) or s:find("My_Empire") then log("slotguard: NOT a test save, quitting"); Core.exec("quit") end
    end)
    return true
end)
local HB_ACTORS = "Actors_4_55AAC2234773BCDFF49A6EA44BB324A6"
RegisterConsoleCommandGlobalHandler("dlt_mp_dev_heldinfo", function(_, params)
    local slot = params and tonumber(params[1])
    ExecuteInGameThread(function()
        local gm = Core.gameManager()
        if not gm then log("heldinfo: not in game"); return end
        if slot then pcall(function() gm:SwitchHotbarSlot(slot) end) end
        ExecuteWithDelay(600, function()
            ExecuteInGameThread(function()
                local gm2 = Core.gameManager()
                if not gm2 then return end
                pcall(function()
                    local hl = gm2.HoldItemLocation
                    log("[hand] HoldItemLocation parent=%s rel=%s %s", pathOf(hl:GetAttachParent()), v3(hl.RelativeLocation), r3(hl.RelativeRotation))
                end)
                P.devDump(gm2.HoldingItem, "held" .. tostring(slot or ""))
                if params and params[2] == "all" then
                    local i = 0
                    pcall(function()
                        Core.forEach(gm2.HotbarSlots, function(si, elem)
                            Core.forEach(elem:get()[HB_ACTORS], function(_, sp)
                                local o
                                pcall(function() o = sp:get():Get() end)
                                if not (o and o.IsValid and o:IsValid()) then pcall(function() o = sp:get() end) end
                                i = i + 1
                                if i <= 12 then P.devDump(o, "hb" .. tostring(si)) end
                            end)
                        end)
                    end)
                end
            end)
        end)
    end)
    return true
end)

-- Every frame (a 1 ms loop runs once per engine tick): draw the puppets from their snapshot buffers.
local latCheck = 0
LoopInGameThreadWithDelay(1, function()
    local t = now()
    if t - latCheck > 5 then latCheck = t; latLog.on = Core.readFile(Core.DATA .. "latency_log.txt") ~= nil end
    if next(P.list) == nil then return end
    local ok, err = pcall(P.tick)
    if not ok then
        P.tickErrs = (P.tickErrs or 0) + 1
        if P.tickErrs <= 5 or P.tickErrs % 500 == 0 then log("puppet tick error #%d: %s", P.tickErrs, tostring(err)) end
    end
end)

return P