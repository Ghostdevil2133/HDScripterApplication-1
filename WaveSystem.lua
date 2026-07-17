-- Discord: ilovenoodles_yes --> Roblox: zyphironz
-- This should be a script in game.ServerScriptService and should be named "WaveSystem" if you guys are trying to edit or debug the code!

-- ============================================================
-- SERVICES
-- Cached once at the top since they are used repeatedly and
-- indexing game:GetService() every call is unnecessary overhead.
-- ============================================================
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local CollectionService = game:GetService("CollectionService")
local RunService = game:GetService("RunService")
local Players = game:GetService("Players")
local DataStoreService = game:GetService("DataStoreService")

local Workspace = workspace

-- ============================================================
-- MAP REFERENCES
-- These are placed by hand in Studio, so WaitForChild is used
-- defensively in case replication order ever changes.
-- ============================================================
local SpawnPad = Workspace:WaitForChild("SpawnPad")
local WaveSpawnPoint = Workspace:WaitForChild("WaveSpawnPoint")
local DeleteNPCPart = Workspace:WaitForChild("DeleteNPCPart")
local WaypointsFolder = Workspace:WaitForChild("Waypoints")
local EnemyTemplate = ReplicatedStorage:WaitForChild("EnemyDummy")

-- ============================================================
-- REMOTE EVENT
-- Client fires this when a speed-tier button is pressed. The
-- server is the sole authority on whether the purchase succeeds,
-- so no coin math ever happens on the client.
-- ============================================================
local purchaseSpeedEvent = Instance.new("RemoteEvent")
purchaseSpeedEvent.Name = "PurchaseSpeedTier"
purchaseSpeedEvent.Parent = ReplicatedStorage

-- Fired back at the requesting client with a short reason string
-- whenever a purchase attempt is rejected, so the UI can surface
-- why (e.g. "Not enough coins") without the client ever needing
-- to duplicate the server's own validation logic.
local purchaseFailedEvent = Instance.new("RemoteEvent")
purchaseFailedEvent.Name = "PurchaseFailed"
purchaseFailedEvent.Parent = ReplicatedStorage

-- ============================================================
-- TUNABLE CONSTANTS
-- Pulled out of the logic so balance changes never require
-- touching the actual algorithms below.
-- ============================================================
local ENEMY_TAG = "WaveEnemy"
local BASE_WALK_SPEED = 12
local GROUND_RAY_LENGTH = 6
local ARRIVE_THRESHOLD = 2
local BASE_ENEMY_COUNT = 3
local ENEMIES_PER_WAVE_INCREASE = 2
local BASE_SPAWN_STAGGER = 0.4
local WAVE_COOLDOWN = 3
local COINS_PER_ENEMY = 20

-- Multiplicative speed tiers: owning several stacks them together,
-- e.g. owning 2x and 4x yields 2 * 4 = 8x total.
local SPEED_TIERS = {
	[2] = { Cost = 100, Multiplier = 2 },
	[4] = { Cost = 200, Multiplier = 4 },
	[8] = { Cost = 400, Multiplier = 8 },
}

local speedDataStore = DataStoreService:GetDataStore("WaveGame_PlayerSpeedTiers")

-- Tracks which tiers each player currently owns, keyed by UserId.
-- Example entry: purchasedTiers[12345] = { [2] = true, [8] = true }
local purchasedTiers = {}

-- ============================================================
-- RAYCAST FILTER
-- Include-mode filter restricted to the walkable ground parts so
-- ground alignment never picks up walls, the enemy itself, or
-- other clutter in the raycast hit.
-- ============================================================
local groundRaycastParams = RaycastParams.new()
groundRaycastParams.FilterType = Enum.RaycastFilterType.Include
groundRaycastParams.FilterDescendantsInstances = { Workspace.Map.Ground }

