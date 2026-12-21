-- Connected Discord-GitHub
-- Discord : silme94 / Roblox : Silme94

-- WaveService

-- this is a module script used in a modular architecture
-- this script will handle everything related to the waves and the mobs
-- including mob's death, spawn, movement but it does not implement the internal behavior of mobs, collision groups or towers

local WaveService = {}

-- this type represent a static configuration of a wave
export type WaveDefinition = {
	name: string, -- id of the waves (used for display and special rules)
	mobs: {[string]: number}, -- dictionary of mobs asociated with their count
}

-- this type represents the runtime state of a wave
-- unlike WaveDefinition which is immuable, WaveState can changes while the wave is running
export type WaveState = {
	name: string, -- id of the current wave
	total: number, -- the total count of the mobs
	remaining: number, -- count of the remaining mobs (when a mob dies this value is decremented until it reaches 0)
}

-- dependencies are passed through dependency injection when Start() is called
export type Dependencies = {
	MobTemplates: Folder, -- provides the model assets cloned whenever a mob is spawned
	MobFolder: Folder, -- holds active mob instances and is used to determine when a wave is fully cleared
	Waypoints: Folder, -- provides the ordered path that spawned mobs must follow
	UpdateHealthbar: RemoteEvent, -- synchronizes the boss health with the health bar displayed on clients
	UpdateStatus: RemoteEvent, -- sends wave progression and completion messages to every client
	HideHealthbar: RemoteEvent, -- removes the boss health bar from client interfaces when the boss is defeated
	-- collision handling is delegated to an external service to keep physics rules centralized
	CollisionService: any,
}

-- constants to keep everything easy to update
local FIRST_WAVE_DELAY = 10
local MOB_SPAWN_INTERVAL = 1
local WAVE_BREAK_DURATION = 2
local DEATH_CLEANUP_DELAY = 1.35
local MOVE_RETRY_LIMIT = 3
local MOVE_WAIT_INTERVAL = 0.05
local MOVE_TIMEOUT = 8.5

-- waves are declared here as pure data
-- each entry pairs a wave name with a mob dictionary
local Waves: {WaveDefinition} = {
	{
		name = "1", -- first wave
		mobs = {
			["Zombie"] = 10, -- for example here 10 zombies will spawn on the wave 1
		},
	},
	{
		name = "2",
		mobs = {
			["Zombie"] = 2,
			["Baby Zombie"] = 2,
			["Skeleton"] = 2,
			["Chicken"] = 2,
		},
	},
	{
		name = "3",
		mobs = {
			["Zombie"] = 5,
			["Wither Skeleton"] = 2,
			["Baby Zombie"] = 10,
		},
	},
	{
		name = "4",
		mobs = {
			["Zombie"] = 14,
			["Chicken"] = 7,
			["Wither Skeleton"] = 5,
		},
	},
	{
		name = "5",
		mobs = {
			["Zombie"] = 20,
			["Baby Zombie"] = 10,
			["Skeleton"] = 10,
			["Chicken"] = 10,
			["Wither Skeleton"] = 10,
			["Boss"] = 1,
		},
	},
}


-- the name used in wave configuration (for example : "Chicken") does not
-- always match the actual Model name stored under ReplicatedStorage.Mob
-- (for example : "ChickenJockey"). This table performs the lookup so the rest of the
-- code can keep using friendly names while still finding the correct template at runtime
local MobTemplateNames: {[string]: string} = {
	["Zombie"] = "Zombie",
	["Baby Zombie"] = "BabyZombie",
	["Skeleton"] = "Skeleton",
	["Wither Skeleton"] = "Wither Skeleton",
	["Chicken"] = "ChickenJockey", 
	["Boss"] = "Boss",
}

-- converts the per mob counts defined in a wave into a single total.
-- this value is used to initialize WaveState.total
local function getMobCount(mobCounts: {[string]: number}): number
	local total = 0
	
	for _, count in pairs(mobCounts) do
		total += count
	end

	return total
end

-- counts living humanoids inside the active mob container
-- dead models are intentionally kept in MobFolder during their death animation
local function getAliveMobCount(mobFolder: Folder): number
	local total = 0

	-- for each mob...
	for _, mob in ipairs(mobFolder:GetChildren()) do
		-- if the mob has a humanoid and the humanoid health is greater than 0
		local humanoid = mob:FindFirstChildOfClass("Humanoid")
		if humanoid and humanoid.Health > 0 then
			total += 1 -- increment the total
		end
	end

	return total
end

