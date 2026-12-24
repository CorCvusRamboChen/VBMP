-- Remote player puppets: one actor per remote player, driven by received STATE samples.
-- Samples are stamped with local receive time and shown INTERP_DELAY behind, interpolated,
-- so uneven packet arrival still gives smooth motion (the ghost experiment proved the
-- spawn/drive part; this adds per-peer buffers, name tags and host-side extras).
--
-- Game/engine facts (build 23764881, CXXHeaderDump):
--   puppet mesh  /Game/ConversationGesturesAnimationPack/Demo/Characters/Mannequins/Meshes/SKM_Quinn_Simple
--                (origin at the feet, faces +Y -> yaw - 90, drop by the player's capsule half height)
--   UTextRenderComponent SetText(FText), SetWorldSize(float), SetHorizontalAlignment(EHorizTextAligment)
--   AActor::AddComponentByClass(Class, bManualAttachment, RelativeTransform, bDeferredFinish)
--   UWorldPartitionStreamingSourceComponent EnableStreamingSource()   (host: keep the remote
--     player's surroundings loaded, the local player already has one: CH_LimaCharacter_C)
--   UNavigationSystemV1::RegisterNavigationInvoker(Actor, TileGenerationRadius, TileRemovalRadius)
--     (host: navmesh is generated around invokers only; CH_LimaCharacter_C has NavigationInvoker)

local M = {}

local INTERP_DELAY = 0.12        -- seconds behind the newest sample
local KEEP = 1.5                 -- seconds of samples kept
local MAX_EXTRAPOLATE = 0.25     -- hold position if packets stop for longer than this
local JUMP = 1500                -- units between two samples: a teleport, not a run - no gliding through the map
local GONE_AFTER = 5             -- s without a position: loading or in a menu, not standing there
local PUPPET_MESH = "/Game/ConversationGesturesAnimationPack/Demo/Characters/Mannequins/Meshes/SKM_Quinn_Simple.SKM_Quinn_Simple"
-- Teammate body (user 2026-12-16: "要能够看到互相人物的形象，可以从怪物那边改造"): the Ranger
-- enemy's mesh and its own locomotion animations, played as single animations (no AnimBP, no
-- enemy actor: a real enemy would join enemy pools, mission counts and the client's removal of
-- local enemies). Covered with the glowing ice overlay so it never reads as an enemy (self-test
-- 2026-12-16, screenshots 77-79 and ice.png: plain it is a black robot with red lights).
local BODY_MESH = "/Game/ProjectLima/Meshes/Enemies/Ranger/SK_Ranger.SK_Ranger"
local BODY_OVERLAY = "/Game/ElementalOverlays/Ice/BaseMaterial/M_IceOverlay2.M_IceOverlay2"
local ANIM_DIR = "/Game/ProjectLima/Animations/AnimationExports/Enemies/Ranger/AS_ENM_Ranger_"
local ANIMS = { "Idle", "Walk_F", "Walk_B", "Walk_L", "Walk_R", "Run_F", "Run_B", "Run_L", "Run_R",
    "Run_FL", "Run_FR", "Run_BL", "Run_BR", "Fall_Loop_Up", "Fall_Loop_Down", "Attack_Primary",
    "Stagger_Start", "Stagger_Loop", "Stagger_End" }     -- hit hard, downed, back on their feet
-- Downed: there is no clip of a Ranger on the ground (or of any figure this size, 2026-12-24), so
-- the body falls over by code: tilted forward about its feet while Stagger_Start plays, lying on
-- the ground with Stagger_Loop, back up with Stagger_End.
local LIE_ROLL, LIE_UP, LIE_BACK = 80, 25, 85      -- degrees, units off the ground, units moved back
local FALL_TIME, RISE_TIME = 0.6, 0.8              -- s; about as long as the two clips
local CRAWL_SPEED = 25
local WALK_SPEED, RUN_SPEED, AIR_SPEED = 40, 330, 300     -- units / s
local NEAR_HIDE = 150             -- a body inside us is hidden (we load the same save spot)
local FALLBACK_MESH = "/Engine/BasicShapes/Cylinder.Cylinder"
local MOVABLE = 2                -- EComponentMobility::Movable
local IDENTITY = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = 0, Y = 0, Z = 0 }, Scale3D = { X = 1, Y = 1, Z = 1 } }
local NAME_HEIGHT, NAME_LYING = 245, 90     -- where the HUD writes the name: units above the feet