-- ============================================================
-- WAYPOINT ORDERING
-- Waypoint parts are named "1", "2", "3" in Studio rather than
-- relying on GetChildren() order, since Roblox does not guarantee
-- children are returned in placement order.
-- ============================================================
-- DeleteNPCPart is appended as the final entry so it becomes part
-- of the walked path rather than a passive proximity check, which
-- guarantees every enemy actually reaches it and triggers cleanup.
local sortedWaypoints = {}
do
	local numbered = {}
	for _, part in ipairs(WaypointsFolder:GetChildren()) do
		if part:IsA("BasePart") then
			local order = tonumber(part.Name)
			if order then
				numbered[order] = part
			end
		end
	end
	local maxOrder = 0
	for order in pairs(numbered) do
		maxOrder = math.max(maxOrder, order)
	end
	for i = 1, maxOrder do
		if numbered[i] then
			table.insert(sortedWaypoints, numbered[i])
		end
	end
	table.insert(sortedWaypoints, DeleteNPCPart)
end

-- ============================================================
-- SPEED HELPERS
-- Combines every tier a player owns into one multiplier that
-- scales both walk speed and spawn stagger for that player's wave.
-- ============================================================
local function getPlayerSpeedMultiplier(userId)
	local owned = purchasedTiers[userId]
	if not owned then
		return 1
	end

	local multiplier = 1
	for tierKey, isOwned in pairs(owned) do
		local tier = SPEED_TIERS[tierKey]
		if isOwned and tier then
			multiplier *= tier.Multiplier
		end
	end
	return multiplier
end

-- ============================================================
-- ENEMY CLASS
-- One instance per spawned NPC. Uses metatables for OOP so every
-- enemy carries its own waypoint progress and can be updated in
-- a single batched Heartbeat loop instead of one connection per
-- enemy, which would not scale well with larger waves.
-- ============================================================
local Enemy = {}
Enemy.__index = Enemy

function Enemy.new(spawnCFrame, rewardOwnerId)
	local model = EnemyTemplate:Clone()

	-- The template's PrimaryPart defaults to Head in this rig, but
	-- CFrame pivoting should be anchored to HumanoidRootPart so the
	-- humanoid's own animation and physics stay centered correctly.
	model.PrimaryPart = model:WaitForChild("HumanoidRootPart")
	model:SetPrimaryPartCFrame(spawnCFrame)
	model.Parent = Workspace

	-- CFrame-driven movement conflicts with Roblox's physics engine
	-- if the model can still collide with world geometry, since the
	-- engine will push back against a manually set CFrame every
	-- frame. Disabling collision here keeps movement fully under
	-- this script's control.
	for _, part in ipairs(model:GetDescendants()) do
		if part:IsA("BasePart") then
			part.CanCollide = false
		end
	end

	-- Tagging lets other systems (or debug tooling) query all live
	-- enemies via CollectionService without holding a manual list.
	CollectionService:AddTag(model, ENEMY_TAG)

	local self = setmetatable({}, Enemy)
	self.Model = model
	self.Humanoid = model:WaitForChild("Humanoid")
	self.RootPart = model.PrimaryPart
	self.WaypointIndex = 1
	self.Alive = true
	self.RewardOwnerId = rewardOwnerId

	-- The default Humanoid state machine can switch into states like
	-- Climbing near certain geometry, which overrides any manually
	-- set CFrame. Disabling the states this NPC never needs keeps
	-- movement fully driven by Step() instead of fighting the engine.
	self.Humanoid:SetStateEnabled(Enum.HumanoidStateType.Climbing, false)
	self.Humanoid:SetStateEnabled(Enum.HumanoidStateType.Ragdoll, false)
	self.Humanoid:SetStateEnabled(Enum.HumanoidStateType.GettingUp, false)
	self.Humanoid:SetStateEnabled(Enum.HumanoidStateType.Jumping, false)
	self.Humanoid:SetStateEnabled(Enum.HumanoidStateType.Freefall, false)

	self.Humanoid.Died:Connect(function()
		self:Destroy()
	end)

	return self
end

function Enemy:GetCurrentTarget()
	return sortedWaypoints[self.WaypointIndex]
end

-- Snap-faces the enemy toward a target position on the horizontal
-- plane only, so a target above or below never tilts the model.
function Enemy:SnapFaceTarget(targetPosition)
	local origin = self.RootPart.Position
	local flatDirection = Vector3.new(targetPosition.X - origin.X, 0, targetPosition.Z - origin.Z)

	if flatDirection.Magnitude > 0.01 then
		local lookCFrame = CFrame.lookAt(origin, origin + flatDirection)
		self.RootPart.CFrame = CFrame.new(origin) * (lookCFrame - lookCFrame.Position)
	end