-- build an ordered waypoint sequence that every spawned mob can use to follow the same route
local function getSortedWaypoints(waypointFolder: Folder): {BasePart}
	local waypoints = {}
	
	-- for each waypoint...
	for _, waypoint in ipairs(waypointFolder:GetChildren()) do
		-- if the waypoint is a base part
		if waypoint:IsA("BasePart") then
			table.insert(waypoints, waypoint) -- add it to the list of waypoints
		end
	end
	
	-- sorting is required because the default ordering of GetChildren() is not guaranteed
	table.sort(waypoints, function(left, right)
		local leftIndex = tonumber(left.Name) or math.huge -- we add math.huge to avoid nil values
		local rightIndex = tonumber(right.Name) or math.huge

		if leftIndex == rightIndex then
			return left.Name < right.Name
		end

		return leftIndex < rightIndex -- ascending order
	end)

	return waypoints
end

-- a function to shuffle a table to randomize the spawning order of the mobs
local function shuffle(items: {string})
	for index = #items, 2, -1 do
		local swapIndex = math.random(index) -- restrict the random selection to the remaining unprocessed portion of the array
		items[index], items[swapIndex] = items[swapIndex], items[index] -- swap the items
	end
end

-- Expands the mob count configuration into an individual entry for each mob. This gives the spawning loop a sequential 
-- list to iterate through while keeping the wave configuration independent from the actual spawning implementation
local function createSpawnList(mobCounts: {[string]: number}, shouldShuffle: boolean): {string}
	local spawnList = {} -- stores one entry per mob instance rather than one entry per mob type

	-- for each mob in mobCounts...
	for mobName, count in pairs(mobCounts) do
		-- for each count of the mob...
		for _ = 1, count do
			-- add the mob to the spawn list
			table.insert(spawnList, mobName)
		end
	end

	-- randomize the expanded list when requested, allowing different mob types
	-- to spawn in varying orders without modifying the original wave configuration
	if shouldShuffle then
		shuffle(spawnList)
	end

	return spawnList
end