local function valid(o) return o ~= nil and o:IsValid() end

local findOrLoad = require("loading").get       -- object, or nil and "loading" / "missing"

local function lerp(a, b, t) return a + (b - a) * t end
local function lerpYaw(a, b, t) return a + ((b - a + 540) % 360 - 180) * t end

function M.new(log)
    local P = { peers = {}, isHost = false }

    local function spawnActor(world, className, at)
        local cls = StaticFindObject("/Script/Engine." .. className)
        if not valid(cls) then return nil end
        local ok, actor = pcall(function()
            return world:SpawnActor(cls, { X = at.X, Y = at.Y, Z = at.Z }, { Pitch = 0, Yaw = 0, Roll = 0 })
        end)
        if ok and valid(actor) then return actor end
        local statics = StaticFindObject("/Script/Engine.Default__GameplayStatics")
        local xf = { Rotation = IDENTITY.Rotation, Translation = { X = at.X, Y = at.Y, Z = at.Z }, Scale3D = IDENTITY.Scale3D }
        local deferred = statics:BeginDeferredActorSpawnFromClass(world, cls, xf, 1, nil, 0)
        if not valid(deferred) then return nil end
        return statics:FinishSpawningActor(deferred, xf, 0)
    end

    -- Every side: a streaming source keeps the remote player's surroundings loaded (the host
    -- simulates enemies there; a client may be teleported there when the host enters a new
    -- region - regionsync.lua - and must not land in unloaded space).
    -- Host only: the navmesh invoker the local character carries (enemies path around them).
    local function addHostExtras(actor)
        local cls = StaticFindObject("/Script/Engine.WorldPartitionStreamingSourceComponent")
        local ok, comp = pcall(function() return actor:AddComponentByClass(cls, false, IDENTITY, false) end)
        if ok and valid(comp) then
            pcall(function() comp:EnableStreamingSource() end)
            log("puppet extra: streaming source on " .. actor:GetFName():ToString())
        else
            log("puppet extra: streaming source FAILED: " .. tostring(comp))
        end
        if not P.isHost then return end
        local nav = StaticFindObject("/Script/NavigationSystem.Default__NavigationSystemV1")
        local okNav, err = pcall(function() nav:RegisterNavigationInvoker(actor, 3000, 5000) end)
        log("host extra: navigation invoker " .. (okNav and "registered" or ("FAILED: " .. tostring(err))))
    end

    -- Clips are looked up by path every time, never kept as objects: a level change lets the
    -- engine collect assets nothing else holds, and a kept object then is a dangling pointer
    -- (after the client loaded the host world it hung, the run before crashed - 2026-12-16).
    local function clip(name)
        local a = findOrLoad(ANIM_DIR .. name .. ".AS_ENM_Ranger_" .. name)
        return valid(a) and a or nil
    end
    local anims = {}
    for _, n in ipairs(ANIMS) do anims[n] = true end

    local function spawnPuppet(peer, world, at)
        local body = findOrLoad(BODY_MESH)
        local mesh = valid(body) and body or findOrLoad(PUPPET_MESH)
        local actor
        if valid(mesh) then
            actor = spawnActor(world, "SkeletalMeshActor", at)
            if valid(actor) then
                local c = actor.SkeletalMeshComponent
                c:SetMobility(MOVABLE)
                c:SetSkeletalMeshAsset(mesh)
                peer.kind = "mannequin"
                if valid(body) then
                    peer.kind = "body"
                    local overlay = findOrLoad(BODY_OVERLAY)
                    if valid(overlay) then pcall(function() c:SetOverlayMaterial(overlay) end) end
                    pcall(function() c:SetCastShadow(true) end)
                    peer.anim = nil
                    local idle = clip("Idle")
                    if idle then
                        -- the first PlayAnimation creates the anim instance: here, outside any hook
                        local okA = pcall(function() c:PlayAnimation(idle, true) end)
                        if okA then peer.anim = "Idle" end
                    end
                end
            end
        end
        if not valid(actor) then
            local cyl = findOrLoad(FALLBACK_MESH)
            actor = spawnActor(world, "StaticMeshActor", at)
            if not valid(actor) or not valid(cyl) then return nil end
            actor.StaticMeshComponent:SetMobility(MOVABLE)
            actor.StaticMeshComponent:SetStaticMesh(cyl)
            actor:SetActorScale3D({ X = 0.7, Y = 0.7, Z = 1.8 })
            peer.kind = "cylinder"
        end
        actor:SetActorEnableCollision(false)
        addHostExtras(actor)
        log(string.format("puppet for %s (%s): %s", peer.name or "?", peer.kind, actor:GetFullName()))
        return actor
    end

    local function peerOf(id)
        local p = P.peers[id]
        if not p then
            p = { id = id, samples = {}, name = "Player" .. tostring(id):sub(-4), level = nil }
            P.peers[id] = p
        end
        return p
    end

    function P.setName(id, name)
        local p = peerOf(id)
        p.name = name
    end

    function P.setDowned(id, downed) peerOf(id).downed = downed end

    function P.setLevel(id, level) peerOf(id).level = level end

    function P.push(id, now, x, y, z, yaw, pitch)
        local s = peerOf(id).samples
        local l = s[#s]
        if l and (l.X - x) ^ 2 + (l.Y - y) ^ 2 + (l.Z - z) ^ 2 > JUMP * JUMP then
            for i = #s, 1, -1 do s[i] = nil end
        end
        table.insert(s, { t = now, X = x, Y = y, Z = z, Yaw = yaw, Pitch = pitch })
        local cutoff = now - KEEP
        while #s > 2 and s[2].t < cutoff do table.remove(s, 1) end
    end

    function P.remove(id)
        local p = P.peers[id]
        if p and valid(p.actor) then pcall(function() p.actor:K2_DestroyActor() end) end
        P.peers[id] = nil
    end

    function P.clear()
        for id in pairs(P.peers) do P.remove(id) end
    end

    -- A new world (also a reload of the same level, as after a defeat) took the actors with it.
    -- IsValid stays true for them for a while, so nothing made new ones and teammates were
    -- invisible for the rest of the run (dual test 2026-12-24). Do not touch them, just forget them.
    function P.worldChanged()
        for _, p in pairs(P.peers) do
            p.actor, p.wantSpawn, p.anim, p.animError = nil, nil, nil, nil
            p.lie, p.lieAt, p.wasDowned, p.clipUntil = nil, nil, nil, nil
            p.bodyShown, p.avatarUp = false, false
        end
    end

    local function sampleAt(s, rt)
        local n = #s
        if n == 0 then return nil end
        if rt >= s[n].t then return s[n] end
        if rt <= s[1].t then return s[1] end
        for i = n, 2, -1 do
            local a, b = s[i - 1], s[i]
            if a.t <= rt then
                local t = (b.t == a.t) and 1 or (rt - a.t) / (b.t - a.t)
                return { X = lerp(a.X, b.X, t), Y = lerp(a.Y, b.Y, t), Z = lerp(a.Z, b.Z, t), Yaw = lerpYaw(a.Yaw, b.Yaw, t),
                         Pitch = lerp(a.Pitch or 0, b.Pitch or 0, t) }
            end
        end
        return s[1]
    end

    -- Spawning (asset load + SpawnActor + AddComponentByClass) must not run inside the
    -- ReceiveTick hook: doing it there froze the game thread (deadlock, 2026-11-04). It runs
    -- from the network loop (a plain ExecuteInGameThread task), like the working 1a ghost.
    -- ctx: { now, world }
    function P.spawnPending(ctx)
        for _, p in pairs(P.peers) do
            local _, why = nil, nil
            if p.wantSpawn and not valid(p.actor) then _, why = findOrLoad(BODY_MESH) end
            if p.wantSpawn and not valid(p.actor) and valid(ctx.world) and why ~= "loading" then
                p.actor = spawnPuppet(p, ctx.world, p.wantSpawn)
                p.wantSpawn = nil
            end
        end
    end

    -- Locomotion for the body: velocity from the newest samples (the network rate, smoothed),
    -- direction relative to where the teammate faces, then idle / walk / run / falling. Only a
    -- change of clip calls PlayAnimation. Runs from the network loop (P.animateAll), NOT from the
    -- ReceiveTick hook: PlayAnimation there crashed the client (access violation inside a call
    -- from Lua, dual test 2026-12-16) - the first call creates the single-node anim instance.
    local function animate(p, s, now)
        local smp = p.samples
        local n = #smp
        local vx, vy, vz = 0, 0, 0
        if n >= 2 then
            local a, b = smp[math.max(1, n - 3)], smp[n]
            local dt = b.t - a.t
            if dt > 0.01 then vx, vy, vz = (b.X - a.X) / dt, (b.Y - a.Y) / dt, (b.Z - a.Z) / dt end
            if now - b.t > 0.5 then vx, vy, vz = 0, 0, 0 end      -- no news: stand still
        end
        local speed = math.sqrt(vx * vx + vy * vy)
        local want
        local down = p.downed == true
        if down ~= (p.wasDowned or false) then
            p.wasDowned = down
            p.clipUntil = now + (down and FALL_TIME or RISE_TIME)
        end
        local turning = p.clipUntil and now < p.clipUntil      -- falling or getting up
        -- a shot from this teammate (avatars.lua sets fireTicks) shows as the Ranger's own attack clip
        if turning then want = down and "Stagger_Start" or "Stagger_End"
        elseif down then want = speed > CRAWL_SPEED and "Walk_F" or "Stagger_Loop"
        elseif (p.fireTicks or 0) > 0 then
            p.fireTicks = p.fireTicks - 1
            want = "Attack_Primary"
        elseif vz > AIR_SPEED then want = "Fall_Loop_Up"
        elseif vz < -AIR_SPEED then want = "Fall_Loop_Down"
        elseif speed < WALK_SPEED then want = "Idle"
        else
            local rel = (math.deg(math.atan(vy, vx)) - (s.Yaw or 0) + 540) % 360 - 180   -- 0 ahead, 90 right
            local run = speed >= RUN_SPEED
            local dir
            if run then
                local dirs = { "F", "FR", "R", "BR", "B", "BL", "L", "FL" }
                dir = dirs[(math.floor((rel + 22.5) / 45) % 8) + 1]
            else
                local dirs = { "F", "R", "B", "L" }
                dir = dirs[(math.floor((rel + 45) / 90) % 4) + 1]
            end
            want = (run and "Run_" or "Walk_") .. dir
        end
        if want ~= p.anim and anims[want] then
            local a = clip(want)
            if a then
                p.anim = want
                p.actor.SkeletalMeshComponent:PlayAnimation(a, not turning)
                P.clipChanges = (P.clipChanges or 0) + 1
                if P.clipChanges <= 20 then
                    log(string.format("puppet body %s: %s (%.0f u/s)", tostring(p.name), want, speed))
                end
            end
        end
    end

    -- Network loop: pick each shown body's clip (see animate).
    function P.animateAll(now)
        for _, p in pairs(P.peers) do
            if p.kind == "body" and p.bodyShown and valid(p.actor) and p.cur then
                local ok, err = pcall(animate, p, p.cur, now)
                if not ok and not p.animError then p.animError = true; log("puppet body animation failed: " .. tostring(err)) end
            end
        end
    end

    -- 0 standing .. 1 on the ground, moved a little every frame (avatars.lua lowers the gun with it)
    local function lieStep(p, now)
        local dt = math.max(0, math.min(now - (p.lieAt or now), 0.1))
        p.lieAt = now
        local goal = p.downed and 1 or 0
        local l = p.lie or goal                                -- first sight of them: no fall to show
        if l < goal then l = math.min(goal, l + dt / FALL_TIME)
        elseif l > goal then l = math.max(goal, l - dt / RISE_TIME) end
        p.lie = l
        return l * l * (3 - 2 * l)
    end

    -- Per-frame, from the ReceiveTick hook: only moves puppets that already exist.
    -- ctx: { now, level, halfHeight, cameraYaw }
    function P.tick(ctx)
        for _, p in pairs(P.peers) do
            local s = sampleAt(p.samples, ctx.now - INTERP_DELAY)
            local sameLevel = (p.level == nil or ctx.level == nil or p.level == ctx.level)
                and #p.samples > 0 and ctx.now - p.samples[#p.samples].t < GONE_AFTER
            p.cur = (s and sameLevel) and s or nil      -- avatars.lua follows this pose
            if s and sameLevel then
                if not valid(p.actor) then p.wantSpawn = { X = s.X, Y = s.Y, Z = s.Z } end
                if valid(p.actor) then
                    local z, yaw = s.Z, s.Yaw
                    if p.kind == "mannequin" or p.kind == "body" then z, yaw = z - ctx.halfHeight, yaw - 90 end
                    p.actor:SetActorHiddenInGame(false)
                    -- The body is the teammate's figure; the old mannequin gave way to the arms and
                    -- gun (avatars.lua). Either way a teammate standing inside us is hidden.
                    -- (real state, not a cached flag: the puppet actor is remade after a level load)
                    local want = (p.kind == "body") or not p.avatarUp
                    if want and ctx.me then
                        local dx, dy, dz = ctx.me.X - s.X, ctx.me.Y - s.Y, ctx.me.Z - s.Z
                        if dx * dx + dy * dy + dz * dz < NEAR_HIDE * NEAR_HIDE then want = false end
                    end
                    p.bodyShown = (p.kind == "body") and want
                    for _, f in ipairs({ "SkeletalMeshComponent", "StaticMeshComponent" }) do
                        pcall(function()
                            local c = p.actor[f]
                            if c:IsVisible() ~= want then c:SetVisibility(want, false) end
                        end)
                    end
                    local x, y = s.X, s.Y
                    local lie = p.kind == "body" and lieStep(p, ctx.now) or 0
                    if lie > 0 then
                        local a = math.rad(s.Yaw)
                        x, y, z = x - math.cos(a) * LIE_BACK * lie, y - math.sin(a) * LIE_BACK * lie, z + LIE_UP * lie
                    end
                    p.actor:K2_SetActorLocationAndRotation({ X = x, Y = y, Z = z }, { Pitch = 0, Yaw = yaw, Roll = LIE_ROLL * lie }, false, {}, true)
                    p.nameAt = { X = s.X, Y = s.Y, Z = s.Z - ctx.halfHeight + NAME_HEIGHT + (NAME_LYING - NAME_HEIGHT) * lie }
                    p.stale = (ctx.now - p.samples[#p.samples].t) > MAX_EXTRAPOLATE + INTERP_DELAY
                end
            elseif valid(p.actor) then
                p.actor:SetActorHiddenInGame(true)
            end
        end
    end

    return P
end

return M