end

-- Casts a short ray straight down from just above the desired
-- position to find the walking surface height, so enemies follow
-- the uneven multi-part Ground layout instead of floating or sinking.
function Enemy:GroundAlign(desiredPosition)
	local rayOrigin = desiredPosition + Vector3.new(0, GROUND_RAY_LENGTH / 2, 0)
	local rayDirection = Vector3.new(0, -GROUND_RAY_LENGTH, 0)
	local result = Workspace:Raycast(rayOrigin, rayDirection, groundRaycastParams)

	if result then
		return Vector3.new(desiredPosition.X, result.Position.Y + 3, desiredPosition.Z)
	end

	return desiredPosition
end

-- Advances this enemy by one frame: check arrival, snap-face the
-- current target, then step toward it using ground-aligned CFrame
-- math scaled by the owning player's purchased speed multiplier.
function Enemy:Step(deltaTime, walkSpeed)
	if not self.Alive then
		return
	end

	local target = self:GetCurrentTarget()
	if not target then
		self:Destroy()
		return
	end

	local currentPosition = self.RootPart.Position
	local targetPosition = target.Position
	local flatDistance = (Vector3.new(targetPosition.X, 0, targetPosition.Z)
		- Vector3.new(currentPosition.X, 0, currentPosition.Z)).Magnitude

	if flatDistance <= ARRIVE_THRESHOLD then
		local isFinalWaypoint = self.WaypointIndex == #sortedWaypoints
		if isFinalWaypoint then
			self:AwardCoins()
			self:Destroy()
			return
		end

		self.WaypointIndex += 1
		local nextTarget = self:GetCurrentTarget()
		if nextTarget then
			self:SnapFaceTarget(nextTarget.Position)
		end
		return
	end

	self:SnapFaceTarget(targetPosition)

	local flatMoveDirection = Vector3.new(targetPosition.X - currentPosition.X, 0, targetPosition.Z - currentPosition.Z).Unit
	local step = flatMoveDirection * walkSpeed * deltaTime
	local desiredPosition = currentPosition + step
	local alignedPosition = self:GroundAlign(desiredPosition)

	self.RootPart.CFrame = CFrame.new(alignedPosition) * (self.RootPart.CFrame - self.RootPart.CFrame.Position)
end

-- Pays out coins to whichever player triggered the wave this enemy
-- belongs to, provided that player is still in the game.
function Enemy:AwardCoins()
	local player = Players:GetPlayerByUserId(self.RewardOwnerId)
	if not player then
		return
	end

	local leaderstats = player:FindFirstChild("leaderstats")
	local coins = leaderstats and leaderstats:FindFirstChild("Coins")
	if coins then
		coins.Value += COINS_PER_ENEMY
	end
end

function Enemy:Destroy()
	if not self.Alive then
		return
	end
	self.Alive = false
	CollectionService:RemoveTag(self.Model, ENEMY_TAG)
	self.Model:Destroy()
end

-- ============================================================
-- WAVE CONTROLLER CLASS
-- Owns the list of currently active enemies and drives them all
-- from a single Heartbeat connection, and tracks the wave number
-- for the attribute-driven UI counter.
-- ============================================================
local WaveController = {}
WaveController.__index = WaveController

function WaveController.new()
	local self = setmetatable({}, WaveController)
	self.CurrentWave = 0
	self.ActiveEnemies = {}
	self.WaveInProgress = false
	Workspace:SetAttribute("CurrentWave", 0)
	return self
end

function WaveController:SpawnEnemy(ownerId)
	-- A small random offset keeps enemies from spawning perfectly
	-- stacked on top of each other at wave start.
	local offset = Vector3.new(math.random(-3, 3), 0, math.random(-3, 3))
	local spawnCFrame = CFrame.new(WaveSpawnPoint.Position + offset)
	local enemy = Enemy.new(spawnCFrame, ownerId)
	table.insert(self.ActiveEnemies, enemy)
	return enemy
end