-- startup validation on wave definitions, waypoint configuration, and required mob assets
-- failing from the begining prevents invalid data from reaching the spawning and movement systems
local function validateWaves(services: Dependencies)
	assert(#Waves > 0, "At least one wave must be configured") 
	assert(#getSortedWaypoints(services.Waypoints) > 0, "No valid waypoints were found")

	for _, wave in ipairs(Waves) do
		assert(type(wave.name) == "string" and wave.name ~= "", "Every wave needs a name")
		
		for mobName, count in pairs(wave.mobs) do
			assert(type(count) == "number" and count >= 0 and count % 1 == 0, "Wave counts must be non-negative integers")
			
			local templateName = MobTemplateNames[mobName]
			assert(templateName ~= nil, "Unknown mob type in wave configuration: " .. mobName)
			
			local template = services.MobTemplates:FindFirstChild(templateName)
			assert(template and template:IsA("Model"), "Missing mob template: " .. templateName)
			assert(template:FindFirstChildOfClass("Humanoid") ~= nil, "Mob template has no Humanoid: " .. templateName)
		end
	end
end

-- synchronizes the server wave progression state with every connected client
-- clients only receive the information needed to display the corresponding text status
local function updateWaveStatus(services: Dependencies, state: WaveState)
	-- clamp the displayed value to prevent invalid counts from reaching the client ui
	local remaining = math.clamp(state.remaining, 0, state.total)
	-- send to the clients the wave status to update the ui
	services.UpdateStatus:FireAllClients(
		"Wave " .. state.name .. " : " .. tostring(remaining) .. "/" .. tostring(state.total)
	)
end

-- handles one waypoint movement using Humanoid:MoveTo() and MoveToFinished.
-- each attempt has a limited duration and can be retried if the jumanoid fails
-- to reach its destination, preventing ordinary mobs from blocking wave progression
local function waitForMoveTo(mob: Model, humanoid: Humanoid, target: Vector3): boolean
	-- we allow MOVE_RETRY_LIMIT (in this case 3) if the mob hasn't completed its movement
	for _ = 1, MOVE_RETRY_LIMIT do
		if humanoid.Health <= 0 or not mob.Parent then
			return false
		end
		
		local completed = false
		local reached = false
		
		local connection = humanoid.MoveToFinished:Connect(function(didReach: boolean)
			completed = true
			reached = didReach
			
			-- MoveToFinished is connected before moveto is invoked so the event
			-- cannot fire between the call and the connection
		end)
		
		-- start moving
		humanoid:MoveTo(target)
		
		-- use a deadline to guarantee that this attempt terminates even if MoveToFinished never fires
		local deadline = os.clock() + MOVE_TIMEOUT
		
		while humanoid.Health > 0 and mob.Parent and not completed and os.clock() < deadline do
			task.wait(MOVE_WAIT_INTERVAL)
		end
		
		--disconnect the listener after every attempt to prevent unused event connections
		-- from accumulating when movement fails and another attempt is started
		connection:Disconnect()
		
		if completed and reached then
			return true
		end
	end

	return false
end


-- controls a mob complete navigation lifecycle by processing waypoints sequentially
-- each movement is delegated to waitForMoveTo(), while this function handles
-- each mob specific rules, failed navigation..
local function moveMob(mob: Model, humanoid: Humanoid, waypoints: {BasePart}, services: Dependencies, state: WaveState)
	-- for each waypoint in the waypoints list...
	for _, waypoint in ipairs(waypoints) do
		-- stop navigation as soon as the mob is no longer alive or has been removed
		if humanoid.Health <= 0 or not mob.Parent then
			return
		end
		
		-- a slow boss can need more than the normal retry for a long waypoint.
		-- so we continue trying while it is alive instead of counting it
		local reached = waitForMoveTo(mob, humanoid, waypoint.Position)
		if mob:GetAttribute("MobType") == "Boss" then 
			while not reached and mob.Parent and humanoid.Health > 0 do
				task.wait(0.5)
				if mob.Parent and humanoid.Health > 0 then 
					reached = waitForMoveTo(mob, humanoid, waypoint.Position)
				end
			end
			if not reached then return end
			
		elseif not reached then
			if humanoid.Health > 0 and mob.Parent then 
				-- regular mobs are removed after exhausting their movement retries
				warn("Mob could not reach waypoint " .. waypoint.Name .. ": " .. mob.Name)
				state.remaining = math.max(state.remaining - 1, 0)
				updateWaveStatus(services, state)
				mob:Destroy()
			end
			return
		end

		task.wait(MOVE_WAIT_INTERVAL) -- wait
	end
	
	-- handle the final waypoint separately because reaching the end of the path
	-- has different consequences depending on whether the mob is a boss or a regular mob.
	if mob.Parent and humanoid.Health > 0 then
		if mob:GetAttribute("MobType") == "Boss" then
			-- keep the boss alive and inside MobFolder at the end of its route.
			return
		end

		-- a regular mob that reaches the final waypoint has completed its route,
		-- so it must be removed from the remaining count before its instance is destroyed.
		state.remaining = math.max(state.remaining - 1, 0) 
		updateWaveStatus(services, state) 
		mob:Destroy()
	end
end

-- connects the boss humanoid's health state to the shared client side health bar
local function connectBossHealth(services: Dependencies, mob: Model, humanoid: Humanoid)
	local function sendHealth()
		if mob.Parent then
			-- send both current and maximum health so clients can calculate the health bar fill ratio
			services.UpdateHealthbar:FireAllClients(humanoid.Health, humanoid.MaxHealth) 
		end
	end
	
	-- sendHealth is called once immediately so the ui shows the correct hp the moment the bar appears
	sendHealth()
	
	humanoid.HealthChanged:Connect(sendHealth)
end


-- handle the transition from an active mob to a defeated mob
local function connectMobDeath(
	services: Dependencies,
	mob: Model,
	humanoid: Humanoid,
	state: WaveState,
	isBoss: boolean
)
	-- this ensures that one mob can only decrement WaveState.remaining once
	local deathHandled = false
	
	-- connect the death event
	humanoid.Died:Connect(function()
			
		if deathHandled or humanoid.Health > 0 then
			return
		end
		
		deathHandled = true 
		-- expose the mob's death through an attribute so other systems
		-- that inspect this instance such as towers can recognize that it is no longer active
		mob:SetAttribute("IsDying", true)

		-- update wave progression immediately when the mob dies

		state.remaining = math.max(state.remaining - 1, 0) 
		updateWaveStatus(services, state)
		
		-- model cleanup is intentionally delayed (to play the death animation) and must not affect the logical mob count
		task.delay(DEATH_CLEANUP_DELAY, function()
			if mob.Parent then
				mob:Destroy()
			end

			if isBoss then
				services.HideHealthbar:FireAllClients() -- remove the shared boss health bar once the boss death animation has finished
			end
		end)
	end)
end

-- creates and initializes a mob from its configured type
-- yhe template is cloned, its humanoid and gameplay attributes are configured,
-- and its lifecycle handlers are connected before it becomes part of the active mob container.
local function spawnMob(
	mobName: string,
	services: Dependencies,
	waypoints: {BasePart},
	state: WaveState
): Model?
	 -- translate the logical wave configuration name into the actual asset name
	local templateName = MobTemplateNames[mobName]
	local template = services.MobTemplates:FindFirstChild(templateName) 
	
	-- validation normally catches missing templates during startup
	-- keep this runtimeas a safeguard for assets being removed or modified afterward
	if not template or not template:IsA("Model") then
		warn("Mob template not found: " .. templateName)
		return nil
	end
	
	-- create an independent instance so each spawned mob can maintain its own
	local mob = template:Clone() 
	local humanoid = mob:FindFirstChildOfClass("Humanoid") 

	if not humanoid then -- a valid Humanoid is required by the movement, health, and death systems
		warn("Mob template has no Humanoid: " .. templateName)
		mob:Destroy()
		return nil
	end

	humanoid.BreakJointsOnDeath = false -- preserve the character rig after death so its death animation can play before DEATH_CLEANUP_DELAY removes the model
	mob:SetAttribute("IsDying", false)
	mob:SetAttribute("MobType", mobName)

	-- use the first route waypoint as the spawn position so the mob starts
	-- at the entrance of the path rather than at its original template position
	local firstWaypoint = waypoints[1] 
	if firstWaypoint then 
		mob:PivotTo(firstWaypoint.CFrame)
	end

	-- delegate collision group assignment to CollisionService so all spawned mobs
	-- follow the  physics interaction rules (avoid collision between mobs)
	services.CollisionService.Assign(mob, "Mob")
	local isBoss = mobName == "Boss" 

	-- register the death handler before parenting the mob, ensuring its lifecycle is already monitored
	connectMobDeath(services, mob, humanoid, state, isBoss)

	mob.Parent = services.MobFolder -- expose the fully initialized instance to the other gameplay systems

	-- only the boss needs this additional health synchronization with client  ui
	if isBoss then 
		connectBossHealth(services, mob, humanoid) -
	end
	
	-- we use task.spawn so the function return immediately and multiple mobs can move concurrently without blocking the spawn loop
	task.spawn(moveMob, mob, humanoid, waypoints, services, state) 

	return mob
end

-- waits until the current wave has completely cleared the active mob container
-- both living mobs and temporarily retained dead models must be accounted for before the next wave can begin.
local function waitForWaveToFinish(services: Dependencies)
	repeat 
		task.wait(0.1) -- periodically check the container instead of continuously polling every frame.
	until getAliveMobCount(services.MobFolder) == 0 -- stop until there is no mob alive
		and #services.MobFolder:GetChildren() == 0 
	-- getAliveMobCount() alone is not sufficient because dead models remain parented
	-- during their death animation. Wait for the container itself to become empty
	-- before allowing the next wave to start
end

-- run the complete lifecycle of one wave
-- initialize its shared runtime state, spawn its configured mobs,
-- wait for their removal, then announce completion before the next wave
local function runWave(
	wave: WaveDefinition,
	services: Dependencies,
	waypoints: {BasePart}
)
	local total = getMobCount(wave.mobs) -- calculate the initial mob count so the wave counter has a fixed reference
	-- this state is shared with every spawned mob movement and death handlers
	
	local state: WaveState = { 
		name = wave.name, 
		total = total, 
		remaining = total, 
	}

	updateWaveStatus(services, state)

	-- disable the additional shuffle for wave 5, which contains the boss
	local spawnList = createSpawnList(wave.mobs, wave.name ~= "5") 

	-- each entry represents one individual mob instance, while spawnMob()
	-- handles its initialization and starts its navigation independently
	for _, mobName in ipairs(spawnList) do 
		spawnMob(mobName, services, waypoints, state) 
		task.wait(MOB_SPAWN_INTERVAL) -- we wait WAVE_BREAK_DURATION seconds before starting the next wave instead of releasing the entire wave into the game at once
	end

	waitForWaveToFinish(services) 
	services.UpdateStatus:FireAllClients("Wave " .. wave.name .. " cleared")-- notify clients only after every mob has been removed from the active container
	task.wait(WAVE_BREAK_DURATION) -- provide an intermission between waves before runWaves() starts the next one
	
end

-- controls the progression by preparing the waypoint route and executing each configured wave sequentially
local function runWaves(services: Dependencies)
	task.wait(FIRST_WAVE_DELAY) -- allow the rest of the game to finish its initialization before the first wave begins

	-- resolve the route once and reuse the same ordered waypoint sequence for every mob spawned throughout the match
	local waypoints = getSortedWaypoints(services.Waypoints) 
	if #waypoints == 0 then 
		warn("Wave service stopped because no waypoints are available")
		return
	end
	
	-- runWave(Waves[5], services, waypoints) -- debug purpose 
	
	-- each call completes the current wave and its intermission before the loop advances to the next configured wave
	for _, wave in ipairs(Waves) do
		runWave(wave, services, waypoints) 
	end
end

-- the only public function of the module
-- function called by ServerScriptService.Init with injected dependencies
function WaveService.Start(services: Dependencies)
	-- validate dependencies and wave configuration so startup errors are reported before the execution of the game
	validateWaves(services)
	task.spawn(runWaves, services) 
	-- then we run the waves on a separate thread so the function return immediatly and dont block the caller's initialization 
	-- this allows the initialization script to continue setting up other game systems without waiting for the entire wave sequence to finish
end

return WaveService
