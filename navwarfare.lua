--[[
================================================================================
  NAVAL WARFARE -- 3D BALLISTIC & INTERCEPT TRAJECTORY CALCULATOR (MATCHA VM)
================================================================================
  Optimized for Matcha external Luau VM:
    - Fixed pre-allocated Drawing pool (zero per-frame allocations).
    - Static HUD geometry written only on startup, viewport resize, or collapse.
    - Dynamic HUD text/colors throttled (~5 Hz) + dirty-checked (never rewrites
      unchanged strings/properties to the C++ overlay thread).
    - Per-frame kinematics & WorldToScreen run ONLY for the locked target;
      flat-trajectory weapons use 1 Line segment, curved arcs use 12.
    - All external Instance reads and WorldToScreen outputs are pcall/NaN/bounds
      guarded so destroyed vehicles or near-plane projections never crash Matcha.
    - Clean teardown: press [End] or run `_G.NavWarfareStop()`.
================================================================================
]]

-- Clean up any previous instance of this script before starting
if type(_G.NavWarfareStop) == "function" then
	pcall(_G.NavWarfareStop)
end

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local Workspace = game:GetService("Workspace")

local LocalPlayer = Players.LocalPlayer
local Mouse = LocalPlayer and LocalPlayer:GetMouse()

local FONT_MONO = (Drawing and Drawing.Fonts and Drawing.Fonts.Monospace) or 5
local FONT_BOLD = (Drawing and Drawing.Fonts and Drawing.Fonts.SystemBold) or 2

--------------------------------------------------------------------------------
-- CONFIGURATION
--------------------------------------------------------------------------------
local CONFIG = {
	-- Physics & scanning (Workspace.Gravity is not bound in Matcha)
	Gravity = 196.2,
	SeaLevelY = 0,
	ScanInterval = 0.5,             -- Seconds between collector workspace scans (snappy seat/gun switching)
	MaxFireDefer = 3.0,             -- Max seconds to defer Workspace scans while holding Fire (F)
	FireKey = 0x46,                 -- F key (deferred scan while firing to prevent stutters)
	HudRefreshInterval = 0.2,       -- Seconds between locked-target telemetry refreshes (~5 Hz)
	ListRefreshInterval = 0.8,      -- Seconds between target list distance/sort/row refreshes (~1.25 Hz)
	InputPollInterval = 0.025,      -- Seconds between WinAPI key/click polls (~40 Hz)
	SeatSearchRadius = 450,         -- Large enough for bow/stern AA turrets on Battleships & Carriers
	VelocitySmoothRate = 25,        -- Frame-rate independent exponential smoothing rate (Hz; higher = snappier)
	AccelSmoothRate = 6,            -- Exponential smoothing rate for turning-plane acceleration (Hz)
	MaxTargetAccel = 90,            -- Max clamped target acceleration (studs/s^2) to reject jitter
	AccelLeadDamping = 0.35,        -- Damping factor on quadratic lead at longer ToF
	PingCompScale = 0.5,            -- Multiplier on GetPingValue() (0.5 = one-way latency; prevents AA over-lead)
	BaseLatencySec = 0.05,          -- Extra lead for server spawn / interpolation delay (seconds)
	ShipAimYOffset = {              -- Hull-center Y offset above MainBody per ship class
		["Submarine"]     = 0,
		["Destroyer"]     = 3,
		["Cruiser"]       = 5,
		["Heavy Cruiser"] = 6,
		["Carrier"]       = 8,
		["Battleship"]    = 8,
	},
	KnownMaxHP = {                  -- Baseline max HP so already-damaged hulls/bases show accurate HP bar %
		["Carrier"]       = 10000,
		["Battleship"]    = 10000,
		["USDock"]        = 25000,
		["JapanDock"]     = 25000,
		["US Harbour"]    = 25000,
		["Japan Harbour"] = 25000,
	},
	ArcSegments = 12,               -- Pooled 2D line segments for curved ballistic arcs
	MaxLeadTime = 25,               -- Maximum intercept lookahead (seconds)
	MaxTorpedoTime = 60,            -- Maximum torpedo run time (seconds)
	BallisticIterations = 8,        -- Fixed-point iterations for gravity solver
	MaxVisibleRows = 8,             -- Fixed Drawing pool rows in HUD target list

	-- Windows Virtual-Key codes (for iskeypressed)
	-- https://learn.microsoft.com/en-us/windows/win32/inputdev/virtual-key-codes
	Keys = {
		LockCursor = 0x54,          -- T
		CycleTarget = 0x09,         -- Tab
		ClearTarget = 0x58,         -- X
		PlanePrevWeapon = 0x25,     -- Left Arrow (toggle Plane Cannon <-> CCIP / Torpedo)
		PlaneNextWeapon = 0x27,     -- Right Arrow (toggle Plane Cannon <-> CCIP / Torpedo)
		ToggleHUD = 0x48,           -- H
		StopScript = 0x23,          -- End
	},

	-- Weapon / seat profiles
	Weapons = {
		{
			id = "AA",
			name = "AA Gun",
			speed = 800,
			gravityScale = 0.0,
			inheritVelocity = 0.0,
			maxRange = 4500,
			isBomb = false,
			color = Color3.fromRGB(70, 235, 160),
			seatKeywords = { "sbturretseat", "aa", "antiair", "flak", "turret", "gunner" },
		},
		{
			id = "ShipTurret",
			name = "Ship Turret",
			speed = 800,
			gravityScale = 0.1667,
			inheritVelocity = 0.0,
			maxRange = 8000,
			isBomb = false,
			color = Color3.fromRGB(255, 185, 65),
			seatKeywords = { "battleship", "carrier", "cruiser", "destroyer", "cannon", "battery", "artillery" },
		},
		{
			id = "PlaneMG",
			name = "Plane Cannon",
			speed = 800,
			gravityScale = 0.0,
			inheritVelocity = 0.0,
			maxRange = 3500,
			isBomb = false,
			isFixedForward = true,
			color = Color3.fromRGB(95, 195, 255),
			seatKeywords = { "bomber", "torpedo bomber", "large bomber", "pilot", "plane", "fighter" },
		},
		{
			id = "PlaneBomb",
			name = "Plane Bomb (CCIP)",
			speed = 0,
			gravityScale = 1.0,
			inheritVelocity = 1.0,
			maxRange = 4000,
			isBomb = true,
			color = Color3.fromRGB(255, 105, 95),
			seatKeywords = { "bomber", "bomb" },
		},
		{
			id = "RPG",
			name = "RPG / Rocket",
			speed = 260,
			gravityScale = 0.0,
			inheritVelocity = 0.0,
			maxRange = 2500,
			isBomb = false,
			color = Color3.fromRGB(220, 130, 255),
			seatKeywords = { "rpg", "rocket", "launcher", "bazooka" },
		},
		{
			id = "Torpedo",
			name = "Torpedo",
			speed = 110,
			gravityScale = 0.0,
			inheritVelocity = 0.0,
			maxRange = 5000,
			isBomb = false,
			isTorpedo = true,
			color = Color3.fromRGB(65, 225, 235),
			seatKeywords = { "submarine", "torpedo" },
		},
	},
}

