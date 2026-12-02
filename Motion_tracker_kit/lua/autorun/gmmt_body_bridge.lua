-- GMMT Webcam Body Tracking bridge (shared: client + server)
-- Install: addons/<your_addon>/lua/autorun/gmmt_body_bridge.lua   (NOT in the client folder - the server needs it too)
--
-- GMMT's Body tab (webcam + MediaPipe) writes a 20-joint Kinect-style skeleton to
-- garrysmod/data/gmmt_body_tracking.txt. This file sends it to the server.
--
-- It does NOT need a Kinect, the Kinect driver (rekinect) or the game's motion sensor at all:
--   * Right-click a ragdoll -> "Control with Webcam (GMMT)". Converted models (Kinect converter)
--     are driven directly from the webcam data; other models use the stock Kinect controller.
--   * Player:MotionSensorPos() is also made to return the webcam skeleton while it is on, so
--     Kinect-based tools keep working.
--
-- Turn it on:  console  gmmt_body 1   (or "Webcam Body Tracking" in the GMMT Hub / SMH tool strip).
-- Problems?    console  gmmt_body_debug

local NET_NAME = "GMMT_BodyJoints"
local NET_ACK = "GMMT_BodyAck"

-- joint order of the file (same as the Kinect converter's test rig)
local ORDER = {
    "HIP", "SPINE", "SHOULDER", "HEAD",
    "SHOULDER_LEFT", "ELBOW_LEFT", "WRIST_LEFT", "HAND_LEFT",
    "SHOULDER_RIGHT", "ELBOW_RIGHT", "WRIST_RIGHT", "HAND_RIGHT",
    "HIP_LEFT", "KNEE_LEFT", "ANKLE_LEFT", "FOOT_LEFT",
    "HIP_RIGHT", "KNEE_RIGHT", "ANKLE_RIGHT", "FOOT_RIGHT",
}

-- Without a Kinect driver the game may not define SENSORBONE; these are the standard Kinect v1 numbers.
if SENSORBONE == nil then
    SENSORBONE = {}
    for i, name in ipairs(ORDER) do SENSORBONE[name] = i - 1 end
end

GMMT = GMMT or {}
GMMT.Body = GMMT.Body or {}
local Body = GMMT.Body

-- ---------------------------------------------------------------------------
-- Right-click property (shared). Works without any Kinect hardware or driver.
-- ---------------------------------------------------------------------------
properties.Add("gmmt_webcam_control", {
    MenuLabel = "Control with Webcam (GMMT)",
    Order = 2502,
    MenuIcon = "icon16/camera.png",
    Filter = function(self, ent, ply)
        if not IsValid(ent) or not ent:IsRagdoll() then return false end
        return gamemode.Call("CanProperty", ply, "gmmt_webcam_control", ent) and true or false
    end,
    Action = function(self, ent)
        local function send()
            if not IsValid(ent) then return end
            self:MsgStart()
            net.WriteEntity(ent)
            self:MsgEnd()
        end
        if GetConVar("gmmt_body"):GetBool() then
            send()
        else
            RunConsoleCommand("gmmt_body", "1")       -- turn the webcam link on first, then ask the server
            timer.Simple(0.4, send)
        end
    end,
    Receive = function(self, length, ply)
        local ent = net.ReadEntity()
        if not self:Filter(ent, ply) then return end
        if Body.ServerControl then Body.ServerControl(ply, ent) end
    end,
})

if SERVER then
    AddCSLuaFile()
    util.AddNetworkString(NET_NAME)
    util.AddNetworkString(NET_ACK)

    local state = {}   -- player -> { t, raw = { [SENSORBONE.x] = Vector }, last = SysTime(), count = packets this second, told = bool }

    local PLAYER = FindMetaTable("Player")
    local original = PLAYER.MotionSensorPos

    -- A webcam player's joints are served instead of the Kinect's. Everyone else is untouched.
    function PLAYER:MotionSensorPos(bone)
        local st = state[self]
        if st then
            local v = st.raw[bone]
            return v and Vector(v) or Vector()
        end
        if original then return original(self, bone) end
        return Vector()
    end

    net.Receive(NET_NAME, function(_, ply)
        if not IsValid(ply) then return end
        if not net.ReadBool() then
            state[ply] = nil
            return
        end
        local now = SysTime()
        local prev = state[ply]
        if prev and now - prev.last < 0.01 then return end    -- at most ~100 packets per second
        local raw = {}
        for i = 1, #ORDER do
            local v = net.ReadVector()
            if v:LengthSqr() > 100 or v.x ~= v.x or v.y ~= v.y or v.z ~= v.z then return end   -- junk: ignore this packet
            v.x = v.x + 2               -- stand 2 m in front of the "sensor" like a real Kinect user (the converter treats joints near the origin as "body lost")
            v:Rotate(Angle(0, 90, 0))   -- "world-like" (x forward, y left, z up) -> raw sensor space, as the converter expects
            raw[SENSORBONE[ORDER[i]]] = v
        end
        -- optional: 4 knuckle points (left pinky/index, right pinky/index) for the hands' twist -> slots 30..33
        if net.ReadBool() then
            for i = 0, 3 do
                local v = net.ReadVector()
                if v:LengthSqr() > 100 or v.x ~= v.x or v.y ~= v.y or v.z ~= v.z then return end
                v.x = v.x + 2
                v:Rotate(Angle(0, 90, 0))
                raw[30 + i] = v
            end
        end
        local st = prev or { count = 0, total = 0 }
        st.t, st.last = CurTime(), now
        -- the newest packet is a target; a per-tick filter below glides to it so the motion is smooth
        -- even though packets arrive at ~30/s and the server ticks faster
        st.target = raw
        if not st.raw then
            st.raw = {}
            for k, v in pairs(raw) do st.raw[k] = Vector(v) end
        end
        st.count = st.count + 1
        st.total = st.total + 1
        state[ply] = st
        if not prev then print("[GMMT] Receiving webcam body data from " .. ply:Nick()) end
    end)

    local followCv = CreateConVar("gmmt_body_follow", "30", FCVAR_ARCHIVE,
        "How fast the webcam skeleton follows the newest data (higher = quicker but jerkier, 0 = no filtering)")
    hook.Add("Think", "GMMTBodyFollow", function()
        local rate = followCv:GetFloat()
        local k = rate > 0 and (1 - math.exp(-FrameTime() * rate)) or 1
        for _, st in pairs(state) do
            local tg, cur = st.target, st.raw
            if tg and cur then
                for b, v in pairs(tg) do
                    local c = cur[b]
                    if c then
                        c.x = c.x + (v.x - c.x) * k
                        c.y = c.y + (v.y - c.y) * k
                        c.z = c.z + (v.z - c.z) * k
                    else
                        cur[b] = Vector(v)
                    end
                end
            end
        end
    end)

    -- tell each webcam player how many packets arrived (so the client can show "server receiving")
    timer.Create("GMMTBodyAck", 1, 0, function()
        for ply, st in pairs(state) do
            if IsValid(ply) then
                net.Start(NET_ACK, true)
                net.WriteUInt(math.min(st.count, 65535), 16)
                net.Send(ply)
                st.count = 0
            else
                state[ply] = nil
            end
        end
    end)

    hook.Add("PlayerDisconnected", "GMMTBodyBridge", function(ply) state[ply] = nil end)

    -- joint getter for the Kinect converter (bypasses Player:MotionSensorPos completely)
    local function getter(ply)
        return function(i)
            local st = state[ply]
            local v = st and st.raw[i]
            return v and Vector(v) or Vector()
        end
    end

    -- Start / stop controlling a ragdoll from the webcam.
    function Body.ServerControl(ply, ent)
        local RT = Kinect_Retarget
        local mdl = ent:GetModel()
        local converted = RT and RT.Start and (RT.models[mdl] or (RT.LoadSaved and RT.LoadSaved(mdl)))

        if converted then
            if RT.active[ent] then
                RT.Stop(ent)
                ply:ChatPrint("[GMMT] Stopped controlling that ragdoll.")
                return
            end
            local ok, msg = RT.Start(ent, ply, getter(ply))
            if not ok then ply:ChatPrint("[GMMT] " .. tostring(msg)) return end
            -- the first packets can take a moment after the webcam link is switched on: check again shortly
            timer.Simple(2, function()
                if IsValid(ply) and not state[ply] then
                    ply:ChatPrint("[GMMT] Still no webcam data. Is GMMT's Body tab tracking (skeleton visible in its preview)? Console: gmmt_body_debug")
                end
            end)
            return
        end

        -- not converted: the stock Kinect controller (fine for the standard Half-Life 2 / ValveBiped ragdolls)
        if IsValid(ent.MotionSensorController) then
            ent.MotionSensorController:Remove()
            ent.MotionSensorController = nil
            ply:ChatPrint("[GMMT] Stopped controlling that ragdoll.")
            return
        end
        local stage = ents.Create("ragdoll_motion")
        if not IsValid(stage) then
            ply:ChatPrint("[GMMT] This model has not been converted yet: right-click it -> Convert Skeleton -> Apply Conversion, then try again.")
            return
        end
        stage:SetPos(ply:EyePos() + ply:EyeAngles():Forward() * 10)
        stage:SetAngles(Angle(0, ply:EyeAngles().y, 0))
        stage:SetController(ply)
        stage:SetTarget(ent)
        stage:Spawn()
        ent.MotionSensorController = stage
        undo.Create("ragdoll_motion")
            undo.AddEntity(stage)
            undo.SetPlayer(ply)
        undo.Finish()
        ply:ChatPrint("[GMMT] Using the standard controller. If the ragdoll does not move, convert it first: Convert Skeleton -> Apply Conversion.")
    end

    concommand.Add("gmmt_body_server_debug", function(ply)
        local out = (IsValid(ply) and function(...) ply:PrintMessage(HUD_PRINTCONSOLE, table.concat({ ... }, " ") .. "\n") end) or print
        out("---- GMMT body (server) ----")
        out("Kinect_Retarget (converter) loaded:", tostring(Kinect_Retarget ~= nil))
        local any = false
        for p, st in pairs(state) do
            any = true
            local hip, hand = st.raw[SENSORBONE.HIP], st.raw[SENSORBONE.HAND_LEFT]
            out(IsValid(p) and p:Nick() or "?", "packets:", st.total, "age:", string.format("%.2fs", CurTime() - st.t),
                "HIP", tostring(hip), "HAND_LEFT", tostring(hand))
        end
        if not any then out("No webcam data received from anyone.") end
    end)

    print("[GMMT] Body tracking bridge ready (server)")
    return
end

-- ===========================================================================
-- CLIENT
-- ===========================================================================
local DATA_FILE = "gmmt_body_tracking.txt"
local STALE_SECONDS = 2
local SEND_INTERVAL = 1 / 30

local cvOn = CreateClientConVar("gmmt_body", "0", false, false, "Use the GMMT webcam body tracker as the motion sensor")
local status = "Off"
local lastSend = 0
local fresh = false
local wasOn = false
local serverMissing = false
local ackAt, ackCount = 0, 0
local sentOk = 0

function Body.IsOn() return cvOn:GetBool() end
function Body.Status() return status end

net.Receive(NET_ACK, function()
    ackCount = net.ReadUInt(16)
    ackAt = CurTime()
end)

-- Make the sensor checks of Kinect tools believe a sensor is there while the webcam is in use.
-- (Optional: the "Control with Webcam" menu entry does not need this.)
local wrapped = false
local function wrapSensor()
    if wrapped or not motionsensor then return end
    wrapped = true
    local isAvailable, isActive, start, stop = motionsensor.IsAvailable, motionsensor.IsActive, motionsensor.Start, motionsensor.Stop
    function motionsensor.IsAvailable() if cvOn:GetBool() then return true end return isAvailable and isAvailable() or false end
    function motionsensor.IsActive() if cvOn:GetBool() then return true end return isActive and isActive() or false end
    function motionsensor.Start(...) if cvOn:GetBool() then return true end if start then return start(...) end end
    function motionsensor.Stop(...) if cvOn:GetBool() then return end if stop then return stop(...) end end
end
wrapSensor()
hook.Add("InitPostEntity", "GMMTBodyWrap", function() wrapSensor() timer.Simple(2, wrapSensor) end)

local function sendOff()
    pcall(function()
        net.Start(NET_NAME, true)
        net.WriteBool(false)
        net.SendToServer()
    end)
end

hook.Add("Think", "GMMTBodyBridge", function()
    local on = cvOn:GetBool()
    if on ~= wasOn then
        wasOn = on
        if on then
            serverMissing = false
            status = "Waiting for GMMT (Body tab)..."
            wrapSensor()
        else
            status = "Off"
            fresh = false
            sendOff()
        end
    end
    if not on then return end
    local now = CurTime()
    if now - lastSend < SEND_INTERVAL then return end
    lastSend = now

    local raw = file.Read(DATA_FILE, "DATA")
    local data = raw and raw ~= "" and util.JSONToTable(raw) or nil
    fresh = false
    if not data then
        status = "No data. Start tracking in GMMT's Body tab."
        return
    end
    if math.abs(os.time() - (data.t or 0)) > STALE_SECONDS then
        status = "GMMT body tracker is not running."
        return
    end
    local j = data.joints
    if not (istable(j) and #j >= #ORDER) then
        status = "No body in view."
        return
    end
    local ok = pcall(function()
        net.Start(NET_NAME, true)
        net.WriteBool(true)
        for i = 1, #ORDER do
            local p = j[i]
            net.WriteVector(Vector(p[1] or 0, p[2] or 0, p[3] or 0))
        end
        local ex = data.extra
        local hasEx = istable(ex) and #ex >= 4
        net.WriteBool(hasEx)
        if hasEx then
            for i = 1, 4 do
                local p = ex[i]
                net.WriteVector(Vector(p[1] or 0, p[2] or 0, p[3] or 0))
            end
        end
        net.SendToServer()
    end)
    if not ok then
        if not serverMissing then
            serverMissing = true
            chat.AddText(Color(255, 120, 120), "[GMMT] ", color_white, "The server does not have gmmt_body_bridge.lua, so webcam body tracking cannot be used here.")
        end
        status = "Server has no body bridge."
        RunConsoleCommand("gmmt_body", "0")
        return
    end
    sentOk = sentOk + 1
    fresh = true
    if CurTime() - ackAt < 2.5 then
        status = "Sending (server receiving " .. ackCount .. "/s)"
    else
        status = "Sending - waiting for the server to confirm"
    end
end)

-- Prints what is going on, for when nothing moves.
concommand.Add("gmmt_body_debug", function()
    print("---- GMMT body (client) ----")
    print("gmmt_body:", cvOn:GetBool(), "  status:", status)
    local exists = file.Exists(DATA_FILE, "DATA")
    print("data file garrysmod/data/" .. DATA_FILE .. ":", exists and "found" or "NOT FOUND (GMMT Body tab not started, or the data folder is wrong)")
    if exists then
        local data = util.JSONToTable(file.Read(DATA_FILE, "DATA") or "") or {}
        print("  age (s):", os.time() - (data.t or 0), "(should be 0-1 while tracking)")
        print("  joints:", istable(data.joints) and #data.joints or "none (no body in view)")
    end
    print("packets sent:", sentOk, "  server receiving per second:", (CurTime() - ackAt < 2.5) and ackCount or "no confirmation")
    print("converter loaded:", tostring(Kinect_Retarget ~= nil), "  motionsensor library:", tostring(motionsensor ~= nil))
    print("Server side: run  gmmt_body_server_debug  (single player / listen server) or ask the server owner.")
    RunConsoleCommand("gmmt_body_server_debug")
end)

-- GMMT Hub / SMH tool strip button
local function register()
    if not (SMHToolsHub and SMHToolsHub.Register) then return false end
    SMHToolsHub.Register({
        id = "gmmt_body",
        name = "Webcam Body Tracking",
        open = function() RunConsoleCommand("gmmt_body", "1") end,
        close = function() RunConsoleCommand("gmmt_body", "0") end,
        isOpen = function() return cvOn:GetBool() end,
        isActive = function() return cvOn:GetBool() and fresh end,
        status = function() return status end,
    })
    return true
end
hook.Add("InitPostEntity", "GMMTBodyRegister", function()
    timer.Simple(1, register)
    timer.Simple(5, register)
end)
timer.Simple(1, register)

print("[GMMT] Body tracking bridge ready (client) - turn on with: gmmt_body 1")