-- Spawns a scaling wave of enemies for the triggering player. Both
-- the walk speed and the delay between individual spawns scale down
-- with that player's purchased speed multiplier, so higher tiers
-- visibly speed up the whole wave, not just movement.
function WaveController:StartNextWave(triggeringPlayer)
	if self.WaveInProgress then
		return
	end
	self.WaveInProgress = true
	self.CurrentWave += 1
	Workspace:SetAttribute("CurrentWave", self.CurrentWave)

	local enemyCount = BASE_ENEMY_COUNT + (self.CurrentWave - 1) * ENEMIES_PER_WAVE_INCREASE
	local speedMultiplier = getPlayerSpeedMultiplier(triggeringPlayer.UserId)
	local stagger = BASE_SPAWN_STAGGER / speedMultiplier

	task.spawn(function()
		for _ = 1, enemyCount do
			self:SpawnEnemy(triggeringPlayer.UserId)
			task.wait(stagger)
		end
		task.wait(WAVE_COOLDOWN)
		self.WaveInProgress = false
	end)
end

-- Batched update for every active enemy. Iterating backward allows
-- safe removal of dead enemies mid-loop without skipping entries.
function WaveController:Update(deltaTime)
	for index = #self.ActiveEnemies, 1, -1 do
		local enemy = self.ActiveEnemies[index]
		if enemy.Alive then
			local ownerMultiplier = getPlayerSpeedMultiplier(enemy.RewardOwnerId)
			enemy:Step(deltaTime, BASE_WALK_SPEED * ownerMultiplier)
		else
			table.remove(self.ActiveEnemies, index)
		end
	end
end

local waveController = WaveController.new()

RunService.Heartbeat:Connect(function(deltaTime)
	waveController:Update(deltaTime)
end)

-- ============================================================
-- SPAWN TRIGGER
-- Touching the pad starts a wave owned by whichever player
-- touched it, with a short debounce to prevent double-triggering
-- from a single touch.
-- ============================================================
local debounce = false
SpawnPad.Touched:Connect(function(hit)
	local character = hit:FindFirstAncestorOfClass("Model")
	if not character or debounce then
		return
	end

	local player = Players:GetPlayerFromCharacter(character)
	if not player then
		return
	end

	debounce = true
	waveController:StartNextWave(player)
	task.wait(1)
	debounce = false
end)

-- ============================================================
-- LEADERSTATS + PERSISTENCE
-- Coins live under leaderstats so they show on the standard Roblox
-- leaderboard. Speed tier ownership is loaded from and saved back
-- to a DataStore so purchases persist across sessions.
-- ============================================================
Players.PlayerAdded:Connect(function(player)
	local leaderstats = Instance.new("Folder")
	leaderstats.Name = "leaderstats"
	leaderstats.Parent = player

	local coins = Instance.new("IntValue")
	coins.Name = "Coins"
	coins.Value = 0
	coins.Parent = leaderstats

	local success, savedTiers = pcall(function()
		return speedDataStore:GetAsync(tostring(player.UserId))
	end)

	purchasedTiers[player.UserId] = (success and savedTiers) or {}
end)

Players.PlayerRemoving:Connect(function(player)
	local owned = purchasedTiers[player.UserId]
	if owned then
		pcall(function()
			speedDataStore:SetAsync(tostring(player.UserId), owned)
		end)
	end
	purchasedTiers[player.UserId] = nil
end)

-- ============================================================
-- SPEED TIER PURCHASES
-- The server validates the tier exists, that the player can afford
-- it, and that they do not already own it before deducting coins.
-- All purchase logic stays server-side so a modified client can
-- never grant itself free speed or coins.
-- ============================================================
purchaseSpeedEvent.OnServerEvent:Connect(function(player, tierKey)
	local tier = SPEED_TIERS[tierKey]
	if not tier then
		return
	end

	local owned = purchasedTiers[player.UserId]
	if not owned then
		return
	end

	if owned[tierKey] then
		purchaseFailedEvent:FireClient(player, "Already owned")
		return
	end

	local leaderstats = player:FindFirstChild("leaderstats")
	local coins = leaderstats and leaderstats:FindFirstChild("Coins")
	if not coins or coins.Value < tier.Cost then
		purchaseFailedEvent:FireClient(player, "Not enough coins")
		return
	end

	coins.Value -= tier.Cost
	owned[tierKey] = true
end)