-- BasePart subclasses (Matcha's IsA is broken and always returns true)
local BASEPART_CLASSES = {
	Part = true,
	MeshPart = true,
	UnionOperation = true,
	WedgePart = true,
	CornerWedgePart = true,
	TrussPart = true,
	Seat = true,
	VehicleSeat = true,
	SpawnLocation = true,
	FlagStand = true,
	SkateboardPlatform = true,
}

local SEAT_CLASSES = {
	Seat = true,
	VehicleSeat = true,
}

local function isBasePart(inst)
	return inst ~= nil and BASEPART_CLASSES[inst.ClassName] == true
end

local function isModel(inst)
	return inst ~= nil and inst.ClassName == "Model"
end

local function isFolder(inst)
	return inst ~= nil and inst.ClassName == "Folder"
end

local function isSeat(inst)
	return inst ~= nil and SEAT_CLASSES[inst.ClassName] == true
end

--------------------------------------------------------------------------------
-- STATE
--------------------------------------------------------------------------------
local State = {
	running = true,
	targets = {},              -- Flat array of TargetEntry (swapped atomically by collector)
	targetMap = {},            -- [model.Address] = TargetEntry (swapped atomically)
	selectedAddr = nil,        -- Selected target's model.Address (never instance ref)
	filter = "All",            -- "All" | "Ship" | "Plane" | "Base"
	autoWeapon = true,
	weaponIndex = 1,
	hudCollapsed = false,
	dropdownOpen = false,
	weaponDropdownOpen = false,
	hudCustomX = nil,          -- Draggable HUD custom X/Y position (nil = default right-center)
	hudCustomY = nil,
	hudDragging = false,
	hudDragOffX = 0,
	hudDragOffY = 0,
	currentSeatName = "On Foot",
	speedDeltas = {},          -- Per-weapon-ID speed tuning offsets (preserved when switching weapons)
	pendingLockCursor = false,

	-- Cached by collector so RenderStepped never walks the DataModel tree
	shooterPart = nil,
	shooterTurrets = nil,      -- Array of main battery turret parts when driving a ship
	shooterAATurrets = nil,    -- Array of GunType="AA" turret parts when driving a ship
	shipTurretsById = nil,     -- [id] = { id, origin, rotPart, isAA, occObj, occupiedByOther, prevDot, prevY, moveScore, lastMoveTime }
	activeShipTurretId = nil,  -- Sticky ID of the active turret within the current gun group
	lastShipIsAA = nil,        -- Detects Main <-> AA switch to immediately reset active turret tracking
	lastTurretOccPoll = 0,     -- Throttles per-turret Occupant reads (~4 Hz instead of every frame)
	shipGunNumObj = nil,       -- Cached Ship.GunNum IntValue
	shipGunNumInit = nil,      -- Initial Ship.GunNum value when entering ship
	shipChangeGunBtn = nil,    -- Cached PlayerGui.ScreenGui.InfoFrame.ChangeGun TextButton
	shipChangeGunInitText = nil, -- Initial ChangeGun.Text when entering ship (Main Guns)
	shipVehAddr = nil,         -- Tracks which ship we entered so init values reset on new ship
	shipVehName = nil,         -- Cached ship name for live Turret #N HUD label
	planeVehAddr = nil,        -- Tracks which plane we are piloting (for Left/Right weapon toggle)
	planeVehName = nil,        -- "Bomber" | "Torpedo Bomber" | "Large Bomber"
	planeModeIdx = 1,          -- 1 = Plane Cannon, 2 = CCIP Bomb (or Torpedo on Torpedo Bomber)
	hasToolOverride = false,   -- True when an equipped Tool (e.g. RPG) overrides seat auto-weapon
	shooterHrp = nil,          -- Character HRP (used for handheld weapons like RPG)
	shooterVelPart = nil,
	shooterYOffset = 1.5,
	filteredSnapshot = {},

	-- Dirty / throttle flags to keep Drawing writes minimal
	hudDirty = true,
	listDirty = true,
	hudLayoutDirty = true,
	lastHudRefresh = 0,
	lastListRefresh = 0,
	lastInputPoll = 0,
	lastPingPoll = 0,
	pingSec = 0.1,
	lastViewportW = 0,
	lastViewportH = 0,
	lastCollapsed = nil,
	lastDropdownOpen = nil,
	lastWeaponDropdownOpen = nil,

	-- Cached weapon profile (avoids per-frame table allocation)
	cachedWeaponIdx = -1,
	cachedWeaponDelta = 0,
	cachedWeapon = nil,
}

--------------------------------------------------------------------------------
-- SAFE READ & VALIDATION HELPERS
--------------------------------------------------------------------------------
local function isValidVec3(v)
	if not v then return false end
	local x, y, z = v.X, v.Y, v.Z
	if x ~= x or y ~= y or z ~= z then return false end
	if math.abs(x) > 1e6 or math.abs(y) > 1e6 or math.abs(z) > 1e6 then return false end
	return true
end

local function isValidScreenPos(sp, vw, vh)
	if not sp then return false end
	local x, y = sp.X, sp.Y
	if x ~= x or y ~= y then return false end
	if x < -vw or x > vw * 2 or y < -vh or y > vh * 2 then return false end
	return true
end

-- Hoisted property readers (zero per-call closure allocations)
local function readPos(p) return p.Position end
local function readVel(p) return p.AssemblyLinearVelocity end
local function readLookVec(p) return p.CFrame.LookVector end

local function safePartPos(part)
	if not part then return nil end
	local ok, pos = pcall(readPos, part)
	if ok and isValidVec3(pos) then
		return pos
	end
	return nil
end

local function safePartVel(part)
	if not part then return nil end
	local ok, vel = pcall(readVel, part)
	if ok and isValidVec3(vel) then
		return vel
	end
	return nil
end

local function safePartLookVec(part)
	if not part then return nil end
	local ok, lv = pcall(readLookVec, part)
	if ok and isValidVec3(lv) and lv.Magnitude > 1e-4 then
		return lv.Unit
	end
	return nil
end

local function safeWorldToScreen(worldPos, vw, vh)
	if not isValidVec3(worldPos) then
		return nil, false
	end
	local sp, vis = WorldToScreen(worldPos)
	if vis and isValidScreenPos(sp, vw, vh) then
		return sp, true
	end
	return nil, false
end

local function matchesKeywords(str, keywords)
	if not str then return false end
	local lower = string.lower(str)
	for i = 1, #keywords do
		if string.find(lower, keywords[i], 1, true) then
			return true
		end
	end
	return false
end

local function getWeapon()
	local idx = State.weaponIndex
	local base = CONFIG.Weapons[idx] or CONFIG.Weapons[1]
	local delta = State.speedDeltas[base.id] or 0
	if State.cachedWeapon and State.cachedWeaponIdx == idx and State.cachedWeaponDelta == delta then
		return State.cachedWeapon
	end

	State.cachedWeaponIdx = idx
	State.cachedWeaponDelta = delta

	if delta == 0 or base.isBomb then
		State.cachedWeapon = base
	else
		State.cachedWeapon = {
			id = base.id,
			name = base.name,
			speed = math.max(20, base.speed + delta),
			gravityScale = base.gravityScale,
			inheritVelocity = base.inheritVelocity,
			maxRange = base.maxRange,
			isBomb = base.isBomb,
			isFixedForward = base.isFixedForward,
			isTorpedo = base.isTorpedo,
			color = base.color,
			seatKeywords = base.seatKeywords,
		}
	end
	return State.cachedWeapon
end

--------------------------------------------------------------------------------
-- BALLISTIC & INTERCEPT PHYSICS ENGINE
--------------------------------------------------------------------------------
local Trajectory = {}

local function predictTargetPos(targetPos, targetVel, targetAccel, t)
	if not targetAccel or targetAccel.Magnitude < 0.5 then
		return targetPos + targetVel * t
	end
	local tEff = t / (1 + CONFIG.AccelLeadDamping * t)
	return targetPos + targetVel * t + targetAccel * (0.5 * tEff * tEff)
end

function Trajectory.solveFlatIntercept(shooterPos, shooterVel, targetPos, targetVel, projSpeed, inheritFactor, targetAccel)
	if projSpeed <= 0 then
		return nil, "Invalid projectile speed"
	end

	local inheritVel = shooterVel * (inheritFactor or 0)
	local relPos = targetPos - shooterPos
	local relVel = targetVel - inheritVel

	local a = relVel:Dot(relVel) - (projSpeed * projSpeed)
	local b = 2 * relPos:Dot(relVel)
	local c = relPos:Dot(relPos)

	local t
	if math.abs(a) < 1e-6 then
		if b < -1e-6 then
			t = -c / b
		else
			return nil, "No intercept"
		end
	else
		local disc = b * b - 4 * a * c
		if disc < 0 then
			return nil, "Target outrunning shot"
		end
		local sqrtDisc = math.sqrt(disc)
		local t1 = (-b - sqrtDisc) / (2 * a)
		local t2 = (-b + sqrtDisc) / (2 * a)
		if t1 > 0 and t2 > 0 then
			t = math.min(t1, t2)
		elseif t1 > 0 then
			t = t1
		elseif t2 > 0 then
			t = t2
		else
			return nil, "No future intercept"
		end
	end

	-- Refine intercept time for turning targets (planes banking under acceleration)
	if targetAccel and targetAccel.Magnitude >= 0.5 then
		for _ = 1, 4 do
			local pPred = predictTargetPos(targetPos, targetVel, targetAccel, t) - inheritVel * t
			local newT = (pPred - shooterPos).Magnitude / projSpeed
			if math.abs(newT - t) < 1e-4 then
				t = newT
				break
			end
			t = newT
		end
	end

	if t > CONFIG.MaxLeadTime then
		return nil, "Exceeds max lead time"
	end

	local hitPos = predictTargetPos(targetPos, targetVel, targetAccel, t)
	local aimPos = hitPos - inheritVel * t
	local launchDir = aimPos - shooterPos
	local dist = launchDir.Magnitude
	if dist < 1e-4 then
		return nil, "Too close"
	end
	launchDir = launchDir / dist
	local launchVel = launchDir * projSpeed + inheritVel
	local clampedY = math.max(-1, math.min(1, launchDir.Y))
	local elevationDeg = math.deg(math.asin(clampedY))

	return {
		mode = (targetAccel and targetAccel.Magnitude >= 4) and "Curve Lead" or "Flat",
		timeOfFlight = t,
		interceptPos = hitPos,
		aimPos = aimPos,
		launchVel = launchVel,
		launchDir = launchDir,
		elevationDeg = elevationDeg,
		gravity = 0,
		distance = (hitPos - shooterPos).Magnitude,
	}, nil
end

local function solveStaticBallistic(origin, targetPoint, speed, g)
	local diff = targetPoint - origin
	local dx, dy, dz = diff.X, diff.Y, diff.Z
	local horizDist = math.sqrt(dx * dx + dz * dz)

	if horizDist < 1e-3 then
		if dy >= 0 then
			local disc = speed * speed - 2 * g * dy
			if disc < 0 then return nil end
			local t = (speed - math.sqrt(disc)) / g
			return Vector3.new(0, speed, 0), t, 90
		else
			local t = (-speed + math.sqrt(speed * speed - 2 * g * dy)) / g
			return Vector3.new(0, -speed, 0), t, -90
		end
	end

	local v2 = speed * speed
	local v4 = v2 * v2
	local rootTerm = v4 - g * (g * horizDist * horizDist + 2 * dy * v2)
	if rootTerm < 0 then
		return nil
	end

	local sqrtRoot = math.sqrt(rootTerm)
	local tanTheta = (v2 - sqrtRoot) / (g * horizDist)

	local theta = math.atan(tanTheta)
	local cosTheta = math.cos(theta)
	local sinTheta = math.sin(theta)
	if cosTheta < 1e-5 then
		return nil
	end

	local t = horizDist / (speed * cosTheta)
	local horizDir = Vector3.new(dx / horizDist, 0, dz / horizDist)
	local launchVel = horizDir * (speed * cosTheta) + Vector3.new(0, speed * sinTheta, 0)
	return launchVel, t, math.deg(theta)
end

function Trajectory.solveBallisticIntercept(shooterPos, shooterVel, targetPos, targetVel, projSpeed, gravity, inheritFactor, targetAccel)
	if gravity <= 1e-4 then
		return Trajectory.solveFlatIntercept(shooterPos, shooterVel, targetPos, targetVel, projSpeed, inheritFactor, targetAccel)
	end

	local inheritVel = shooterVel * (inheritFactor or 0)
	local dist0 = (targetPos - shooterPos).Magnitude
	local t = math.max(0.05, math.min(CONFIG.MaxLeadTime, dist0 / math.max(projSpeed, 1)))

	local launchVel, elevDeg
	local hitPos = targetPos

	for _ = 1, CONFIG.BallisticIterations do
		hitPos = predictTargetPos(targetPos, targetVel, targetAccel, t)
		local effectiveTarget = hitPos - inheritVel * t
		local lv, newT, deg = solveStaticBallistic(shooterPos, effectiveTarget, projSpeed, gravity)
		if not lv then
			return nil, "Out of ballistic range"
		end
		launchVel = lv
		elevDeg = deg
		if math.abs(newT - t) < 1e-4 then
			t = newT
			break
		end
		t = newT
		if t > CONFIG.MaxLeadTime then
			return nil, "Exceeds max lead time"
		end
	end

	if not launchVel then
		return nil, "Out of ballistic range"
	end

	hitPos = predictTargetPos(targetPos, targetVel, targetAccel, t)
	local totalLaunchVel = launchVel + inheritVel
	local launchDir = launchVel.Unit
	local aimPos = shooterPos + launchDir * (hitPos - shooterPos).Magnitude

	return {
		mode = "Direct Arc",
		timeOfFlight = t,
		interceptPos = hitPos,
		aimPos = aimPos,
		launchVel = totalLaunchVel,
		launchDir = launchDir,
		elevationDeg = elevDeg,
		gravity = gravity,
		distance = (hitPos - shooterPos).Magnitude,
	}, nil
end

function Trajectory.solveBombCCIP(shooterPos, shooterVel, targetPos, targetVel, gravity)
	local g = math.max(gravity, 1)
	local impactY = targetPos and targetPos.Y or CONFIG.SeaLevelY
	local dropHeight = shooterPos.Y - impactY
	if dropHeight <= 2 then
		return nil, "Too low for bomb drop"
	end

	local disc = shooterVel.Y * shooterVel.Y + 2 * g * dropHeight
	local tFall = (shooterVel.Y + math.sqrt(math.max(0, disc))) / g

	local impactPos = Vector3.new(
		shooterPos.X + shooterVel.X * tFall,
		impactY,
		shooterPos.Z + shooterVel.Z * tFall
	)

	if not targetPos then
		return {
			mode = "CCIP Dumb",
			timeOfFlight = tFall,
			interceptPos = impactPos,
			aimPos = impactPos,
			futureTargetPos = nil,
			missDistance = nil,
			launchVel = shooterVel,
			launchDir = shooterVel.Magnitude > 1 and shooterVel.Unit or Vector3.new(0, -1, 0),
			elevationDeg = -90,
			gravity = g,
			distance = (impactPos - shooterPos).Magnitude,
		}, nil
	end

	local tVel = targetVel or Vector3.zero
	local futureTarget = targetPos + tVel * tFall
	local missVector = Vector3.new(futureTarget.X - impactPos.X, 0, futureTarget.Z - impactPos.Z)
	local missDist = missVector.Magnitude

	return {
		mode = "CCIP Bomb",
		timeOfFlight = tFall,
		interceptPos = impactPos,
		aimPos = impactPos,
		futureTargetPos = futureTarget,
		missDistance = missDist,
		launchVel = shooterVel,
		launchDir = shooterVel.Magnitude > 1 and shooterVel.Unit or Vector3.new(0, -1, 0),
		elevationDeg = -90,
		gravity = g,
		distance = (impactPos - shooterPos).Magnitude,
	}, nil
end

function Trajectory.solveTorpedoIntercept(shooterPos, targetPos, targetVel, torpSpeed, maxRange)
	if torpSpeed <= 0 then
		return nil, "Invalid torpedo speed"
	end
	local seaY = CONFIG.SeaLevelY
	local sPos = Vector3.new(shooterPos.X, seaY, shooterPos.Z)
	local tPos = Vector3.new(targetPos.X, seaY, targetPos.Z)
	local tVel = Vector3.new(targetVel.X, 0, targetVel.Z)

	local relPos = tPos - sPos
	local a = tVel:Dot(tVel) - (torpSpeed * torpSpeed)
	local b = 2 * relPos:Dot(tVel)
	local c = relPos:Dot(relPos)

	local t
	if math.abs(a) < 1e-6 then
		if b < -1e-6 then
			t = -c / b
		else
			return nil, "No torpedo intercept"
		end
	else
		local disc = b * b - 4 * a * c
		if disc < 0 then
			return nil, "Target outrunning torpedo"
		end
		local sqrtDisc = math.sqrt(disc)
		local t1 = (-b - sqrtDisc) / (2 * a)
		local t2 = (-b + sqrtDisc) / (2 * a)
		if t1 > 0 and t2 > 0 then
			t = math.min(t1, t2)
		elseif t1 > 0 then
			t = t1
		elseif t2 > 0 then
			t = t2
		else
			return nil, "No future intercept"
		end
	end

	if t > CONFIG.MaxTorpedoTime then
		return nil, "Exceeds max torpedo time"
	end

	local hitPos = tPos + tVel * t
	local diff = hitPos - sPos
	local dist = diff.Magnitude
	if dist < 1e-3 then
		return nil, "Too close"
	end
	if maxRange and dist > maxRange then
		return nil, "Out of torpedo range"
	end

	local launchDir = diff / dist
	return {
		mode = "Torpedo",
		timeOfFlight = t,
		interceptPos = hitPos,
		aimPos = hitPos,
		seaOrigin = sPos,
		launchVel = launchDir * torpSpeed,
		launchDir = launchDir,
		elevationDeg = 0,
		gravity = 0,
		distance = dist,
	}, nil
end

function Trajectory.solveTorpedoDumb(originPos, forwardDir, torpSpeed, maxRange)
	if not forwardDir or torpSpeed <= 0 then
		return nil, "No heading"
	end
	local horiz = Vector3.new(forwardDir.X, 0, forwardDir.Z)
	if horiz.Magnitude < 1e-4 then
		return nil, "No horizontal heading"
	end
	horiz = horiz.Unit
	local seaY = CONFIG.SeaLevelY
	local sPos = Vector3.new(originPos.X, seaY, originPos.Z)
	local runDist = math.min(maxRange or 5000, 3000)
	local tRun = runDist / torpSpeed
	local endPos = sPos + horiz * runDist
	return {
		mode = "Torpedo Track",
		timeOfFlight = tRun,
		interceptPos = endPos,
		aimPos = endPos,
		seaOrigin = sPos,
		actualTorpEnd = endPos,
		launchVel = horiz * torpSpeed,
		launchDir = horiz,
		elevationDeg = 0,
		gravity = 0,
		distance = runDist,
	}, nil
end

function Trajectory.solveFixedBoresight(originPos, shooterVel, noseDir, projSpeed, gravity, inheritFactor, maxRange)
	if not noseDir or projSpeed <= 0 then
		return nil, "No boresight"
	end
	local actualVel = noseDir * projSpeed + (shooterVel * (inheritFactor or 0))
	local maxT = math.min((maxRange or 3500) / math.max(projSpeed, 1), 4.0)
	local tFlight = math.min(maxT, 2.5)
	local hitsSea = false

	if originPos.Y > CONFIG.SeaLevelY then
		if gravity > 1e-4 then
			-- Solve: originPos.Y + actualVel.Y * t - 0.5 * g * t^2 = SeaLevelY
			local dy = originPos.Y - CONFIG.SeaLevelY
			local disc = actualVel.Y * actualVel.Y + 2 * gravity * dy
			local tSea = (actualVel.Y + math.sqrt(math.max(0, disc))) / gravity
			if tSea > 0 and tSea <= maxT then
				tFlight = tSea
				hitsSea = true
			end
		elseif actualVel.Y < -0.5 then
			local tSea = (CONFIG.SeaLevelY - originPos.Y) / actualVel.Y
			if tSea > 0 and tSea <= maxT then
				tFlight = tSea
				hitsSea = true
			end
		end
	end

	local bulletEnd = Trajectory.samplePoint(originPos, actualVel, gravity, tFlight)
	local clampedY = math.max(-1, math.min(1, noseDir.Y))
	return {
		mode = hitsSea and "Boresight Sea" or "Boresight",
		timeOfFlight = tFlight,
		interceptPos = bulletEnd,
		aimPos = bulletEnd,
		launchVel = actualVel,
		actualBulletVel = actualVel,
		bulletAtTof = bulletEnd,
		launchDir = noseDir,
		elevationDeg = math.deg(math.asin(clampedY)),
		gravity = gravity,
		distance = (bulletEnd - originPos).Magnitude,
	}, nil
end

function Trajectory.samplePoint(origin, launchVel, gravity, u)
	local halfG = 0.5 * gravity * u * u
	return Vector3.new(
		origin.X + launchVel.X * u,
		origin.Y + launchVel.Y * u - halfG,
		origin.Z + launchVel.Z * u
	)
end

--------------------------------------------------------------------------------
-- COLLECTOR (SLOW LOOP: 1 Hz, ALL DATAMODEL TREE WALKS LIVE HERE)
--------------------------------------------------------------------------------
-- Verified Naval Warfare direct-Workspace vehicle whitelist (O(1) lookup, skips Islands/Docks/Bullets)
local VEHICLE_KINDS = {
	["Bomber"]         = "Plane",
	["Torpedo Bomber"] = "Plane",
	["Large Bomber"]   = "Plane",
	["Submarine"]      = "Ship",
	["Destroyer"]      = "Ship",
	["Cruiser"]        = "Ship",
	["Heavy Cruiser"]  = "Ship",
	["Carrier"]        = "Ship",
	["Battleship"]     = "Ship",
}

local function readVal(o) return o.Value end
local function readTextProp(o) return o.Text end
local function readSitProp(h) return h.Sit end

local function safeReadVal(o)
	if not o then return nil end
	local ok, v = pcall(readVal, o)
	return ok and v or nil
end

local function safeReadText(o)
	if not o then return nil end
	local ok, txt = pcall(readTextProp, o)
	if ok and type(txt) == "string" then return txt end
	return nil
end

local function isPlayerSeated(char)
	if not char then return false end
	local hum = char:FindFirstChildOfClass("Humanoid")
	if not hum then return false end
	local ok, sit = pcall(readSitProp, hum)
	return ok and sit == true
end

local function findChangeGunButton()
	if not LocalPlayer then return nil end
	local pg = LocalPlayer:FindFirstChild("PlayerGui")
	local sg = pg and pg:FindFirstChild("ScreenGui")
	local inf = sg and sg:FindFirstChild("InfoFrame")
	return inf and inf:FindFirstChild("ChangeGun") or nil
end

local function getTurretOriginPart(t)
	local names = { "BaseCol", "Base", "Barrel", "Gun", "Head", "TurretBase", "Main", "SBTurretSeat", "Seat" }
	for i = 1, #names do
		local p = t:FindFirstChild(names[i])
		if p and isBasePart(p) then
			return p
		end
	end
	local children = t:GetChildren()
	for i = 1, #children do
		local c = children[i]
		if isBasePart(c) then
			return c
		end
	end
	-- Check 1 level deeper inside nested turret sub-models (e.g. Turret.BarrelModel.Part)
	for i = 1, #children do
		local c = children[i]
		if isModel(c) then
			local sub = c:GetChildren()
			for j = 1, #sub do
				if isBasePart(sub[j]) then
					return sub[j]
				end
			end
		end
	end
	return nil
end

local function getTurretRotatingPart(t, fallbackOrigin)
	-- Prefer moving barrel/head/gun parts over stationary BaseCol/Base/Seat
	local names = { "Barrel", "Gun", "Head", "TurretHead", "Cannon", "Main", "Mesh" }
	for i = 1, #names do
		local p = t:FindFirstChild(names[i])
		if p and isBasePart(p) then
			return p
		end
	end
	local children = t:GetChildren()
	for i = 1, #children do
		local c = children[i]
		if isBasePart(c) and c.Name ~= "BaseCol" and c.Name ~= "Base" and not isSeat(c) then
			return c
		end
	end
	for i = 1, #children do
		local c = children[i]
		if isModel(c) then
			local sub = c:GetChildren()
			for j = 1, #sub do
				if isBasePart(sub[j]) and sub[j].Name ~= "BaseCol" and sub[j].Name ~= "Base" then
					return sub[j]
				end
			end
		end
	end
	return fallbackOrigin
end

local function readValueObj(parent, childName)
	local obj = parent:FindFirstChild(childName)
	if not obj then return nil end
	local ok, val = pcall(readVal, obj)
	return ok and val or nil
end

local function isAATurretModel(t)
	local gunType = readValueObj(t, "GunType")
	if type(gunType) == "string" and string.upper(gunType) == "AA" then
		return true
	end
	return false
end

local function findOccupiedTurret(container, lpName, hrpPos, defaultIsAA, playerSeated)
	local sub = container:GetChildren()
	local bestOrigin = nil
	local bestIsAA = false
	local bestDist = 6.5 -- Max studs from seat center to HRP when seated

	for j = 1, #sub do
		local t = sub[j]
		if isModel(t) and t.Name == "Turret" then
			local seat = t:FindFirstChild("SBTurretSeat") or t:FindFirstChild("Seat")
			local origin = getTurretOriginPart(t) or seat
			local isAA = isAATurretModel(t) or (defaultIsAA == true)

			-- Exact server Occupant match on turret model or seat
			if readValueObj(t, "Occupant") == lpName or (seat and readValueObj(seat, "Occupant") == lpName) then
				return origin, isAA
			end

			-- Proximity fallback ONLY when Humanoid.Sit == true (prevents deck walking from triggering AA)
			if playerSeated and hrpPos and seat and isBasePart(seat) then
				local sp = safePartPos(seat)
				if sp then
					local d = (sp - hrpPos).Magnitude
					if d < bestDist then
						bestDist = d
						bestOrigin = origin or seat
						bestIsAA = isAA
					end
				end
			end
		end
	end

	return bestOrigin, bestIsAA
end

local function collectFrameData()
	local lpName = LocalPlayer and LocalPlayer.Name or ""
	local myTeam = LocalPlayer and LocalPlayer.Team and LocalPlayer.Team.Name or nil

	-- 1. Resolve local player character, root, seated state, equipped tool
	local char = LocalPlayer and LocalPlayer.Character
	local hrp = char and char:FindFirstChild("HumanoidRootPart")
	local hrpPos = safePartPos(hrp)
	local playerSeated = isPlayerSeated(char)
	local equippedTool = char and char:FindFirstChildOfClass("Tool")

	-- 2. Single-pass direct Workspace scan using exact Naval Warfare vehicle whitelist
	local candidates = {}
	local myVehicle = nil
	local myVehicleAddr = nil
	local myVehicleMain = nil
	local mySeat = nil
	local myMainTurrets = nil
	local myAATurrets = nil
	local myShipTurretsById = nil
	local myShipGunNumObj = nil
	local myShipGunNum = nil
	local isGunnerTurret = false
	local gunnerTurretIsAA = false

	local wsChildren = Workspace:GetChildren()
	for i = 1, #wsChildren do
		local child = wsChildren[i]
		local name = child.Name
		local kind = VEHICLE_KINDS[name]
		if kind and isModel(child) then
			local mainPart = child:FindFirstChild("MainBody")
			if mainPart and isBasePart(mainPart) then
				local pos = safePartPos(mainPart)
				if pos then
					local addr = child.Address
					local occ = readValueObj(child, "Occupant")
					local withinRange = hrpPos and ((pos - hrpPos).Magnitude <= CONFIG.SeatSearchRadius)

					-- Check if the player is piloting/driving this vehicle FIRST (so ship turrets don't hijack Ship.GunNum)
					if occ == lpName then
						myVehicle = child
						myVehicleAddr = addr
						myVehicleMain = mainPart
						isGunnerTurret = false
						gunnerTurretIsAA = false
						-- For ships, index every Turret by ID and split by GunType == "AA" vs main naval guns
						local mainTurrets = nil
						local aaTurrets = nil
						local turretsById = nil
						if kind == "Ship" then
							myShipGunNumObj = child:FindFirstChild("GunNum")
							myShipGunNum = safeReadVal(myShipGunNumObj)
							local sub = child:GetChildren()
							local fallbackId = 0
							for j = 1, #sub do
								local t = sub[j]
								if t.Name == "Turret" and isModel(t) then
									local base = getTurretOriginPart(t)
									if base then
										fallbackId = fallbackId + 1
										local tid = readValueObj(t, "ID")
										if type(tid) ~= "number" then tid = fallbackId end
										local isAA = isAATurretModel(t)
										local rotPart = getTurretRotatingPart(t, base)
										local occObj = t:FindFirstChild("Occupant")
										local tOcc = safeReadVal(occObj)
										local occupiedByOther = (type(tOcc) == "string" and tOcc ~= "" and tOcc ~= lpName)
										local prevEntry = State.shipTurretsById and State.shipTurretsById[tid]
										if not turretsById then turretsById = {} end
										turretsById[tid] = {
											id = tid,
											origin = base,
											rotPart = rotPart,
											isAA = isAA,
											occObj = occObj,
											occupiedByOther = occupiedByOther,
											occupiedByMe = (tOcc == lpName),
											prevDot = prevEntry and prevEntry.prevDot or nil,
											prevY = prevEntry and prevEntry.prevY or nil,
											moveScore = prevEntry and prevEntry.moveScore or 0,
											lastMoveTime = prevEntry and prevEntry.lastMoveTime or 0,
										}
										if not occupiedByOther then
											if isAA then
												if not aaTurrets then aaTurrets = {} end
												aaTurrets[#aaTurrets + 1] = base
											else
												if not mainTurrets then mainTurrets = {} end
												mainTurrets[#mainTurrets + 1] = base
											end
										end
									end
								end
							end
						end
						myMainTurrets = mainTurrets
						myAATurrets = aaTurrets
						myShipTurretsById = turretsById
						mySeat = (mainTurrets and mainTurrets[1]) or (aaTurrets and aaTurrets[1]) or child:FindFirstChild("Seat") or mainPart
					elseif not myVehicle and not isGunnerTurret and withinRange then
						-- Otherwise check if the player is a passenger manning a standalone gunner Turret
						local turretOrigin, turretIsAA = findOccupiedTurret(child, lpName, hrpPos, kind == "Plane", playerSeated)
						if turretOrigin then
							myVehicle = child
							myVehicleAddr = addr
							myVehicleMain = mainPart
							myMainTurrets = nil
							myAATurrets = nil
							myShipGunNumObj = nil
							myShipGunNum = nil
							mySeat = turretOrigin
							isGunnerTurret = true
							gunnerTurretIsAA = turretIsAA
						end
					end

					-- Filter out friendly team, dead/sinking hulls (HP <= 0 or non-sub underwater)
					local vTeam = readValueObj(child, "Team")
					local hpObj = child:FindFirstChild("HP")
					local vHP = nil
					if hpObj then
						local ok, val = pcall(readVal, hpObj)
						if ok and type(val) == "number" then vHP = val end
					end
					local isEnemy = (not myTeam) or (not vTeam) or (vTeam == "") or (vTeam ~= myTeam)
					local isAlive = (type(vHP) ~= "number") or (vHP > 0)
					local notSunk = (kind ~= "Ship") or (name == "Submarine") or (pos.Y >= -15)

					if isEnemy and isAlive and notSunk then
						candidates[#candidates + 1] = {
							model = child,
							addr = addr,
							mainPart = mainPart,
							hpObj = hpObj,
							hp = vHP,
							pos = pos,
							name = name,
							kind = kind,
						}
					end
				end
			end
		elseif (name == "Island" or name == "USDock" or name == "JapanDock") and isModel(child) then
			-- Detect if player is manning an Island/Harbour turret AND add enemy/neutral bases as targets
			local mainPart = child:FindFirstChild("MainBody")
			local iPos = safePartPos(mainPart)
			if iPos then
				local addr = child.Address
				if not myVehicle and not isGunnerTurret and hrpPos and (iPos - hrpPos).Magnitude <= CONFIG.SeatSearchRadius then
					local turretOrigin, turretIsAA = findOccupiedTurret(child, lpName, hrpPos, false, playerSeated)
					if turretOrigin then
						myVehicle = child
						myVehicleAddr = addr
						myVehicleMain = mainPart
						myMainTurrets = nil
						myAATurrets = nil
						myShipGunNumObj = nil
						myShipGunNum = nil
						mySeat = turretOrigin
						isGunnerTurret = true
						gunnerTurretIsAA = turretIsAA
					end
				end

				-- Add enemy Harbours & enemy/neutral Islands as selectable "Base" targets
				local vTeam = readValueObj(child, "Team")
				local hpObj = child:FindFirstChild("HP")
				local vHP = safeReadVal(hpObj)
				if type(vHP) ~= "number" then vHP = nil end
				local isEnemyBase = (not myTeam) or (not vTeam) or (vTeam == "") or (vTeam ~= myTeam)
				local isDock = (name == "USDock" or name == "JapanDock")
				local isAliveBase = (not isDock) or (type(vHP) ~= "number") or (vHP > 0)

				if isEnemyBase and isAliveBase then
					local displayName = name
					if name == "Island" then
						local code = readValueObj(child, "IslandCode")
						if code and tostring(code) ~= "" then
							displayName = "Island " .. tostring(code)
						end
					elseif name == "USDock" then
						displayName = "US Harbour"
					elseif name == "JapanDock" then
						displayName = "Japan Harbour"
					end
					candidates[#candidates + 1] = {
						model = child,
						addr = addr,
						mainPart = mainPart,
						hpObj = hpObj,
						hp = vHP,
						pos = iPos,
						name = displayName,
						kind = "Base",
					}
				end
			end
		end
	end

	-- Update cached shooter references & seat label
	State.shooterTurrets = myMainTurrets
	State.shooterAATurrets = myAATurrets
	State.shipTurretsById = myShipTurretsById
	State.shipGunNumObj = myShipGunNumObj
	State.shooterHrp = hrp

	-- Track piloted plane for Left/Right Arrow weapon toggle (Cannon <-> CCIP Bomb or Torpedo)
	local isPilotingPlane = (myVehicle ~= nil and not isGunnerTurret and VEHICLE_KINDS[myVehicle.Name] == "Plane")
	if isPilotingPlane then
		State.planeVehName = myVehicle.Name
		if State.planeVehAddr ~= myVehicleAddr then
			State.planeVehAddr = myVehicleAddr
			State.planeModeIdx = 1
		end
	else
		State.planeVehAddr = nil
		State.planeVehName = nil
		State.planeModeIdx = 1
	end

	-- Track ChangeGun button & initial ship gun state when entering a new ship
	local isDrivingShip = (myVehicle ~= nil and not isGunnerTurret and (myMainTurrets ~= nil or myAATurrets ~= nil or myShipGunNumObj ~= nil))
	if isDrivingShip then
		local cgBtn = findChangeGunButton()
		State.shipChangeGunBtn = cgBtn
		State.shipVehName = myVehicle.Name
		if State.shipVehAddr ~= myVehicleAddr then
			State.shipVehAddr = myVehicleAddr
			State.activeShipTurretId = nil
			State.lastShipIsAA = nil
			State.shipGunNumInit = myShipGunNum
			State.shipChangeGunInitText = safeReadText(cgBtn)
		elseif State.shipChangeGunInitText == nil and cgBtn then
			State.shipChangeGunInitText = safeReadText(cgBtn)
		end
	else
		State.shipVehAddr = nil
		State.shipVehName = nil
		State.activeShipTurretId = nil
		State.lastShipIsAA = nil
		State.shipGunNumInit = nil
		State.shipChangeGunBtn = nil
		State.shipChangeGunInitText = nil
	end

	local seatLabel = "On Foot"
	if mySeat then
		State.shooterPart = mySeat
		State.shooterYOffset = 2.0
		if myVehicle then
			State.shooterVelPart = myVehicleMain or mySeat
			if isGunnerTurret then
				seatLabel = string.format("%s (%s)", gunnerTurretIsAA and "AA Turret" or "Cannon Turret", myVehicle.Name)
			elseif isDrivingShip then
				seatLabel = nil -- Owned by RenderStepped live turret tracker (prevents 0.5s flicker)
			else
				seatLabel = string.format("%s (%s)", mySeat.Name, myVehicle.Name)
			end
		else
			State.shooterVelPart = mySeat
			seatLabel = mySeat.Name
		end
	elseif myVehicle then
		State.shooterPart = hrp or myVehicleMain
		State.shooterVelPart = myVehicleMain or hrp
		State.shooterYOffset = 2.0
		seatLabel = myVehicle.Name
	elseif hrp then
		State.shooterPart = hrp
		State.shooterVelPart = hrp
		State.shooterYOffset = 1.5
	else
		State.shooterPart = nil
		State.shooterVelPart = nil
		State.shooterYOffset = 0
	end

	if equippedTool then
		seatLabel = equippedTool.Name
	end
	if seatLabel and State.currentSeatName ~= seatLabel then
		State.currentSeatName = seatLabel
		State.hudDirty = true
	end

	-- Auto-select weapon profile if enabled:
	-- Priority 1: Equipped Tool (e.g. RPG takes priority even in a plane, ship, or turret seat)
	-- Priority 2: Occupied standalone Turret (uses GunType == "AA" -> AA Gun, else Ship Turret)
	-- Priority 3: Driving a ship -> handled exclusively by RenderStepped (never fought here)
	-- Priority 4: Seat / Vehicle name match
	State.hasToolOverride = false
	if State.autoWeapon then
		local matchedIdx = nil
		if equippedTool then
			local toolName = equippedTool.Name
			for idx = 1, #CONFIG.Weapons do
				if matchesKeywords(toolName, CONFIG.Weapons[idx].seatKeywords) then
					matchedIdx = idx
					State.hasToolOverride = true
					break
				end
			end
		end
		if not matchedIdx and not isDrivingShip then
			if isGunnerTurret then
				matchedIdx = gunnerTurretIsAA and 1 or 2
			elseif isPilotingPlane then
				if State.planeModeIdx == 2 then
					matchedIdx = (State.planeVehName == "Torpedo Bomber") and 6 or 4
				else
					matchedIdx = 3
				end
			else
				local searchStr = table.concat({
					mySeat and mySeat.Name or "",
					myVehicle and myVehicle.Name or "",
				}, " ")
				for idx = 1, #CONFIG.Weapons do
					if matchesKeywords(searchStr, CONFIG.Weapons[idx].seatKeywords) then
						matchedIdx = idx
						break
					end
				end
			end
		end
		if matchedIdx and State.weaponIndex ~= matchedIdx then
			State.weaponIndex = matchedIdx
			State.hudDirty = true
		end
	end

	-- 3. Build fresh target map & list atomically (preserves kinematic history by Address)
	local oldMap = State.targetMap
	local newMap = {}
	local newList = {}
	local now = tick()

	for i = 1, #candidates do
		local c = candidates[i]
		if c.addr ~= myVehicleAddr then
			local prev = oldMap[c.addr]
			local knownMax = CONFIG.KnownMaxHP[c.name]
			local entry
			if prev then
				local curHP = prev.hp or c.hp
				local baseMax = math.max(prev.maxHP or 0, knownMax or 0, curHP or 0)
				entry = {
					addr = c.addr,
					model = c.model,
					mainPart = c.mainPart,
					hpObj = c.hpObj or prev.hpObj,
					hp = curHP,
					prevHP = prev.prevHP or curHP,
					maxHP = (baseMax > 0) and baseMax or curHP,
					lastHitTime = prev.lastHitTime or 0,
					recentDmg = prev.recentDmg or 0,
					dpsStartTime = prev.dpsStartTime or 0,
					dpsTotalDmg = prev.dpsTotalDmg or 0,
					liveDps = prev.liveDps or 0,
					name = c.name,
					kind = c.kind,
					tagText = prev.tagText or string.format("[%s] %s", string.upper(c.kind), c.name),
					lastPos = prev.lastPos,
					lastTime = prev.lastTime,
					velocity = prev.velocity,
					smoothedVel = prev.smoothedVel,
					prevSmoothedVel = prev.prevSmoothedVel or prev.smoothedVel,
					smoothedAccel = prev.smoothedAccel or Vector3.zero,
					cachedDist = prev.cachedDist or 0,
				}
			else
				local vel = safePartVel(c.mainPart) or Vector3.zero
				local baseMax = math.max(knownMax or 0, c.hp or 0)
				entry = {
					addr = c.addr,
					model = c.model,
					mainPart = c.mainPart,
					hpObj = c.hpObj,
					hp = c.hp,
					prevHP = c.hp,
					maxHP = (baseMax > 0) and baseMax or c.hp,
					lastHitTime = 0,
					recentDmg = 0,
					dpsStartTime = 0,
					dpsTotalDmg = 0,
					liveDps = 0,
					name = c.name,
					kind = c.kind,
					tagText = string.format("[%s] %s", string.upper(c.kind), c.name),
					lastPos = c.pos,
					lastTime = now,
					velocity = vel,
					smoothedVel = vel,
					prevSmoothedVel = vel,
					smoothedAccel = Vector3.zero,
					cachedDist = 0,
				}
			end
			newMap[c.addr] = entry
			newList[#newList + 1] = entry
		end
	end

	if State.selectedAddr and not newMap[State.selectedAddr] then
		State.selectedAddr = nil
		State.hudDirty = true
		State.listDirty = true
	end
	if #newList ~= #State.targets then
		State.listDirty = true
	end

	State.targetMap = newMap
	State.targets = newList
end

--------------------------------------------------------------------------------
-- DRAWING POOL (CREATED ONCE, REUSED EVERY FRAME, REMOVED ON STOP)
--------------------------------------------------------------------------------
local allDrawings = {}

-- Auto-detect Matcha's Drawing.Transparency polarity (1 = opaque vs 0 = opaque)
local TRANS_IS_ALPHA = true
do
	local ok, val = pcall(function()
		local probe = Drawing.new("Square")
		local t = probe.Transparency
		probe:Remove()
		return t
	end)
	if ok and type(val) == "number" then
		TRANS_IS_ALPHA = (val >= 0.5)
	end
end

local function opacityToTrans(opacity)
	if TRANS_IS_ALPHA then
		return opacity
	end
	return 1 - opacity
end

local function newDrawing(kind, props)
	local d = Drawing.new(kind)
	if props then
		for k, v in pairs(props) do
			if k == "Opacity" then
				d.Transparency = opacityToTrans(v)
			else
				d[k] = v
			end
		end
	end
	allDrawings[#allDrawings + 1] = d
	return d
end

-- Dirty-check cache so we never rewrite identical strings/colors/vis flags to C++
local propCache = {}

local function setVis(d, key, vis)
	if propCache[key] ~= vis then
		propCache[key] = vis
		d.Visible = vis
	end
end

local function setText(d, key, txt)
	if propCache[key] ~= txt then
		propCache[key] = txt
		d.Text = txt
	end
end

local function setColor(d, key, col)
	if propCache[key] ~= col then
		propCache[key] = col
		d.Color = col
	end
end

-- 3D->2D Overlay Pool
local Overlay = {
	arcLines = {},
	activeArcs = 0,
	isVisible = false,
	leadLine = newDrawing("Line", {
		Thickness = 2,
		Color = Color3.fromRGB(255, 220, 80),
		Opacity = 0.85,
		Visible = false,
		ZIndex = 2,
	}),
	gunPip = newDrawing("Circle", {
		Radius = 6,
		NumSides = 16,
		Thickness = 2,
		Filled = false,
		Color = Color3.fromRGB(235, 248, 255),
		Opacity = 1.0,
		Visible = false,
		ZIndex = 5,
	}),
	gunLine = newDrawing("Line", {
		Thickness = 1,
		Color = Color3.fromRGB(165, 225, 255),
		Opacity = 0.75,
		Visible = false,
		ZIndex = 3,
	}),
	aimRing = newDrawing("Circle", {
		Radius = 16,
		NumSides = 24,
		Thickness = 2,
		Filled = false,
		Color = Color3.fromRGB(70, 235, 160),
		Opacity = 1.0,
		Visible = false,
		ZIndex = 4,
	}),
	aimDot = newDrawing("Circle", {
		Radius = 3,
		NumSides = 12,
		Thickness = 1,
		Filled = true,
		Color = Color3.fromRGB(70, 235, 160),
		Opacity = 1.0,
		Visible = false,
		ZIndex = 4,
	}),
	aimLabel = newDrawing("Text", {
		Size = 13,
		Font = FONT_MONO,
		Center = true,
		Outline = true,
		Color = Color3.fromRGB(235, 245, 255),
		Opacity = 1.0,
		Visible = false,
		ZIndex = 5,
	}),
	targetBox = newDrawing("Square", {
		Size = Vector2.new(30, 30),
		Thickness = 2,
		Filled = false,
		Color = Color3.fromRGB(255, 110, 90),
		Opacity = 1.0,
		Visible = false,
		ZIndex = 3,
	}),
	targetLabel = newDrawing("Text", {
		Size = 13,
		Font = FONT_MONO,
		Center = true,
		Outline = true,
		Color = Color3.fromRGB(255, 185, 165),
		Opacity = 1.0,
		Visible = false,
		ZIndex = 5,
	}),
	hitLabel = newDrawing("Text", {
		Size = 13,
		Font = FONT_BOLD,
		Center = true,
		Outline = true,
		Color = Color3.fromRGB(92, 238, 175),
		Opacity = 1.0,
		Visible = false,
		ZIndex = 6,
	}),
	hpBarBg = newDrawing("Square", {
		Size = Vector2.new(36, 5),
		Thickness = 1,
		Filled = true,
		Color = Color3.fromRGB(16, 20, 28),
		Opacity = 0.9,
		Visible = false,
		ZIndex = 4,
	}),
	hpBarFill = newDrawing("Square", {
		Size = Vector2.new(34, 3),
		Thickness = 1,
		Filled = true,
		Color = Color3.fromRGB(92, 238, 175),
		Opacity = 1.0,
		Visible = false,
		ZIndex = 5,
	}),
}

for i = 1, CONFIG.ArcSegments do
	Overlay.arcLines[i] = newDrawing("Line", {
		Thickness = 2,
		Color = Color3.fromRGB(70, 235, 160),
		Opacity = 0.85,
		Visible = false,
		ZIndex = 2,
	})
end

local function hideOverlay()
	if not Overlay.isVisible then return end
	Overlay.isVisible = false
	for i = 1, CONFIG.ArcSegments do
		setVis(Overlay.arcLines[i], "arcV" .. i, false)
	end
	Overlay.activeArcs = 0
	setVis(Overlay.leadLine, "leadV", false)
	setVis(Overlay.gunPip, "gunPipV", false)
	setVis(Overlay.gunLine, "gunLineV", false)
	setVis(Overlay.aimRing, "ringV", false)
	setVis(Overlay.aimDot, "dotV", false)
	setVis(Overlay.aimLabel, "aimLblV", false)
	setVis(Overlay.targetBox, "tBoxV", false)
	setVis(Overlay.targetLabel, "tLblV", false)
	setVis(Overlay.hitLabel, "hitLblV", false)
	setVis(Overlay.hpBarBg, "hpBgV", false)
	setVis(Overlay.hpBarFill, "hpFillV", false)
end

--------------------------------------------------------------------------------
-- INTERACTIVE DRAWING HUD (DARK FROSTED-GLASS OPAQUE, STATIC LAYOUT + 5Hz TEXT)
--------------------------------------------------------------------------------
local THEME = {
	glassBg       = Color3.fromRGB(13, 17, 25),
	glassBorder   = Color3.fromRGB(58, 76, 102),
	headerBg      = Color3.fromRGB(18, 24, 35),
	divider       = Color3.fromRGB(36, 48, 66),
	cardBg        = Color3.fromRGB(18, 23, 33),
	cardBorder    = Color3.fromRGB(38, 52, 72),
	btnBg         = Color3.fromRGB(26, 35, 49),
	btnBorder     = Color3.fromRGB(48, 65, 90),
	btnActiveBg   = Color3.fromRGB(32, 74, 120),
	autoOnBg      = Color3.fromRGB(22, 86, 68),
	autoOffBg     = Color3.fromRGB(64, 36, 38),
	rowEven       = Color3.fromRGB(21, 28, 40),
	rowOdd        = Color3.fromRGB(25, 33, 47),
	rowSelBg      = Color3.fromRGB(22, 68, 58),
	rowSelBar     = Color3.fromRGB(64, 224, 160),
	pillLockedBg  = Color3.fromRGB(20, 74, 58),
	pillIdleBg    = Color3.fromRGB(30, 39, 54),
	textPrimary   = Color3.fromRGB(236, 243, 252),
	textSecondary = Color3.fromRGB(148, 170, 198),
	textMuted     = Color3.fromRGB(112, 134, 162),
	textAccent    = Color3.fromRGB(110, 200, 255),
	textSuccess   = Color3.fromRGB(92, 238, 175),
	textWarn      = Color3.fromRGB(255, 195, 90),
	textDanger    = Color3.fromRGB(255, 118, 102),
	targetBoxIdle = Color3.fromRGB(255, 110, 90),
}

local HUD = {
	width = 330,
	compactHeight = 274,
	fullHeight = 524,
	headerHeight = 34,
	x = 0,
	y = 0,
	h = 274,
	hitboxes = {},
}

local function makeBox(z, filled, color, opacity, corner, thickness)
	local d = newDrawing("Square", {
		Filled = filled,
		Color = color,
		Opacity = opacity or 1.0,
		Thickness = thickness or 1,
		Visible = false,
		ZIndex = z,
	})
	if corner and corner > 0 then
		pcall(function() d.Corner = corner end)
	end
	return d
end

local function makeText(z, size, font, color, center)
	return newDrawing("Text", {
		Size = size or 13,
		Font = font or FONT_MONO,
		Color = color or THEME.textPrimary,
		Center = center or false,
		Outline = false,
		Opacity = 1.0,
		Visible = false,
		ZIndex = z,
	})
end

local function makeLine(z, color, opacity, thickness)
	return newDrawing("Line", {
		Color = color,
		Opacity = opacity or 1.0,
		Thickness = thickness or 1,
		Visible = false,
		ZIndex = z,
	})
end

-- Shell & Header (frosted dark glass, 95-98% opaque)
HUD.bg            = makeBox(10, true,  THEME.glassBg, 0.95, 8)
HUD.border        = makeBox(11, false, THEME.glassBorder, 0.95, 8, 1)
HUD.header        = makeBox(11, true,  THEME.headerBg, 0.98, 8)
HUD.accentBar     = makeBox(12, true,  THEME.textAccent, 1.0, 2)
HUD.headerDiv     = makeLine(12, THEME.divider, 1.0, 1)

HUD.title = makeText(13, 14, FONT_BOLD, THEME.textPrimary, false)
HUD.title.Text = "FIRE CONTROL"

HUD.statusPillBg  = makeBox(12, true, THEME.pillIdleBg, 1.0, 4)
HUD.statusPillTxt = makeText(13, 11, FONT_BOLD, THEME.textSecondary, true)

HUD.collapseBg    = makeBox(12, true,  THEME.btnBg, 1.0, 4)
HUD.collapseBdr   = makeBox(13, false, THEME.btnBorder, 1.0, 4, 1)
HUD.collapseTxt   = makeText(14, 14, FONT_BOLD, THEME.textPrimary, true)

HUD.seatTxt       = makeText(12, 12, FONT_MONO, THEME.textSecondary, false)

-- Weapon dropdown button & Auto button
HUD.weaponBg      = makeBox(11, true,  THEME.btnBg, 1.0, 5)
HUD.weaponBdr     = makeBox(12, false, THEME.btnBorder, 1.0, 5, 1)
HUD.weaponTxt     = makeText(13, 12, FONT_MONO, THEME.textPrimary, false)
HUD.weaponArrow   = makeText(13, 12, FONT_BOLD, THEME.textAccent, true)

HUD.autoBg        = makeBox(11, true,  THEME.autoOnBg, 1.0, 5)
HUD.autoBdr       = makeBox(12, false, THEME.btnBorder, 1.0, 5, 1)
HUD.autoTxt       = makeText(13, 12, FONT_MONO, THEME.textPrimary, true)

-- Weapon dropdown menu card + fixed rows
HUD.wepListBg     = makeBox(11, true,  THEME.cardBg, 0.98, 6)
HUD.wepListBdr    = makeBox(12, false, THEME.cardBorder, 1.0, 6, 1)
HUD.wepRows       = {}
for i = 1, #CONFIG.Weapons do
	HUD.wepRows[i] = {
		bg  = makeBox(12, true, (i % 2 == 0) and THEME.rowEven or THEME.rowOdd, 1.0, 4),
		bar = makeBox(13, true, CONFIG.Weapons[i].color, 1.0, 1),
		txt = makeText(14, 12, FONT_MONO, THEME.textPrimary, false),
		idx = i,
		x = 0, y = 0, w = 0, h = 0,
	}
	HUD.wepRows[i].txt.Text = CONFIG.Weapons[i].name
end

-- Speed fine-tune
HUD.spdMinusBg    = makeBox(11, true,  THEME.btnBg, 1.0, 5)
HUD.spdMinusBdr   = makeBox(12, false, THEME.btnBorder, 1.0, 5, 1)
HUD.spdMinusTxt   = makeText(13, 12, FONT_MONO, THEME.textPrimary, true)
HUD.spdMinusTxt.Text = "-25"

HUD.spdValBg      = makeBox(11, true,  THEME.cardBg, 0.98, 5)
HUD.spdValBdr     = makeBox(12, false, THEME.cardBorder, 1.0, 5, 1)
HUD.spdValTxt     = makeText(13, 12, FONT_MONO, THEME.textAccent, true)

HUD.spdPlusBg     = makeBox(11, true,  THEME.btnBg, 1.0, 5)
HUD.spdPlusBdr    = makeBox(12, false, THEME.btnBorder, 1.0, 5, 1)
HUD.spdPlusTxt    = makeText(13, 12, FONT_MONO, THEME.textPrimary, true)
HUD.spdPlusTxt.Text = "+25"

-- Telemetry card (4 lines)
HUD.teleBg        = makeBox(11, true,  THEME.cardBg, 0.98, 6)
HUD.teleBdr       = makeBox(12, false, THEME.cardBorder, 1.0, 6, 1)
HUD.teleLines     = {}
for i = 1, 4 do
	HUD.teleLines[i] = makeText(13, 12, FONT_MONO, THEME.textPrimary, false)
end

-- Target selector dropdown button
HUD.dropBg        = makeBox(11, true,  THEME.btnBg, 1.0, 5)
HUD.dropBdr       = makeBox(12, false, THEME.btnBorder, 1.0, 5, 1)
HUD.dropTxt       = makeText(13, 12, FONT_MONO, THEME.textPrimary, false)
HUD.dropArrow     = makeText(13, 12, FONT_BOLD, THEME.textAccent, true)

-- Segmented filter bar (visible when dropdown is open)
HUD.filterTrack    = makeBox(11, true,  THEME.cardBg, 0.98, 6)
HUD.filterTrackBdr = makeBox(12, false, THEME.cardBorder, 1.0, 6, 1)

HUD.filterAllBg    = makeBox(12, true, THEME.btnActiveBg, 1.0, 4)
HUD.filterAllTxt   = makeText(13, 12, FONT_MONO, THEME.textPrimary, true)
HUD.filterAllTxt.Text = "All"

HUD.filterShipBg   = makeBox(12, true, THEME.cardBg, 1.0, 4)
HUD.filterShipTxt  = makeText(13, 12, FONT_MONO, THEME.textSecondary, true)
HUD.filterShipTxt.Text = "Ships"

HUD.filterPlaneBg  = makeBox(12, true, THEME.cardBg, 1.0, 4)
HUD.filterPlaneTxt = makeText(13, 12, FONT_MONO, THEME.textSecondary, true)
HUD.filterPlaneTxt.Text = "Planes"

HUD.filterBaseBg   = makeBox(12, true, THEME.cardBg, 1.0, 4)
HUD.filterBaseTxt  = makeText(13, 12, FONT_MONO, THEME.textSecondary, true)
HUD.filterBaseTxt.Text = "Bases"

-- Target list card + fixed row pool
HUD.listBg        = makeBox(11, true,  THEME.cardBg, 0.98, 6)
HUD.listBdr       = makeBox(12, false, THEME.cardBorder, 1.0, 6, 1)
HUD.emptyTxt      = makeText(13, 12, FONT_MONO, THEME.textMuted, true)
HUD.emptyTxt.Text = "No targets detected"

HUD.rows = {}
for i = 1, CONFIG.MaxVisibleRows do
	HUD.rows[i] = {
		bg  = makeBox(12, true, THEME.rowEven, 1.0, 4),
		bar = makeBox(13, true, THEME.rowSelBar, 1.0, 1),
		txt = makeText(14, 12, FONT_MONO, THEME.textPrimary, false),
		addr = nil,
		x = 0, y = 0, w = 0, h = 0,
	}
end

-- Footer
HUD.footerDiv     = makeLine(12, THEME.divider, 1.0, 1)
HUD.footerTxt     = makeText(13, 11, FONT_MONO, THEME.textMuted, true)
HUD.footerTxt.Text = "[T]Lock [Tab]Next [X]Clr [</>]Air [End]Stop"

local function setRect(box, x, y, w, h, visible)
	box.Position = Vector2.new(x, y)
	box.Size = Vector2.new(w, h)
	box.Visible = visible
end

local function pointInRect(px, py, rx, ry, rw, rh)
	return px >= rx and px <= (rx + rw) and py >= ry and py <= (ry + rh)
end

-- Called ONLY on startup, viewport resize, collapse, or dropdown toggle
local function layoutHUDGeometry(vw, vh)
	local W = HUD.width
	local collapsed = State.hudCollapsed
	local wepDropOpen = (not collapsed) and State.weaponDropdownOpen
	local dropOpen = (not collapsed) and (not wepDropOpen) and State.dropdownOpen
	local wepRowH = 22
	local wepRowGap = 3
	local wepListH = #CONFIG.Weapons * (wepRowH + wepRowGap) + 7
	local H = collapsed and HUD.headerHeight
		or (dropOpen and HUD.fullHeight
		or (wepDropOpen and (HUD.compactHeight + wepListH + 6)
		or HUD.compactHeight))
	local X = State.hudCustomX or (vw - W - 20)
	local Y = State.hudCustomY or math.max(40, math.floor((vh - HUD.fullHeight) * 0.5))
	X = math.max(4, math.min(vw - W - 4, X))
	Y = math.max(4, math.min(vh - H - 4, Y))
	HUD.x, HUD.y, HUD.h = X, Y, H

	-- Outer shell & header
	setRect(HUD.bg, X, Y, W, H, true)
	setRect(HUD.border, X, Y, W, H, true)
	setRect(HUD.header, X + 1, Y + 1, W - 2, HUD.headerHeight - 1, true)
	setRect(HUD.accentBar, X + 10, Y + 1, W - 20, 2, true)

	HUD.title.Position = Vector2.new(X + 12, Y + 10)
	HUD.title.Visible = true

	local pillW, pillH = 68, 18
	local pillX, pillY = X + W - 36 - pillW - 6, Y + 8
	setRect(HUD.statusPillBg, pillX, pillY, pillW, pillH, true)
	HUD.statusPillTxt.Position = Vector2.new(pillX + pillW * 0.5, pillY + 3)
	HUD.statusPillTxt.Visible = true

	local cbx, cby, cbw, cbh = X + W - 32, Y + 6, 24, 22
	setRect(HUD.collapseBg, cbx, cby, cbw, cbh, true)
	setRect(HUD.collapseBdr, cbx, cby, cbw, cbh, true)
	setText(HUD.collapseTxt, "colTxt", collapsed and "+" or "-")
	HUD.collapseTxt.Position = Vector2.new(cbx + cbw * 0.5, cby + 3)
	HUD.collapseTxt.Visible = true

	HUD.hitboxes = {
		header = { x = X, y = Y, w = W - 36, h = HUD.headerHeight },
		collapse = { x = cbx, y = cby, w = cbw, h = cbh },
	}

	local function hideDropdown()
		HUD.filterTrack.Visible = false; HUD.filterTrackBdr.Visible = false
		HUD.filterAllBg.Visible = false; HUD.filterAllTxt.Visible = false
		HUD.filterShipBg.Visible = false; HUD.filterShipTxt.Visible = false
		HUD.filterPlaneBg.Visible = false; HUD.filterPlaneTxt.Visible = false
		HUD.filterBaseBg.Visible = false; HUD.filterBaseTxt.Visible = false
		HUD.listBg.Visible = false; HUD.listBdr.Visible = false
		setVis(HUD.emptyTxt, "emptyV", false)
		for i = 1, CONFIG.MaxVisibleRows do
			local row = HUD.rows[i]
			setVis(row.bg, "rBgV" .. i, false)
			setVis(row.bar, "rBarV" .. i, false)
			setVis(row.txt, "rTxtV" .. i, false)
			row.addr = nil
		end
	end

	local function hideWepDropdown()
		HUD.wepListBg.Visible = false
		HUD.wepListBdr.Visible = false
		for i = 1, #HUD.wepRows do
			local row = HUD.wepRows[i]
			setVis(row.bg, "wBgV" .. i, false)
			setVis(row.bar, "wBarV" .. i, false)
			setVis(row.txt, "wTxtV" .. i, false)
		end
	end

	if collapsed then
		HUD.headerDiv.Visible = false
		HUD.seatTxt.Visible = false
		HUD.weaponBg.Visible = false; HUD.weaponBdr.Visible = false; HUD.weaponTxt.Visible = false; HUD.weaponArrow.Visible = false
		HUD.autoBg.Visible = false; HUD.autoBdr.Visible = false; HUD.autoTxt.Visible = false
		hideWepDropdown()
		HUD.spdMinusBg.Visible = false; HUD.spdMinusBdr.Visible = false; HUD.spdMinusTxt.Visible = false
		HUD.spdValBg.Visible = false; HUD.spdValBdr.Visible = false; HUD.spdValTxt.Visible = false
		HUD.spdPlusBg.Visible = false; HUD.spdPlusBdr.Visible = false; HUD.spdPlusTxt.Visible = false
		HUD.teleBg.Visible = false; HUD.teleBdr.Visible = false
		for i = 1, 4 do
			setVis(HUD.teleLines[i], "teleV" .. i, false)
		end
		HUD.dropBg.Visible = false; HUD.dropBdr.Visible = false; HUD.dropTxt.Visible = false; HUD.dropArrow.Visible = false
		hideDropdown()
		HUD.footerDiv.Visible = false
		HUD.footerTxt.Visible = false
		return
	end

	HUD.headerDiv.From = Vector2.new(X + 1, Y + HUD.headerHeight)
	HUD.headerDiv.To = Vector2.new(X + W - 1, Y + HUD.headerHeight)
	HUD.headerDiv.Visible = true

	local bx = X + 10
	local bw = W - 20
	local cy = Y + HUD.headerHeight + 8

	-- Platform label
	HUD.seatTxt.Position = Vector2.new(bx + 2, cy)
	HUD.seatTxt.Visible = true
	cy = cy + 20

	-- Weapon dropdown & Auto buttons
	local wepW = math.floor(bw * 0.66) - 4
	local autoW = bw - wepW - 6
	setRect(HUD.weaponBg, bx, cy, wepW, 26, true)
	setRect(HUD.weaponBdr, bx, cy, wepW, 26, true)
	HUD.weaponTxt.Position = Vector2.new(bx + 8, cy + 6)
	HUD.weaponTxt.Visible = true
	setText(HUD.weaponArrow, "wepArr", wepDropOpen and "^" or "v")
	HUD.weaponArrow.Position = Vector2.new(bx + wepW - 12, cy + 6)
	HUD.weaponArrow.Visible = true

	local ax = bx + wepW + 6
	setRect(HUD.autoBg, ax, cy, autoW, 26, true)
	setRect(HUD.autoBdr, ax, cy, autoW, 26, true)
	HUD.autoTxt.Position = Vector2.new(ax + autoW * 0.5, cy + 6)
	HUD.autoTxt.Visible = true

	HUD.hitboxes.weapon = { x = bx, y = cy, w = wepW, h = 26 }
	HUD.hitboxes.auto = { x = ax, y = cy, w = autoW, h = 26 }
	cy = cy + 32

	if wepDropOpen then
		setRect(HUD.wepListBg, bx, cy, bw, wepListH, true)
		setRect(HUD.wepListBdr, bx, cy, bw, wepListH, true)
		for i = 1, #HUD.wepRows do
			local row = HUD.wepRows[i]
			local ry = cy + 5 + (i - 1) * (wepRowH + wepRowGap)
			row.bg.Position = Vector2.new(bx + 5, ry)
			row.bg.Size = Vector2.new(bw - 10, wepRowH)
			row.bar.Position = Vector2.new(bx + 5, ry + 2)
			row.bar.Size = Vector2.new(3, wepRowH - 4)
			row.txt.Position = Vector2.new(bx + 14, ry + 4)
			row.x, row.y, row.w, row.h = bx + 5, ry, bw - 10, wepRowH
		end
		cy = cy + wepListH + 6
	else
		hideWepDropdown()
	end

	-- Speed fine-tune (full width)
	local btnW = 54
	local valW = bw - (btnW * 2) - 8
	local valX = bx + btnW + 4
	local plusX = valX + valW + 4

	setRect(HUD.spdMinusBg, bx, cy, btnW, 24, true)
	setRect(HUD.spdMinusBdr, bx, cy, btnW, 24, true)
	HUD.spdMinusTxt.Position = Vector2.new(bx + btnW * 0.5, cy + 5)
	HUD.spdMinusTxt.Visible = true

	setRect(HUD.spdValBg, valX, cy, valW, 24, true)
	setRect(HUD.spdValBdr, valX, cy, valW, 24, true)
	HUD.spdValTxt.Position = Vector2.new(valX + valW * 0.5, cy + 5)
	HUD.spdValTxt.Visible = true

	setRect(HUD.spdPlusBg, plusX, cy, btnW, 24, true)
	setRect(HUD.spdPlusBdr, plusX, cy, btnW, 24, true)
	HUD.spdPlusTxt.Position = Vector2.new(plusX + btnW * 0.5, cy + 5)
	HUD.spdPlusTxt.Visible = true

	HUD.hitboxes.spdMinus = { x = bx, y = cy, w = btnW, h = 24 }
	HUD.hitboxes.spdReset = { x = valX, y = cy, w = valW, h = 24 }
	HUD.hitboxes.spdPlus = { x = plusX, y = cy, w = btnW, h = 24 }
	cy = cy + 32

	-- Telemetry card
	local teleH = 80
	setRect(HUD.teleBg, bx, cy, bw, teleH, true)
	setRect(HUD.teleBdr, bx, cy, bw, teleH, true)
	for i = 1, 4 do
		HUD.teleLines[i].Position = Vector2.new(bx + 8, cy + 7 + (i - 1) * 17)
	end
	cy = cy + teleH + 8

	-- Target selector dropdown trigger
	local dropH = 26
	setRect(HUD.dropBg, bx, cy, bw, dropH, true)
	setRect(HUD.dropBdr, bx, cy, bw, dropH, true)
	HUD.dropTxt.Position = Vector2.new(bx + 8, cy + 6)
	HUD.dropTxt.Visible = true
	setText(HUD.dropArrow, "dropArr", dropOpen and "^" or "v")
	HUD.dropArrow.Position = Vector2.new(bx + bw - 14, cy + 6)
	HUD.dropArrow.Visible = true
	HUD.hitboxes.dropdown = { x = bx, y = cy, w = bw, h = dropH }
	cy = cy + dropH + 8

	if dropOpen then
		-- Segmented filter bar (4 tabs: All / Ships / Planes / Bases)
		local filterH = 26
		setRect(HUD.filterTrack, bx, cy, bw, filterH, true)
		setRect(HUD.filterTrackBdr, bx, cy, bw, filterH, true)

		local pad = 3
		local innerW = bw - pad * 2
		local tabW = math.floor((innerW - 6) / 4)
		local tabH = filterH - pad * 2
		local ty = cy + pad

		local f1x = bx + pad
		setRect(HUD.filterAllBg, f1x, ty, tabW, tabH, true)
		HUD.filterAllTxt.Position = Vector2.new(f1x + tabW * 0.5, ty + 3)
		HUD.filterAllTxt.Visible = true

		local f2x = f1x + tabW + 2
		setRect(HUD.filterShipBg, f2x, ty, tabW, tabH, true)
		HUD.filterShipTxt.Position = Vector2.new(f2x + tabW * 0.5, ty + 3)
		HUD.filterShipTxt.Visible = true

		local f3x = f2x + tabW + 2
		setRect(HUD.filterPlaneBg, f3x, ty, tabW, tabH, true)
		HUD.filterPlaneTxt.Position = Vector2.new(f3x + tabW * 0.5, ty + 3)
		HUD.filterPlaneTxt.Visible = true

		local f4x = f3x + tabW + 2
		local tab4W = innerW - (tabW + 2) * 3
		setRect(HUD.filterBaseBg, f4x, ty, tab4W, tabH, true)
		HUD.filterBaseTxt.Position = Vector2.new(f4x + tab4W * 0.5, ty + 3)
		HUD.filterBaseTxt.Visible = true

		HUD.hitboxes.filterAll = { x = f1x, y = ty, w = tabW, h = tabH }
		HUD.hitboxes.filterShip = { x = f2x, y = ty, w = tabW, h = tabH }
		HUD.hitboxes.filterPlane = { x = f3x, y = ty, w = tabW, h = tabH }
		HUD.hitboxes.filterBase = { x = f4x, y = ty, w = tab4W, h = tabH }
		cy = cy + filterH + 8

		-- Target list card + fixed row geometry
		local rowH = 22
		local rowGap = 3
		local listH = CONFIG.MaxVisibleRows * (rowH + rowGap) + 7
		setRect(HUD.listBg, bx, cy, bw, listH, true)
		setRect(HUD.listBdr, bx, cy, bw, listH, true)
		HUD.emptyTxt.Position = Vector2.new(bx + bw * 0.5, cy + math.floor(listH * 0.5) - 6)

		for i = 1, CONFIG.MaxVisibleRows do
			local row = HUD.rows[i]
			local ry = cy + 5 + (i - 1) * (rowH + rowGap)
			row.bg.Position = Vector2.new(bx + 5, ry)
			row.bg.Size = Vector2.new(bw - 10, rowH)
			row.bar.Position = Vector2.new(bx + 5, ry + 2)
			row.bar.Size = Vector2.new(3, rowH - 4)
			row.txt.Position = Vector2.new(bx + 12, ry + 4)
			row.x, row.y, row.w, row.h = bx + 5, ry, bw - 10, rowH
		end
		cy = cy + listH + 7
	else
		hideDropdown()
	end

	-- Footer divider & legend
	HUD.footerDiv.From = Vector2.new(X + 1, cy)
	HUD.footerDiv.To = Vector2.new(X + W - 1, cy)
	HUD.footerDiv.Visible = true

	HUD.footerTxt.Position = Vector2.new(X + W * 0.5, cy + 5)
	HUD.footerTxt.Visible = true
end

-- Called at ~5 Hz (or immediately on click/hotkey) with dirty-checked setters
local function updateHUDTelemetry(now, originPos, weapon, targetEntry, targetPos, solution, errMsg)
	local isLocked = (targetEntry ~= nil and targetPos ~= nil)

	-- Header accent + status pill (always visible even when collapsed)
	local recentHit = isLocked and targetEntry.lastHitTime and ((now - targetEntry.lastHitTime) <= 1.5) and (targetEntry.recentDmg or 0) > 0
	setColor(HUD.accentBar, "accCol", weapon.color)
	setColor(HUD.statusPillBg, "pillBg", isLocked and THEME.pillLockedBg or THEME.pillIdleBg)
	if recentHit then
		setText(HUD.statusPillTxt, "pillTxt", string.format("HIT -%.0f", targetEntry.recentDmg))
		setColor(HUD.statusPillTxt, "pillCol", THEME.textWarn)
	else
		setText(HUD.statusPillTxt, "pillTxt", isLocked and "LOCKED" or "STANDBY")
		setColor(HUD.statusPillTxt, "pillCol", isLocked and THEME.textSuccess or THEME.textSecondary)
	end

	if State.hudCollapsed then return end

	-- Platform & controls
	setText(HUD.seatTxt, "seatTxt", "PLATFORM  " .. string.sub(State.currentSeatName, 1, 28))
	setText(HUD.weaponTxt, "wepTxt", weapon.name)

	setColor(HUD.autoBg, "autoBg", State.autoWeapon and THEME.autoOnBg or THEME.autoOffBg)
	setText(HUD.autoTxt, "autoTxt", State.autoWeapon and "AUTO: ON" or "AUTO: OFF")
	setColor(HUD.autoTxt, "autoCol", State.autoWeapon and THEME.textSuccess or THEME.textDanger)

	local spdDelta = State.speedDeltas[weapon.id] or 0
	setText(HUD.spdValTxt, "spdTxt", weapon.isBomb and "FREEFALL" or string.format("%d st/s", weapon.speed))
	setColor(HUD.spdValTxt, "spdCol", (not weapon.isBomb and spdDelta ~= 0) and THEME.textWarn or THEME.textAccent)

	-- Weapon dropdown rows (only update when open)
	if State.weaponDropdownOpen then
		for i = 1, #HUD.wepRows do
			local row = HUD.wepRows[i]
			local isSel = (i == State.weaponIndex)
			setColor(row.bg, "wBgC" .. i, isSel and THEME.rowSelBg or ((i % 2 == 0) and THEME.rowEven or THEME.rowOdd))
			setVis(row.bg, "wBgV" .. i, true)
			setVis(row.bar, "wBarV" .. i, isSel)
			setColor(row.txt, "wTxtC" .. i, isSel and THEME.textSuccess or THEME.textPrimary)
			setVis(row.txt, "wTxtV" .. i, true)
		end
	end

	-- Telemetry card
	local l1, l2, l3, l4
	local c1, c2, c3, c4 = THEME.textPrimary, THEME.textSecondary, THEME.textAccent, THEME.textPrimary
	if not isLocked then
		if weapon.isBomb and solution then
			l1 = "CCIP DUMB-FIRE (SEA LEVEL)"
			l2 = string.format("ALT %-4.0f st  |  FALL %.2fs", originPos.Y - CONFIG.SeaLevelY, solution.timeOfFlight)
			l3 = string.format("IMPACT RANGE: %.0f st", solution.distance or 0)
			l4 = "Press [T] to lock a moving ship."
			c1 = THEME.textAccent
			c2 = THEME.textPrimary
			c3 = THEME.textSuccess
			c4 = THEME.textMuted
		elseif weapon.isBomb and errMsg then
			l1 = "CCIP DUMB-FIRE"
			l2 = "STATUS: " .. string.upper(errMsg)
			l3 = "Climb higher to compute drop."
			l4 = ""
			c1 = THEME.textSecondary
			c2 = THEME.textDanger
			c3 = THEME.textMuted
		elseif weapon.isFixedForward and solution then
			l1 = (solution.mode == "Boresight Sea") and "PLANE CANNON (SEA IMPACT)" or "PLANE CANNON (BORESIGHT)"
			l2 = string.format("ALT %-4.0f st  |  ToF %.2fs", originPos.Y - CONFIG.SeaLevelY, solution.timeOfFlight)
			l3 = string.format("RNG %-5.0f st |  ELV %.1f deg", solution.distance or 0, solution.elevationDeg or 0)
			l4 = "Press [T] to lock an air/sea target."
			c1 = THEME.textAccent
			c2 = THEME.textPrimary
			c3 = THEME.textSuccess
			c4 = THEME.textMuted
		elseif weapon.isTorpedo and solution then
			l1 = "TORPEDO DUMB-FIRE (BOW TRACK)"
			l2 = string.format("DEPTH %-4.0f st |  RUN %.1fs", originPos.Y - CONFIG.SeaLevelY, solution.timeOfFlight)
			l3 = string.format("TRACK RANGE: %.0f st", solution.distance or 0)
			l4 = "Press [T] to lock a ship for lead."
			c1 = THEME.textAccent
			c2 = THEME.textPrimary
			c3 = THEME.textSuccess
			c4 = THEME.textMuted
		else
			l1 = "STANDBY -- NO TARGET LOCKED"
			l2 = "Aim near a vessel & press [T]"
			l3 = "or open Target dropdown below."
			l4 = ""
			c1 = THEME.textSecondary
			c2 = THEME.textMuted
			c3 = THEME.textMuted
		end
	else
		local dist = (targetPos - originPos).Magnitude
		local tSpd = targetEntry.smoothedVel.Magnitude
		local alt = targetPos.Y - CONFIG.SeaLevelY
		local dpsActive = targetEntry.lastHitTime and ((now - targetEntry.lastHitTime) <= 3.0) and (targetEntry.liveDps or 0) > 1
		if type(targetEntry.hp) == "number" then
			if dpsActive and targetEntry.hp > 0 then
				local ttk = targetEntry.hp / targetEntry.liveDps
				l1 = string.format("%-12s HP %-5.0f TTK %.0fs", string.sub(targetEntry.name, 1, 12), targetEntry.hp, ttk)
			else
				local maxHp = math.max(targetEntry.maxHP or targetEntry.hp, 1)
				local pct = math.floor((targetEntry.hp / maxHp) * 100 + 0.5)
				l1 = string.format("%-15s HP %-5.0f (%d%%)", string.sub(targetEntry.name, 1, 15), targetEntry.hp, pct)
			end
		else
			l1 = string.format("%s  [%s]", string.sub(targetEntry.name, 1, 22), string.upper(targetEntry.kind))
		end
		if dpsActive then
			l2 = string.format("DST %-5.0f  SPD %-4.0f  DPS %.0f/s", dist, tSpd, targetEntry.liveDps)
		else
			l2 = string.format("DST %-5.0f  SPD %-5.1f  ALT %.0f", dist, tSpd, alt)
		end
		if solution then
			if solution.mode == "CCIP Bomb" then
				local dropReady = (solution.missDistance or 999) < 35
				l3 = string.format("CCIP BOMB  |  FALL %.2fs", solution.timeOfFlight)
				l4 = string.format("MISS %.1f st  %s", solution.missDistance or 0, dropReady and "[DROP NOW]" or "")
				c4 = dropReady and THEME.textSuccess or THEME.textWarn
			elseif solution.gunMissDistance ~= nil then
				local onTarget = solution.gunMissDistance < 22
				l3 = string.format("PLANE GUN  |  ToF %.2fs", solution.timeOfFlight)
				l4 = string.format("OFF-BORE %.0f st %s", solution.gunMissDistance, onTarget and "[ON TARGET]" or "")
				c4 = onTarget and THEME.textSuccess or THEME.textWarn
			elseif solution.mode == "Torpedo" then
				local aligned = (solution.torpMissDistance ~= nil and solution.torpMissDistance < 40)
				l3 = string.format("TORPEDO    |  ToF %.1fs", solution.timeOfFlight)
				if solution.torpMissDistance ~= nil then
					l4 = string.format("OFF-BOW %.0f st %s", solution.torpMissDistance, aligned and "[FIRE NOW]" or "")
					c4 = aligned and THEME.textSuccess or THEME.textWarn
				else
					l4 = string.format("RUN %.0f st  LEAD %.0f,%.0f", solution.distance or 0, solution.aimPos.X, solution.aimPos.Z)
					c4 = THEME.textAccent
				end
			else
				l3 = string.format("%-10s |  ToF %.2fs", string.upper(solution.mode), solution.timeOfFlight)
				l4 = string.format("ELV %5.1f deg  LEAD %.0f,%.0f,%.0f", solution.elevationDeg, solution.aimPos.X, solution.aimPos.Y, solution.aimPos.Z)
				c4 = THEME.textSuccess
			end
		else
			l3 = "NO SOLUTION: " .. string.upper(errMsg or "INVALID")
			l4 = ""
			c3 = THEME.textDanger
		end
	end

	setText(HUD.teleLines[1], "teleT1", l1); setColor(HUD.teleLines[1], "teleC1", c1); setVis(HUD.teleLines[1], "teleV1", l1 ~= "")
	setText(HUD.teleLines[2], "teleT2", l2); setColor(HUD.teleLines[2], "teleC2", c2); setVis(HUD.teleLines[2], "teleV2", l2 ~= "")
	setText(HUD.teleLines[3], "teleT3", l3); setColor(HUD.teleLines[3], "teleC3", c3); setVis(HUD.teleLines[3], "teleV3", l3 ~= "")
	setText(HUD.teleLines[4], "teleT4", l4); setColor(HUD.teleLines[4], "teleC4", c4); setVis(HUD.teleLines[4], "teleV4", l4 ~= "")

	-- Target dropdown summary label
	local dropStr
	if isLocked then
		dropStr = string.format("TARGET: %s (%.0fst)", string.sub(targetEntry.name, 1, 14), targetEntry.cachedDist or 0)
	else
		dropStr = string.format("TARGET: None (%d contacts)", #State.targets)
	end
	setText(HUD.dropTxt, "dropTxt", dropStr)
	setColor(HUD.dropTxt, "dropCol", isLocked and THEME.textSuccess or THEME.textSecondary)

	-- Filter tabs (only update colors when dropdown is open)
	if State.dropdownOpen then
		local isAll = (State.filter == "All")
		local isShip = (State.filter == "Ship")
		local isPlane = (State.filter == "Plane")
		local isBase = (State.filter == "Base")
		setColor(HUD.filterAllBg, "fAllBg", isAll and THEME.btnActiveBg or THEME.cardBg)
		setColor(HUD.filterAllTxt, "fAllCol", isAll and THEME.textPrimary or THEME.textSecondary)
		setColor(HUD.filterShipBg, "fShipBg", isShip and THEME.btnActiveBg or THEME.cardBg)
		setColor(HUD.filterShipTxt, "fShipCol", isShip and THEME.textPrimary or THEME.textSecondary)
		setColor(HUD.filterPlaneBg, "fPlnBg", isPlane and THEME.btnActiveBg or THEME.cardBg)
		setColor(HUD.filterPlaneTxt, "fPlnCol", isPlane and THEME.textPrimary or THEME.textSecondary)
		setColor(HUD.filterBaseBg, "fBasBg", isBase and THEME.btnActiveBg or THEME.cardBg)
		setColor(HUD.filterBaseTxt, "fBasCol", isBase and THEME.textPrimary or THEME.textSecondary)
	end
end

-- Decoupled target list row refresh (~1.25 Hz or on filter/selection change)
local function updateHUDTargetList()
	if State.hudCollapsed or not State.dropdownOpen then return end

	local list = State.filteredSnapshot
	local count = math.min(#list, CONFIG.MaxVisibleRows)
	setVis(HUD.emptyTxt, "emptyV", count == 0)

	for i = 1, count do
		local entry = list[i]
		local row = HUD.rows[i]
		local isSelected = (State.selectedAddr == entry.addr)
		local dist = entry.cachedDist or 0
		local spd = entry.smoothedVel.Magnitude

		setColor(row.bg, "rBgC" .. i, isSelected and THEME.rowSelBg or ((i % 2 == 0) and THEME.rowEven or THEME.rowOdd))
		setVis(row.bg, "rBgV" .. i, true)
		setVis(row.bar, "rBarV" .. i, isSelected)

		local kindTag = (entry.kind == "Plane" and "[AIR]") or (entry.kind == "Base" and "[BAS]") or "[SEA]"
		setColor(row.txt, "rTxtC" .. i, isSelected and THEME.textSuccess or THEME.textPrimary)
		setText(row.txt, "rTxtS" .. i, string.format("%-5s %-13s %4.0fst %3.0f/s",
			kindTag,
			string.sub(entry.name, 1, 13),
			dist,
			spd
		))
		setVis(row.txt, "rTxtV" .. i, true)
		row.addr = entry.addr
	end
	for i = count + 1, CONFIG.MaxVisibleRows do
		local row = HUD.rows[i]
		setVis(row.bg, "rBgV" .. i, false)
		setVis(row.bar, "rBarV" .. i, false)
		setVis(row.txt, "rTxtV" .. i, false)
		row.addr = nil
	end
end

--------------------------------------------------------------------------------
-- INPUT HANDLING (EDGE-TRIGGERED VK KEYS + MOUSE CLICKS ON DRAWING HUD)
--------------------------------------------------------------------------------
local prevKeyState = {}
local prevMouse1 = false

local function wasKeyJustPressed(vk)
	local down = iskeypressed(vk)
	local just = down and not prevKeyState[vk]
	prevKeyState[vk] = down
	return just
end

local function handleHUDClick(mx, my)
	local hb = HUD.hitboxes
	if not hb then return end

	if hb.collapse and pointInRect(mx, my, hb.collapse.x, hb.collapse.y, hb.collapse.w, hb.collapse.h) then
		State.hudCollapsed = not State.hudCollapsed
		State.hudLayoutDirty = true
		State.hudDirty = true
		State.listDirty = true
		return
	end
	if State.hudCollapsed then return end

	if hb.weapon and pointInRect(mx, my, hb.weapon.x, hb.weapon.y, hb.weapon.w, hb.weapon.h) then
		State.weaponDropdownOpen = not State.weaponDropdownOpen
		if State.weaponDropdownOpen then
			State.dropdownOpen = false
		end
		State.hudLayoutDirty = true
		State.hudDirty = true
		return
	end
	if hb.auto and pointInRect(mx, my, hb.auto.x, hb.auto.y, hb.auto.w, hb.auto.h) then
		State.autoWeapon = not State.autoWeapon
		State.hudDirty = true
		return
	end
	if State.weaponDropdownOpen then
		for i = 1, #HUD.wepRows do
			local row = HUD.wepRows[i]
			if pointInRect(mx, my, row.x, row.y, row.w, row.h) then
				State.autoWeapon = false
				State.weaponIndex = row.idx
				State.weaponDropdownOpen = false
				State.hudLayoutDirty = true
				State.hudDirty = true
				return
			end
		end
	end
	if hb.spdMinus and pointInRect(mx, my, hb.spdMinus.x, hb.spdMinus.y, hb.spdMinus.w, hb.spdMinus.h) then
		local base = CONFIG.Weapons[State.weaponIndex] or CONFIG.Weapons[1]
		State.speedDeltas[base.id] = (State.speedDeltas[base.id] or 0) - 25
		State.hudDirty = true
		return
	end
	if hb.spdReset and pointInRect(mx, my, hb.spdReset.x, hb.spdReset.y, hb.spdReset.w, hb.spdReset.h) then
		local base = CONFIG.Weapons[State.weaponIndex] or CONFIG.Weapons[1]
		if (State.speedDeltas[base.id] or 0) ~= 0 then
			State.speedDeltas[base.id] = 0
			State.hudDirty = true
		end
		return
	end
	if hb.spdPlus and pointInRect(mx, my, hb.spdPlus.x, hb.spdPlus.y, hb.spdPlus.w, hb.spdPlus.h) then
		local base = CONFIG.Weapons[State.weaponIndex] or CONFIG.Weapons[1]
		State.speedDeltas[base.id] = (State.speedDeltas[base.id] or 0) + 25
		State.hudDirty = true
		return
	end
	if hb.dropdown and pointInRect(mx, my, hb.dropdown.x, hb.dropdown.y, hb.dropdown.w, hb.dropdown.h) then
		State.dropdownOpen = not State.dropdownOpen
		if State.dropdownOpen then
			State.weaponDropdownOpen = false
		end
		State.hudLayoutDirty = true
		State.hudDirty = true
		State.listDirty = true
		return
	end
	if not State.dropdownOpen then return end

	if hb.filterAll and pointInRect(mx, my, hb.filterAll.x, hb.filterAll.y, hb.filterAll.w, hb.filterAll.h) then
		State.filter = "All"
		State.hudDirty = true
		State.listDirty = true
		return
	end
	if hb.filterShip and pointInRect(mx, my, hb.filterShip.x, hb.filterShip.y, hb.filterShip.w, hb.filterShip.h) then
		State.filter = "Ship"
		State.hudDirty = true
		State.listDirty = true
		return
	end
	if hb.filterPlane and pointInRect(mx, my, hb.filterPlane.x, hb.filterPlane.y, hb.filterPlane.w, hb.filterPlane.h) then
		State.filter = "Plane"
		State.hudDirty = true
		State.listDirty = true
		return
	end
	if hb.filterBase and pointInRect(mx, my, hb.filterBase.x, hb.filterBase.y, hb.filterBase.w, hb.filterBase.h) then
		State.filter = "Base"
		State.hudDirty = true
		State.listDirty = true
		return
	end

	for i = 1, CONFIG.MaxVisibleRows do
		local row = HUD.rows[i]
		if row.addr and pointInRect(mx, my, row.x, row.y, row.w, row.h) then
			if State.selectedAddr == row.addr then
				State.selectedAddr = nil
			else
				State.selectedAddr = row.addr
			end
			State.dropdownOpen = false
			State.hudLayoutDirty = true
			State.hudDirty = true
			State.listDirty = true
			return
		end
	end
end

local function sortByCachedDist(a, b)
	return (a.cachedDist or 1e9) < (b.cachedDist or 1e9)
end

-- Refreshes unselected target distances/speeds and sorts State.filteredSnapshot in-place
local function refreshFilteredTargets(originPos)
	local out = State.filteredSnapshot
	local n = 0
	local list = State.targets
	for i = 1, #list do
		local entry = list[i]
		if entry.mainPart then
			if State.filter == "All" or entry.kind == State.filter then
				local p = safePartPos(entry.mainPart)
				if p then
					entry.cachedDist = (p - originPos).Magnitude
					if entry.addr ~= State.selectedAddr then
						local v = safePartVel(entry.mainPart)
						if v then
							entry.smoothedVel = v
						end
					end
					n = n + 1
					out[n] = entry
				end
			end
		end
	end
	for i = n + 1, #out do
		out[i] = nil
	end
	if n > 1 then
		table.sort(out, sortByCachedDist)
	end
	return out
end

local function cycleSelectedTarget(originPos)
	local list = refreshFilteredTargets(originPos)
	if #list == 0 then
		State.selectedAddr = nil
		State.hudDirty = true
		State.listDirty = true
		return
	end
	if not State.selectedAddr then
		State.selectedAddr = list[1].addr
		State.hudDirty = true
		State.listDirty = true
		return
	end
	for i = 1, #list do
		if list[i].addr == State.selectedAddr then
			State.selectedAddr = list[(i % #list) + 1].addr
			State.hudDirty = true
			State.listDirty = true
			return
		end
	end
	State.selectedAddr = list[1].addr
	State.hudDirty = true
	State.listDirty = true
end

local function lockTargetNearestToCursor(vw, vh)
	if not Mouse then return end
	local mx, my = Mouse.X, Mouse.Y
	local bestAddr = nil
	local bestDist = math.huge
	local list = State.filteredSnapshot

	for i = 1, #list do
		local entry = list[i]
		local pos = safePartPos(entry.mainPart)
		if pos then
			local sp, onScreen = safeWorldToScreen(pos, vw, vh)
			if onScreen then
				local dx = sp.X - mx
				local dy = sp.Y - my
				local d = math.sqrt(dx * dx + dy * dy)
				if d < bestDist then
					bestDist = d
					bestAddr = entry.addr
				end
			end
		end
	end

	if bestAddr then
		State.selectedAddr = bestAddr
		State.hudDirty = true
		State.listDirty = true
	end
end

--------------------------------------------------------------------------------
-- 3D -> 2D OVERLAY RENDERER (CALLED INSIDE RenderStepped, LOCKED TARGET ONLY)
--------------------------------------------------------------------------------
local function renderOverlay(now, vw, vh, camPos, originPos, targetEntry, tPos, solution, weapon)
	local hasTarget = (targetEntry ~= nil and tPos ~= nil)
	local isDumbOverlay = ((weapon.isBomb or weapon.isFixedForward or weapon.isTorpedo) and solution ~= nil and not hasTarget)
	if not hasTarget and not isDumbOverlay then
		hideOverlay()
		return
	end

	Overlay.isVisible = true

	-- Target bracket + live HP bar & hit confirmation (only when a target is locked)
	if hasTarget then
		local tScreen, tVis = safeWorldToScreen(tPos, vw, vh)
		if tVis then
			local hitActive = targetEntry.lastHitTime and ((now - targetEntry.lastHitTime) <= 1.2) and (targetEntry.recentDmg or 0) > 0
			Overlay.targetBox.Position = Vector2.new(tScreen.X - 15, tScreen.Y - 15)
			setColor(Overlay.targetBox, "tBoxC", hitActive and THEME.textSuccess or THEME.targetBoxIdle)
			setVis(Overlay.targetBox, "tBoxV", true)

			local hpVal = (type(targetEntry.hp) == "number") and math.floor(targetEntry.hp + 0.5) or -1
			if Overlay.lastTargetAddr ~= targetEntry.addr or Overlay.lastTargetHp ~= hpVal then
				Overlay.lastTargetAddr = targetEntry.addr
				Overlay.lastTargetHp = hpVal
				local baseTag = targetEntry.tagText or targetEntry.name
				local lblText = (hpVal >= 0) and string.format("%s | %d HP", baseTag, hpVal) or baseTag
				setText(Overlay.targetLabel, "tLblT", lblText)
			end
			Overlay.targetLabel.Position = Vector2.new(tScreen.X, tScreen.Y - 32)
			setVis(Overlay.targetLabel, "tLblV", true)

			-- Color-coded HP bar under target bracket (Size only written when fill width changes)
			if hpVal >= 0 and (targetEntry.maxHP or 0) > 0 then
				local hpPct = math.max(0, math.min(1, targetEntry.hp / targetEntry.maxHP))
				local fillW = math.max(1, math.floor(34 * hpPct + 0.5))
				local barCol = (hpPct > 0.5) and THEME.textSuccess or ((hpPct > 0.25) and THEME.textWarn or THEME.textDanger)
				Overlay.hpBarBg.Position = Vector2.new(tScreen.X - 18, tScreen.Y + 18)
				setVis(Overlay.hpBarBg, "hpBgV", true)
				Overlay.hpBarFill.Position = Vector2.new(tScreen.X - 17, tScreen.Y + 19)
				if Overlay.lastHpFillW ~= fillW then
					Overlay.lastHpFillW = fillW
					Overlay.hpBarFill.Size = Vector2.new(fillW, 3)
				end
				setColor(Overlay.hpBarFill, "hpFillC", barCol)
				setVis(Overlay.hpBarFill, "hpFillV", true)
			else
				setVis(Overlay.hpBarBg, "hpBgV", false)
				setVis(Overlay.hpBarFill, "hpFillV", false)
			end

			if hitActive then
				local rDmg = math.floor((targetEntry.recentDmg or 0) + 0.5)
				local rDps = math.floor((targetEntry.liveDps or 0) + 0.5)
				local hitKey = rDmg * 100000 + rDps
				if Overlay.lastHitKey ~= hitKey then
					Overlay.lastHitKey = hitKey
					local dpsStr = (rDps > 1)
						and string.format("HIT -%d (%d/s)", rDmg, rDps)
						or string.format("HIT -%d", rDmg)
					setText(Overlay.hitLabel, "hitLblT", dpsStr)
				end
				Overlay.hitLabel.Position = Vector2.new(tScreen.X, tScreen.Y + 26)
				setVis(Overlay.hitLabel, "hitLblV", true)
			else
				setVis(Overlay.hitLabel, "hitLblV", false)
			end
		else
			setVis(Overlay.targetBox, "tBoxV", false)
			setVis(Overlay.targetLabel, "tLblV", false)
			setVis(Overlay.hitLabel, "hitLblV", false)
			setVis(Overlay.hpBarBg, "hpBgV", false)
			setVis(Overlay.hpBarFill, "hpFillV", false)
		end
	else
		setVis(Overlay.targetBox, "tBoxV", false)
		setVis(Overlay.targetLabel, "tLblV", false)
		setVis(Overlay.hitLabel, "hitLblV", false)
		setVis(Overlay.hpBarBg, "hpBgV", false)
		setVis(Overlay.hpBarFill, "hpFillV", false)
	end

	if not solution then
		for i = 1, Overlay.activeArcs do
			setVis(Overlay.arcLines[i], "arcV" .. i, false)
		end
		Overlay.activeArcs = 0
		setVis(Overlay.leadLine, "leadV", false)
		setVis(Overlay.gunPip, "gunPipV", false)
		setVis(Overlay.gunLine, "gunLineV", false)
		setVis(Overlay.aimRing, "ringV", false)
		setVis(Overlay.aimDot, "dotV", false)
		setVis(Overlay.aimLabel, "aimLblV", false)
		return
	end

	local col = weapon.color
	local tof = solution.timeOfFlight

	-- Trajectory arc:
	--   - Fixed-forward plane guns: draws YOUR PLANE'S ACTUAL curved bullet trajectory along nose LookVector
	--   - Torpedo: draws multi-segment sea-level bow track so visible segments persist even if bow/end is offscreen
	--   - Turreted / CCIP weapons: draws ideal intercept / bomb arc (1 line if flat, 12 if curved)
	local arcVel = (weapon.isFixedForward and solution.actualBulletVel) or solution.launchVel
	local isMultiSegTorp = (weapon.isTorpedo and solution.seaOrigin ~= nil and solution.actualTorpEnd ~= nil)
	local segCount = (solution.gravity <= 1e-4 and not isMultiSegTorp) and 1 or CONFIG.ArcSegments
	if segCount == 1 then
		local startWorld = solution.seaOrigin or originPos
		local endWorld = (weapon.isFixedForward and solution.bulletAtTof)
			or (weapon.isTorpedo and solution.actualTorpEnd)
			or solution.interceptPos
		local p0, v0 = safeWorldToScreen(startWorld, vw, vh)
		local p1, v1 = safeWorldToScreen(endWorld, vw, vh)
		local seg = Overlay.arcLines[1]
		if v0 and v1 then
			seg.From = p0
			seg.To = p1
			setColor(seg, "arcC1", col)
			setVis(seg, "arcV1", true)
		else
			setVis(seg, "arcV1", false)
		end
	elseif isMultiSegTorp then
		local sStart = solution.seaOrigin
		local sDelta = solution.actualTorpEnd - sStart
		local prevScreen, prevVis = safeWorldToScreen(sStart, vw, vh)
		for i = 1, segCount do
			local currWorld = sStart + sDelta * (i / segCount)
			local currScreen, currVis = safeWorldToScreen(currWorld, vw, vh)
			local seg = Overlay.arcLines[i]
			if prevVis and currVis then
				seg.From = prevScreen
				seg.To = currScreen
				setColor(seg, "arcC" .. i, col)
				setVis(seg, "arcV" .. i, true)
			else
				setVis(seg, "arcV" .. i, false)
			end
			prevScreen, prevVis = currScreen, currVis
		end
	else
		local prevScreen, prevVis = safeWorldToScreen(originPos, vw, vh)
		for i = 1, segCount do
			local u = (i / segCount) * tof
			local currWorld = Trajectory.samplePoint(originPos, arcVel, solution.gravity, u)
			local currScreen, currVis = safeWorldToScreen(currWorld, vw, vh)
			local seg = Overlay.arcLines[i]
			if prevVis and currVis then
				seg.From = prevScreen
				seg.To = currScreen
				setColor(seg, "arcC" .. i, col)
				setVis(seg, "arcV" .. i, true)
			else
				setVis(seg, "arcV" .. i, false)
			end
			prevScreen, prevVis = currScreen, currVis
		end
	end

	-- Hide any leftover segments if switching from curved -> flat
	if Overlay.activeArcs > segCount then
		for i = segCount + 1, Overlay.activeArcs do
			setVis(Overlay.arcLines[i], "arcV" .. i, false)
		end
	end
	Overlay.activeArcs = segCount

	-- Secondary pip & steering cue:
	--   - Fixed-forward plane guns: gunPip = bulletAtTof, gunLine = bulletAtTof -> interceptPos
	--   - Locked CCIP Bomb: gunPip = predicted ship position at impact (futureTargetPos), gunLine = impactPos -> futureTargetPos
	--   - Turreted AA / Ship Guns: gunLine is handled below as interceptPos -> aimRing tether (no double setVis)
	local gunLineHandledByTether = (hasTarget and not weapon.isFixedForward and not weapon.isBomb and not weapon.isTorpedo)
	if weapon.isFixedForward and solution.bulletAtTof then
		local gpScr, gpVis = safeWorldToScreen(solution.bulletAtTof, vw, vh)
		if gpVis then
			local onTgt = hasTarget and ((solution.gunMissDistance or 999) < 22)
			Overlay.gunPip.Position = gpScr
			setColor(Overlay.gunPip, "gunPipC", onTgt and THEME.textSuccess or col)
			setVis(Overlay.gunPip, "gunPipV", true)
			if hasTarget then
				local ipScr, ipVis = safeWorldToScreen(solution.interceptPos, vw, vh)
				if ipVis then
					Overlay.gunLine.From = gpScr
					Overlay.gunLine.To = ipScr
					setColor(Overlay.gunLine, "gunLineC", onTgt and THEME.textSuccess or col)
					setVis(Overlay.gunLine, "gunLineV", true)
				else
					setVis(Overlay.gunLine, "gunLineV", false)
				end
			else
				setVis(Overlay.gunLine, "gunLineV", false)
			end
		else
			setVis(Overlay.gunPip, "gunPipV", false)
			setVis(Overlay.gunLine, "gunLineV", false)
		end
	elseif weapon.isTorpedo and solution.actualTorpEnd then
		local tpScr, tpVis = safeWorldToScreen(solution.actualTorpEnd, vw, vh)
		if tpVis then
			local aligned = hasTarget and ((solution.torpMissDistance or 999) < 40)
			Overlay.gunPip.Position = tpScr
			setColor(Overlay.gunPip, "gunPipC", aligned and THEME.textSuccess or col)
			setVis(Overlay.gunPip, "gunPipV", true)
			if hasTarget then
				local ipScr, ipVis = safeWorldToScreen(solution.interceptPos, vw, vh)
				if ipVis then
					Overlay.gunLine.From = tpScr
					Overlay.gunLine.To = ipScr
					setColor(Overlay.gunLine, "gunLineC", aligned and THEME.textSuccess or THEME.textWarn)
					setVis(Overlay.gunLine, "gunLineV", true)
				else
					setVis(Overlay.gunLine, "gunLineV", false)
				end
			else
				setVis(Overlay.gunLine, "gunLineV", false)
			end
		else
			setVis(Overlay.gunPip, "gunPipV", false)
			setVis(Overlay.gunLine, "gunLineV", false)
		end
	elseif solution.mode == "CCIP Bomb" and solution.futureTargetPos then
		local ftScr, ftVis = safeWorldToScreen(solution.futureTargetPos, vw, vh)
		local impScr, impVis = safeWorldToScreen(solution.interceptPos, vw, vh)
		if ftVis then
			local dropReady = (solution.missDistance or 999) < 35
			Overlay.gunPip.Position = ftScr
			setColor(Overlay.gunPip, "gunPipC", dropReady and THEME.textSuccess or THEME.textWarn)
			setVis(Overlay.gunPip, "gunPipV", true)
			if impVis then
				Overlay.gunLine.From = impScr
				Overlay.gunLine.To = ftScr
				setColor(Overlay.gunLine, "gunLineC", dropReady and THEME.textSuccess or THEME.textDanger)
				setVis(Overlay.gunLine, "gunLineV", true)
			else
				setVis(Overlay.gunLine, "gunLineV", false)
			end
		else
			setVis(Overlay.gunPip, "gunPipV", false)
			setVis(Overlay.gunLine, "gunLineV", false)
		end
	else
		setVis(Overlay.gunPip, "gunPipV", false)
		if not gunLineHandledByTether then
			setVis(Overlay.gunLine, "gunLineV", false)
		end
	end

	-- Target motion lead line (current target pos -> predicted future pos at impact)
	if hasTarget then
		local leadB = (solution.mode == "CCIP Bomb" and solution.futureTargetPos) or solution.interceptPos
		local laScr, laVis = safeWorldToScreen(tPos, vw, vh)
		local lbScr, lbVis = safeWorldToScreen(leadB, vw, vh)
		if laVis and lbVis then
			Overlay.leadLine.From = laScr
			Overlay.leadLine.To = lbScr
			setColor(Overlay.leadLine, "leadC", THEME.textWarn)
			setVis(Overlay.leadLine, "leadV", true)
		else
			setVis(Overlay.leadLine, "leadV", false)
		end
	else
		setVis(Overlay.leadLine, "leadV", false)
	end

	-- Lead aim reticle (exact 3rd-person Mouse.Hit world point along launchDir):
	--   - CCIP Bomb / Torpedo / Boresight: impact point directly
	--   - Turreted Guns (AA, Ship Turret, RPG): solves exact 3rd-person Mouse.Hit point along launchDir
	--     (intersects SeaLevelY when aiming downward, else the 10000st skybox sphere around camPos)
	--     so 3rd-person camera parallax never pulls the turret off launchDir.
	local reticleWorld = solution.aimPos
	local isBoresight = (solution.mode == "Boresight" or solution.mode == "Boresight Sea")
	if not weapon.isBomb and not weapon.isTorpedo and not isBoresight and solution.launchDir then
		local ld = solution.launchDir
		local usedSea = false
		if ld.Y < -0.002 and originPos.Y > CONFIG.SeaLevelY then
			local sSea = (CONFIG.SeaLevelY - originPos.Y) / ld.Y
			if sSea > 0 and sSea <= 10000 then
				reticleWorld = originPos + ld * sSea
				usedSea = true
			end
		end
		if not usedSea then
			-- Solve |originPos + ld * s - camPos| = 10000 so Mouse.Hit lands dead-on reticleWorld
			local oc = originPos - camPos
			local b = oc:Dot(ld)
			local c = oc:Dot(oc) - 1e8 -- 10000^2
			local disc = b * b - c
			local sSky = (disc >= 0) and (-b + math.sqrt(disc)) or 10000
			if sSky < 100 then sSky = 10000 end
			reticleWorld = originPos + ld * sSky
		end
	end
	local aimScr, aimVis = safeWorldToScreen(reticleWorld, vw, vh)
	if aimVis then
		local dropReady = (solution.mode == "CCIP Bomb" and (solution.missDistance or 999) < 35)
		local retCol = dropReady and THEME.textSuccess or col
		Overlay.aimRing.Position = aimScr
		setColor(Overlay.aimRing, "ringC", retCol)
		setVis(Overlay.aimRing, "ringV", true)

		Overlay.aimDot.Position = aimScr
		setColor(Overlay.aimDot, "dotC", retCol)
		setVis(Overlay.aimDot, "dotV", true)

		-- For AA / Ship Turret, if 3rd-person parallax/elevation separates aimRing from interceptPos,
		-- draw a subtle tether line from interceptPos -> aimRing so it never looks like a disconnected double aim
		if gunLineHandledByTether then
			local ipScr, ipVis = safeWorldToScreen(solution.interceptPos, vw, vh)
			if ipVis then
				local dx = aimScr.X - ipScr.X
				local dy = aimScr.Y - ipScr.Y
				if (dx * dx + dy * dy) > 64 then
					Overlay.gunLine.From = ipScr
					Overlay.gunLine.To = aimScr
					setColor(Overlay.gunLine, "gunLineC", retCol)
					setVis(Overlay.gunLine, "gunLineV", true)
				else
					setVis(Overlay.gunLine, "gunLineV", false)
				end
			else
				setVis(Overlay.gunLine, "gunLineV", false)
			end
		end

		local modeTag = solution.mode
		local aimKey
		if modeTag == "CCIP Bomb" then
			aimKey = math.floor(tof * 10 + 0.5) * 100000 + math.floor((solution.missDistance or 0) + 0.5)
		elseif modeTag == "CCIP Dumb" then
			aimKey = math.floor(tof * 10 + 0.5)
		elseif modeTag == "Torpedo" or modeTag == "Torpedo Track" then
			aimKey = math.floor(tof * 10 + 0.5) * 10000 + math.floor((solution.distance or 0) * 0.1 + 0.5)
		elseif isBoresight then
			aimKey = math.floor(tof * 10 + 0.5) * 10000 + math.floor((solution.distance or 0) * 0.1 + 0.5)
		else
			aimKey = math.floor(tof * 100 + 0.5) * 1000 + math.floor(solution.elevationDeg + 0.5)
		end
		if Overlay.lastAimKey ~= aimKey or Overlay.lastAimMode ~= modeTag then
			Overlay.lastAimKey = aimKey
			Overlay.lastAimMode = modeTag
			local aimText
			if modeTag == "CCIP Bomb" then
				aimText = string.format("DROP %.1fs (%.0fst)", tof, solution.missDistance or 0)
			elseif modeTag == "CCIP Dumb" then
				aimText = string.format("CCIP %.1fs", tof)
			elseif modeTag == "Torpedo" then
				aimText = string.format("TORP %.1fs (%.0fst)", tof, solution.distance or 0)
			elseif modeTag == "Torpedo Track" then
				aimText = string.format("TORP %.0fst", solution.distance or 0)
			elseif modeTag == "Boresight Sea" then
				aimText = string.format("SEA %.1fs (%.0fst)", tof, solution.distance or 0)
			elseif modeTag == "Boresight" then
				aimText = string.format("GUN %.0fst", solution.distance or 0)
			else
				aimText = string.format("AIM %.2fs | %.0f deg", tof, solution.elevationDeg)
			end
			setText(Overlay.aimLabel, "aimLblT", aimText)
		end
		Overlay.aimLabel.Position = Vector2.new(aimScr.X, aimScr.Y + 20)
		setVis(Overlay.aimLabel, "aimLblV", true)
	else
		setVis(Overlay.aimRing, "ringV", false)
		setVis(Overlay.aimDot, "dotV", false)
		setVis(Overlay.aimLabel, "aimLblV", false)
		if gunLineHandledByTether then
			setVis(Overlay.gunLine, "gunLineV", false)
		end
	end
end

--------------------------------------------------------------------------------
-- TEARDOWN / STOP SWITCH
--------------------------------------------------------------------------------
local renderConn = nil

local function stopScript()
	if not State.running then return end
	State.running = false
	if renderConn then
		pcall(function() renderConn:Disconnect() end)
		renderConn = nil
	end
	for i = 1, #allDrawings do
		pcall(function() allDrawings[i]:Remove() end)
	end
	allDrawings = {}
	propCache = {}
	if type(notify) == "function" then
		notify("Trajectory HUD stopped.", "NavWarfare", 2)
	end
end

_G.NavWarfareStop = stopScript

--------------------------------------------------------------------------------
-- START COLLECTOR + RENDERER
--------------------------------------------------------------------------------
task.spawn(function()
	local lastScan = 0
	while State.running do
		local now = tick()
		-- Defer Workspace scans while player is actively firing (F) to prevent stutter
		local firing = isrbxactive() and iskeypressed(CONFIG.FireKey)
		if firing and (now - lastScan) < CONFIG.MaxFireDefer then
			task.wait(0.15)
		else
			pcall(collectFrameData)
			lastScan = tick()
			task.wait(CONFIG.ScanInterval)
		end
	end
end)

renderConn = RunService.RenderStepped:Connect(function()
	if not State.running then return end

	local cam = Workspace.CurrentCamera
	if not cam then return end

	local vp = cam.ViewportSize
	local vw = (vp and vp.X > 0) and vp.X or 1920
	local vh = (vp and vp.Y > 0) and vp.Y or 1080
	local now = tick()

	-- 1. Read camera pos, shooter origin & velocity, and cached ping (~2 Hz)
	local camPos = cam.Position
	if not isValidVec3(camPos) then camPos = Vector3.zero end

	if now - State.lastPingPoll >= 0.5 then
		State.lastPingPoll = now
		if type(GetPingValue) == "function" then
			local ok, ms = pcall(GetPingValue)
			if ok and type(ms) == "number" and ms >= 0 and ms < 2000 then
				State.pingSec = ms * 0.001
			end
		end
	end

	-- Live per-frame ship weapon mode & group-isolated active turret tracker:
	-- 1. Main vs AA mode comes authoritatively from InfoFrame.ChangeGun.Text / Ship.GunNum (never inverted).
	-- 2. Switching Main <-> AA immediately clears stale turret rotation state.
	-- 3. Active turret tracking ONLY considers unoccupied turrets belonging to the active gun group
	--    (AA turrets in AA mode, Main turrets in Main mode), preventing cross-group hijacks and teammate interference.
	local activeShipTurret = nil

	if State.shipVehAddr ~= nil then
		-- Step A: Determine authoritative Main (false) vs Ship AA (true) state from ChangeGun / Ship.GunNum
		local shipIsAA = false
		local cgText = safeReadText(State.shipChangeGunBtn)
		if cgText and State.shipChangeGunInitText and cgText ~= State.shipChangeGunInitText then
			shipIsAA = true
		elseif State.shipGunNumObj and State.shipGunNumInit ~= nil then
			local gn = safeReadVal(State.shipGunNumObj)
			if type(gn) == "number" and gn ~= State.shipGunNumInit then
				shipIsAA = true
			end
		end

		local isSubmarine = (State.shipVehName == "Submarine")
		if State.autoWeapon and not State.hasToolOverride then
			local mainIdx = isSubmarine and 6 or 2 -- Submarine main weapon is Torpedo (6), surface ships use ShipTurret (2)
			local desiredIdx = shipIsAA and 1 or mainIdx
			if State.weaponIndex ~= desiredIdx then
				State.weaponIndex = desiredIdx
				State.hudDirty = true
			end
		end

		-- Reset turret rotation scores the instant Main <-> AA flips
		if State.lastShipIsAA ~= shipIsAA then
			State.lastShipIsAA = shipIsAA
			State.activeShipTurretId = nil
			if State.shipTurretsById then
				for _, entry in pairs(State.shipTurretsById) do
					entry.moveScore = 0
					entry.lastMoveTime = 0
					entry.prevDot = nil
					entry.prevY = nil
				end
			end
		end

		-- Step B: Resolve the exact active turret ONLY within the currently active gun group
		local weaponNow = getWeapon()
		local wantAA = (weaponNow.id == "AA")
		local wantShipGroup = (weaponNow.id == "AA" or weaponNow.id == "ShipTurret")

		if wantShipGroup and State.shipTurretsById then
			local lpName = LocalPlayer and LocalPlayer.Name or ""
			-- Refresh per-turret Occupant flags at ~4 Hz (not 144 Hz) to save pcall/memory overhead
			local pollOcc = (now - State.lastTurretOccPoll) >= 0.25
			if pollOcc then
				State.lastTurretOccPoll = now
			end

			local shipLook = safePartLookVec(State.shooterVelPart)
			local currentEntry = State.activeShipTurretId and State.shipTurretsById[State.activeShipTurretId] or nil
			if currentEntry and (currentEntry.isAA ~= wantAA or currentEntry.occupiedByOther) then
				State.activeShipTurretId = nil
				currentEntry = nil
			end

			local directOccEntry = nil
			local firstGroupEntry = nil
			local bestOther = nil
			local bestOtherScore = 0.012

			for _, entry in pairs(State.shipTurretsById) do
				if pollOcc and entry.occObj then
					local ov = safeReadVal(entry.occObj)
					entry.occupiedByOther = (type(ov) == "string" and ov ~= "" and ov ~= lpName)
					entry.occupiedByMe = (ov == lpName)
				end

				if entry.isAA == wantAA and not entry.occupiedByOther then
					if not firstGroupEntry then firstGroupEntry = entry end
					if entry.occupiedByMe then directOccEntry = entry end

					local tLook = safePartLookVec(entry.rotPart)
					if tLook then
						local dot = shipLook and tLook:Dot(shipLook) or tLook.X
						local ty = tLook.Y
						if entry.prevDot ~= nil then
							local delta = math.abs(dot - entry.prevDot) + math.abs(ty - entry.prevY)
							if delta < 0.005 then delta = 0 end
							entry.moveScore = entry.moveScore * 0.85 + delta
							if delta > 0.005 then
								entry.lastMoveTime = now
							end
						end
						entry.prevDot = dot
						entry.prevY = ty

						if entry ~= currentEntry and entry.moveScore > bestOtherScore then
							bestOtherScore = entry.moveScore
							bestOther = entry
						end
					end
				else
					entry.moveScore = 0
					entry.prevDot = nil
					entry.prevY = nil
				end
			end

			if directOccEntry then
				State.activeShipTurretId = directOccEntry.id
			else
				local currentStillMoving = currentEntry and ((now - (currentEntry.lastMoveTime or 0)) <= 0.35)
				if not currentEntry then
					if bestOther then
						State.activeShipTurretId = bestOther.id
					elseif firstGroupEntry then
						State.activeShipTurretId = firstGroupEntry.id
					end
				elseif not currentStillMoving and bestOther and bestOtherScore > (currentEntry.moveScore * 1.4 + 0.012) then
					State.activeShipTurretId = bestOther.id
				end
			end

			if State.activeShipTurretId then
				activeShipTurret = State.shipTurretsById[State.activeShipTurretId]
			end
		end

		if not State.hasToolOverride then
			local liveLabel
			if isSubmarine and not shipIsAA then
				liveLabel = "Torpedo (Submarine)"
			elseif activeShipTurret then
				liveLabel = string.format("Turret #%d [%s] (%s)", activeShipTurret.id, activeShipTurret.isAA and "AA" or "MAIN", State.shipVehName or "Ship")
			else
				liveLabel = string.format("%s (%s)", shipIsAA and "Ship AA" or "Main Guns", State.shipVehName or "Ship")
			end
			if State.currentSeatName ~= liveLabel then
				State.currentSeatName = liveLabel
				State.hudDirty = true
			end
		end
	end

	local weapon = getWeapon()

	local originPos = nil
	if weapon.id == "RPG" and State.shooterHrp then
		local hp = safePartPos(State.shooterHrp)
		if hp then
			originPos = hp + Vector3.new(0, 1.5, 0)
		end
	elseif weapon.id == "Torpedo" and State.shooterVelPart then
		local vpPos = safePartPos(State.shooterVelPart)
		if vpPos then
			originPos = vpPos
		end
	elseif activeShipTurret and ((weapon.id == "AA" and activeShipTurret.isAA) or (weapon.id == "ShipTurret" and not activeShipTurret.isAA)) then
		local tp = safePartPos(activeShipTurret.origin)
		if tp then
			originPos = tp + Vector3.new(0, State.shooterYOffset, 0)
		end
	elseif weapon.id == "AA" and State.shooterAATurrets and #State.shooterAATurrets > 0 then
		local tp = safePartPos(State.shooterAATurrets[1])
		if tp then
			originPos = tp + Vector3.new(0, State.shooterYOffset, 0)
		end
	elseif weapon.id == "ShipTurret" and State.shooterTurrets and #State.shooterTurrets > 0 then
		local tp = safePartPos(State.shooterTurrets[1])
		if tp then
			originPos = tp + Vector3.new(0, State.shooterYOffset, 0)
		end
	end
	if not originPos then
		originPos = safePartPos(State.shooterPart)
		if originPos then
			originPos = originPos + Vector3.new(0, State.shooterYOffset, 0)
		else
			originPos = camPos
		end
	end
	local shooterVel = safePartVel(State.shooterVelPart) or Vector3.zero

	-- 2. Handle hotkeys & HUD mouse clicks (throttled to ~40 Hz, mouse1 only over HUD)
	if now - State.lastInputPoll >= CONFIG.InputPollInterval then
		State.lastInputPoll = now
		if isrbxactive() then
			if wasKeyJustPressed(CONFIG.Keys.StopScript) then
				stopScript()
				return
			end
			if wasKeyJustPressed(CONFIG.Keys.LockCursor) then
				State.pendingLockCursor = true
			end
			if wasKeyJustPressed(CONFIG.Keys.CycleTarget) then
				cycleSelectedTarget(originPos)
			end
			if wasKeyJustPressed(CONFIG.Keys.ClearTarget) then
				State.selectedAddr = nil
				State.hudDirty = true
				State.listDirty = true
			end
			local leftAir = wasKeyJustPressed(CONFIG.Keys.PlanePrevWeapon)
			local rightAir = wasKeyJustPressed(CONFIG.Keys.PlaneNextWeapon)
			if (leftAir or rightAir) and State.planeVehName ~= nil and not State.hasToolOverride then
				State.planeModeIdx = (State.planeModeIdx == 1) and 2 or 1
				if State.planeModeIdx == 2 then
					State.weaponIndex = (State.planeVehName == "Torpedo Bomber") and 6 or 4
				else
					State.weaponIndex = 3
				end
				State.hudDirty = true
			end
			if wasKeyJustPressed(CONFIG.Keys.ToggleHUD) then
				State.hudCollapsed = not State.hudCollapsed
				State.hudLayoutDirty = true
				State.hudDirty = true
				State.listDirty = true
			end

			if Mouse then
				local mx, my = Mouse.X, Mouse.Y
				local m1 = ismouse1pressed()
				if State.hudDragging then
					if m1 then
						local newX = math.max(4, math.min(vw - HUD.width - 4, math.floor(mx - State.hudDragOffX)))
						local newY = math.max(4, math.min(vh - HUD.h - 4, math.floor(my - State.hudDragOffY)))
						if newX ~= State.hudCustomX or newY ~= State.hudCustomY then
							State.hudCustomX = newX
							State.hudCustomY = newY
							State.hudLayoutDirty = true
						end
					else
						State.hudDragging = false
					end
					prevMouse1 = m1
				elseif pointInRect(mx, my, HUD.x, HUD.y, HUD.width, HUD.h) then
					if m1 and not prevMouse1 then
						local hb = HUD.hitboxes
						if hb and hb.header and pointInRect(mx, my, hb.header.x, hb.header.y, hb.header.w, hb.header.h) then
							State.hudDragging = true
							State.hudDragOffX = mx - HUD.x
							State.hudDragOffY = my - HUD.y
						else
							handleHUDClick(mx, my)
						end
					end
					prevMouse1 = m1
				else
					prevMouse1 = false
				end
			end
		else
			State.hudDragging = false
			prevMouse1 = false
		end
	end

	-- 3. Update static HUD geometry ONLY when viewport, collapse, or dropdown state changed
	if State.hudLayoutDirty or vw ~= State.lastViewportW or vh ~= State.lastViewportH
		or State.hudCollapsed ~= State.lastCollapsed
		or State.dropdownOpen ~= State.lastDropdownOpen
		or State.weaponDropdownOpen ~= State.lastWeaponDropdownOpen then
		State.hudLayoutDirty = false
		State.lastViewportW = vw
		State.lastViewportH = vh
		State.lastCollapsed = State.hudCollapsed
		State.lastDropdownOpen = State.dropdownOpen
		State.lastWeaponDropdownOpen = State.weaponDropdownOpen
		layoutHUDGeometry(vw, vh)
		State.hudDirty = true
		State.listDirty = true
	end

	-- 4. Resolve pending cursor lock (requires WorldToScreen inside RenderStepped)
	if State.pendingLockCursor then
		State.pendingLockCursor = false
		refreshFilteredTargets(originPos)
		lockTargetNearestToCursor(vw, vh)
	end

	-- 5. Per-frame kinematics ONLY for the locked target + ballistic solution
	local targetEntry = State.selectedAddr and State.targetMap[State.selectedAddr] or nil
	local tPos = nil
	local solution, errMsg = nil, nil

	if targetEntry and targetEntry.mainPart then
		-- Per-frame locked-target HP & hit-delta detection
		if targetEntry.hpObj then
			local ok, curHP = pcall(readVal, targetEntry.hpObj)
			if ok and type(curHP) == "number" then
				local prevHP = targetEntry.prevHP
				if prevHP and curHP < prevHP then
					local dmg = prevHP - curHP
					if (now - (targetEntry.lastHitTime or 0)) <= 1.5 then
						targetEntry.recentDmg = (targetEntry.recentDmg or 0) + dmg
					else
						targetEntry.recentDmg = dmg
					end
					if (now - (targetEntry.lastHitTime or 0)) <= 3.0 and (targetEntry.dpsStartTime or 0) > 0 then
						targetEntry.dpsTotalDmg = (targetEntry.dpsTotalDmg or 0) + dmg
					else
						targetEntry.dpsStartTime = now
						targetEntry.dpsTotalDmg = dmg
					end
					targetEntry.liveDps = targetEntry.dpsTotalDmg / math.max(now - targetEntry.dpsStartTime, 0.5)
					targetEntry.lastHitTime = now
					State.hudDirty = true
				elseif (targetEntry.lastHitTime or 0) > 0 and (now - targetEntry.lastHitTime) > 3.0 and (targetEntry.liveDps or 0) > 0 then
					targetEntry.liveDps = 0
					targetEntry.dpsTotalDmg = 0
					targetEntry.dpsStartTime = 0
					State.hudDirty = true
				end
				targetEntry.hp = curHP
				targetEntry.prevHP = curHP
				if not targetEntry.maxHP or curHP > targetEntry.maxHP then
					targetEntry.maxHP = curHP
				end
			end
		end

		tPos = safePartPos(targetEntry.mainPart)
		if tPos then
			local rawDt = now - targetEntry.lastTime
			local isFreshLock = (rawDt > 0.15)
			local dt = math.max(1 / 240, math.min(0.25, rawDt))
			local rawVel = (targetEntry.kind == "Base") and Vector3.zero or (safePartVel(targetEntry.mainPart) or Vector3.zero)
			if targetEntry.kind ~= "Base" and rawVel.Magnitude < 0.05 and not isFreshLock then
				local deltaVel = (tPos - targetEntry.lastPos) / dt
				if deltaVel.Magnitude > 0.25 and deltaVel.Magnitude < 2000 then
					rawVel = deltaVel
				end
			end
			if isFreshLock then
				-- First frame after locking a target: snap velocity & zero acceleration to avoid lead spikes
				targetEntry.velocity = rawVel
				targetEntry.smoothedVel = rawVel
				targetEntry.prevSmoothedVel = rawVel
				targetEntry.smoothedAccel = Vector3.zero
			else
				local alpha = 1 - math.exp(-CONFIG.VelocitySmoothRate * dt)
				local prevVel = targetEntry.smoothedVel
				targetEntry.velocity = rawVel
				targetEntry.smoothedVel = prevVel:Lerp(rawVel, alpha)
				-- Estimate clamped turning acceleration for moving planes
				if targetEntry.kind == "Plane" and targetEntry.smoothedVel.Magnitude > 20 then
					local rawAcc = (targetEntry.smoothedVel - prevVel) / dt
					local accMag = rawAcc.Magnitude
					if accMag > CONFIG.MaxTargetAccel then
						rawAcc = rawAcc * (CONFIG.MaxTargetAccel / accMag)
					end
					local accAlpha = 1 - math.exp(-CONFIG.AccelSmoothRate * dt)
					targetEntry.smoothedAccel = (targetEntry.smoothedAccel or Vector3.zero):Lerp(rawAcc, accAlpha)
				else
					targetEntry.smoothedAccel = Vector3.zero
				end
				targetEntry.prevSmoothedVel = prevVel
			end
			targetEntry.lastPos = tPos
			targetEntry.lastTime = now

			local dist = (tPos - originPos).Magnitude
			targetEntry.cachedDist = dist
			local g = CONFIG.Gravity * weapon.gravityScale
			-- Advance target position by one-way ping + server-spawn/interpolation delay
			local leadDelay = State.pingSec * CONFIG.PingCompScale + CONFIG.BaseLatencySec
			local predTargetPos = tPos + targetEntry.smoothedVel * leadDelay
			local targetAccel = (targetEntry.kind == "Plane") and targetEntry.smoothedAccel or nil

			if dist > weapon.maxRange then
				errMsg = "Out of weapon range"
			elseif weapon.isBomb then
				solution, errMsg = Trajectory.solveBombCCIP(originPos, shooterVel, predTargetPos, targetEntry.smoothedVel, g)
			elseif weapon.isTorpedo then
				solution, errMsg = Trajectory.solveTorpedoIntercept(originPos, predTargetPos, targetEntry.smoothedVel, weapon.speed, weapon.maxRange)
				-- Also project actual submarine/bomber bow torpedo track along MainBody LookVector
				if solution then
					local bowDir = safePartLookVec(State.shooterVelPart) or safePartLookVec(State.shooterPart)
					if bowDir then
						local hBow = Vector3.new(bowDir.X, 0, bowDir.Z)
						if hBow.Magnitude > 1e-4 then
							hBow = hBow.Unit
							local torpAtTof = solution.seaOrigin + hBow * (weapon.speed * solution.timeOfFlight)
							solution.actualTorpEnd = torpAtTof
							solution.torpMissDistance = (torpAtTof - solution.interceptPos).Magnitude
						end
					end
				end
			else
				-- Per-ship-class waterline-to-hull-center Y offset when targeting ships
				local yOff = (targetEntry.kind == "Ship") and (CONFIG.ShipAimYOffset[targetEntry.name] or 4) or 0
				local aimTargetPos = (yOff ~= 0) and (predTargetPos + Vector3.new(0, yOff, 0)) or predTargetPos
				solution, errMsg = Trajectory.solveBallisticIntercept(
					originPos, shooterVel, aimTargetPos, targetEntry.smoothedVel, weapon.speed, g, weapon.inheritVelocity, targetAccel
				)
				-- For fixed-forward plane cannons, compute actual bullet trajectory along MainBody LookVector
				if solution and weapon.isFixedForward then
					local noseDir = safePartLookVec(State.shooterVelPart) or safePartLookVec(State.shooterPart)
					if not noseDir then
						local ok, clv = pcall(readLookVec, cam)
						if ok and isValidVec3(clv) and clv.Magnitude > 1e-4 then
							noseDir = clv.Unit
						end
					end
					if noseDir then
						-- Auto-flip if a seat/part is mounted backwards relative to plane velocity
						if shooterVel.Magnitude > 30 and noseDir:Dot(shooterVel.Unit) < -0.5 then
							noseDir = -noseDir
						end
						local actualVel = noseDir * weapon.speed + (shooterVel * (weapon.inheritVelocity or 0))
						local bulletAtTof = Trajectory.samplePoint(originPos, actualVel, solution.gravity, solution.timeOfFlight)
						solution.actualBulletVel = actualVel
						solution.bulletAtTof = bulletAtTof
						solution.gunMissDistance = (bulletAtTof - solution.interceptPos).Magnitude
					end
				end
			end
		else
			State.selectedAddr = nil
			targetEntry = nil
			State.hudDirty = true
			State.listDirty = true
		end
	elseif weapon.isBomb then
		-- Dumb-fire CCIP prediction onto sea level without a locked target
		local g = CONFIG.Gravity * weapon.gravityScale
		solution, errMsg = Trajectory.solveBombCCIP(originPos, shooterVel, nil, nil, g)
	elseif weapon.isTorpedo then
		-- Dumb-fire torpedo bow track along submarine/plane MainBody LookVector without a locked target
		local bowDir = safePartLookVec(State.shooterVelPart) or safePartLookVec(State.shooterPart)
		if not bowDir then
			local ok, clv = pcall(readLookVec, cam)
			if ok and isValidVec3(clv) and clv.Magnitude > 1e-4 then
				bowDir = clv.Unit
			end
		end
		if bowDir then
			solution, errMsg = Trajectory.solveTorpedoDumb(originPos, bowDir, weapon.speed, weapon.maxRange)
		end
	elseif weapon.isFixedForward then
		-- Dumb-fire boresight trajectory along plane nose LookVector without a locked target
		local noseDir = safePartLookVec(State.shooterVelPart) or safePartLookVec(State.shooterPart)
		if not noseDir then
			local ok, clv = pcall(readLookVec, cam)
			if ok and isValidVec3(clv) and clv.Magnitude > 1e-4 then
				noseDir = clv.Unit
			end
		end
		if noseDir then
			if shooterVel.Magnitude > 30 and noseDir:Dot(shooterVel.Unit) < -0.5 then
				noseDir = -noseDir
			end
			local g = CONFIG.Gravity * weapon.gravityScale
			solution, errMsg = Trajectory.solveFixedBoresight(
				originPos, shooterVel, noseDir, weapon.speed, g, weapon.inheritVelocity, weapon.maxRange
			)
		end
	end

	-- 6. Render 3D->2D overlay for locked target or dumb-fire CCIP / boresight
	renderOverlay(now, vw, vh, camPos, originPos, targetEntry, tPos, solution, weapon)

	-- 7. Throttled (~5 Hz) or event-driven HUD telemetry refresh
	if State.hudDirty or (now - State.lastHudRefresh >= CONFIG.HudRefreshInterval) then
		State.hudDirty = false
		State.lastHudRefresh = now
		updateHUDTelemetry(now, originPos, weapon, targetEntry, tPos, solution, errMsg)
	end

	-- 8. Decoupled (~1.25 Hz) or event-driven HUD target list scan/sort/row refresh (only when dropdown open)
	if not State.hudCollapsed and State.dropdownOpen and (State.listDirty or (now - State.lastListRefresh >= CONFIG.ListRefreshInterval)) then
		State.listDirty = false
		State.lastListRefresh = now
		refreshFilteredTargets(originPos)
		updateHUDTargetList()
	end
end)

if type(notify) == "function" then
	notify("Trajectory HUD loaded. [T] Lock, [End] Stop.", "NavWarfare", 3)
end
