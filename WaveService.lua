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
	MobTemplates: Folder, -- folder containing the mob templates
	MobFolder: Folder, -- folder containing the mobs
	Waypoints: Folder, -- folder containing the waypoints
	UpdateHealthbar: RemoteEvent, -- remote event to update the healthbar (for the boss)
	UpdateStatus: RemoteEvent, -- remote event to update the status (the text above)
	HideHealthbar: RemoteEvent, -- remote event to hide the healthbar (for the boss)
	-- CollisionService is typed as any because it is an external service whose api is not defined inside this module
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

-- a function to get the total mobs count of a wave
-- used to initialize WaveState.total
local function getMobCount(mobCounts: {[string]: number}): number
	local total = 0
	
	-- for each mob...
	for _, count in pairs(mobCounts) do
		total += count -- add the count to the total
	end

	return total
end

-- a function to get the count of alive mobs in a folder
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

-- return the waypoints in the correct order along the path
local function getSortedWaypoints(waypointFolder: Folder): {BasePart}
	local waypoints = {}
	
	-- for each waypoint...
	for _, waypoint in ipairs(waypointFolder:GetChildren()) do
		-- if the waypoint is a base part
		if waypoint:IsA("BasePart") then
			table.insert(waypoints, waypoint) -- add it to the list of waypoints
		end
	end
	
	-- sort the waypoints by their name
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

-- a function to shuffle a table
local function shuffle(items: {string})
	-- for each item in the table... we start from the last item and go to the first one
	for index = #items, 2, -1 do
		local swapIndex = math.random(index) -- pick a random index
		items[index], items[swapIndex] = items[swapIndex], items[index] -- swap the items
	end
end

-- a function to create a list of mobs to spawn
local function createSpawnList(mobCounts: {[string]: number}, shouldShuffle: boolean): {string}
	local spawnList = {} -- create a table which gonna contains the mobs

	-- for each mob in mobCounts...
	for mobName, count in pairs(mobCounts) do
		-- for each count of the mob...
		for _ = 1, count do
			-- add the mob to the spawn list
			table.insert(spawnList, mobName)
		end
	end

	-- if this is true we suffle the table
	if shouldShuffle then
		shuffle(spawnList)
	end

	return spawnList
end

-- this function validate the waves & protects the whole module from silently producing broken gameplay
local function validateWaves(services: Dependencies)
	assert(#Waves > 0, "At least one wave must be configured") -- it should not be empty
	-- no waypoints found
	assert(#getSortedWaypoints(services.Waypoints) > 0, "No valid waypoints were found")

	-- for each wave
	for _, wave in ipairs(Waves) do
		-- if the wave has no name
		assert(type(wave.name) == "string" and wave.name ~= "", "Every wave needs a name")
		
		-- for each mob in the wave...
		for mobName, count in pairs(wave.mobs) do
			-- the count should not be negative or a decimal
			assert(type(count) == "number" and count >= 0 and count % 1 == 0, "Wave counts must be non-negative integers")
			
			-- every mob name must map to a template name
			local templateName = MobTemplateNames[mobName]
			assert(templateName ~= nil, "Unknown mob type in wave configuration: " .. mobName)
			
			local template = services.MobTemplates:FindFirstChild(templateName)
			-- if the template is not a model
			assert(template and template:IsA("Model"), "Missing mob template: " .. templateName)
			-- humanoid is required obviously (track health, implement movement...))
			assert(template:FindFirstChildOfClass("Humanoid") ~= nil, "Mob template has no Humanoid: " .. templateName)
		end
	end
end

-- function to broadcast the wave status to every client
local function updateWaveStatus(services: Dependencies, state: WaveState)
	-- get the remaining mobs count
	local remaining = math.clamp(state.remaining, 0, state.total)
	-- send to the clients the wave status to update the ui
	services.UpdateStatus:FireAllClients(
		"Wave " .. state.name .. " : " .. tostring(remaining) .. "/" .. tostring(state.total)
	)
end

-- a function to move the mob to the next position (which is target)
local function waitForMoveTo(mob: Model, humanoid: Humanoid, target: Vector3): boolean
	-- we allow MOVE_RETRY_LIMIT (in this case 3) if the mob hasn't completed its movement
	for _ = 1, MOVE_RETRY_LIMIT do
		-- if the mob is dead or destroyed we return false
		if humanoid.Health <= 0 or not mob.Parent then
			return false
		end
		
		-- variables to check if the movement is completed
		local completed = false
		local reached = false
		
		-- check if the movement is completed
		local connection = humanoid.MoveToFinished:Connect(function(didReach: boolean)
			completed = true
			reached = didReach
			
			-- MoveToFinished is connected before moveto is invoked so the event
			-- cannot fire between the call and the connection
		end)
		
		-- start moving
		humanoid:MoveTo(target)
		
		-- we add a timeout to prevent the mob from getting stuck (8.5 seconds)
		local deadline = os.clock() + MOVE_TIMEOUT
		
		-- wait for the movement to complete or timeout
		while humanoid.Health > 0 and mob.Parent and not completed and os.clock() < deadline do
			task.wait(MOVE_WAIT_INTERVAL)
		end
		
		-- the loop may have ended because the mob died, was destroyed, timed out, or bc MoveToFinished fired
		connection:Disconnect()
		
		-- we return true if the movement is completed and reached
		if completed and reached then
			return true
		end
	end

	return false
end

-- function to move a mob along the full waypoint path
local function moveMob(mob: Model, humanoid: Humanoid, waypoints: {BasePart}, services: Dependencies, state: WaveState)
	-- for each waypoint in the waypoints list...
	for _, waypoint in ipairs(waypoints) do
		-- if the mob is dead or destroyed we return (we exit the loop)
		if humanoid.Health <= 0 or not mob.Parent then
			return
		end
		
		-- a slow boss can need more than the normal retry for a long waypoint.
		-- so we continue trying while it is alive instead of counting it
		local reached = waitForMoveTo(mob, humanoid, waypoint.Position) -- we wait for the movement to complete
		if mob:GetAttribute("MobType") == "Boss" then -- if the mob is a boss
			while not reached and mob.Parent and humanoid.Health > 0 do -- if alive and not reached
				task.wait(0.5)
				if mob.Parent and humanoid.Health > 0 then -- if the mob is not destroyed
					reached = waitForMoveTo(mob, humanoid, waypoint.Position) -- we try again
				end
			end
			if not reached then return end -- if the mob is not reached, we return
			
		elseif not reached then -- if the mob is not reached the waypoint
			if humanoid.Health > 0 and mob.Parent then -- if the mob is not dead or destroyed
				-- we decrease the remaining mobs count and update the wave status
				warn("Mob could not reach waypoint " .. waypoint.Name .. ": " .. mob.Name)
				state.remaining = math.max(state.remaining - 1, 0)
				updateWaveStatus(services, state)
				mob:Destroy() -- we delete the mob
			end
			return
		end

		task.wait(MOVE_WAIT_INTERVAL) -- wait
	end
	
	-- when the mob reached the end of the waypoints
	-- we check if the mob is alive and not destroyed
	if mob.Parent and humanoid.Health > 0 then
		if mob:GetAttribute("MobType") == "Boss" then
			-- wait at the end of the path until towers actually defeat the boss.
			return
		end
		state.remaining = math.max(state.remaining - 1, 0) -- we decrease the remaining mobs count
		updateWaveStatus(services, state) -- we update the wave status
		mob:Destroy() -- we delete the mob
	end
end

-- function to send to the client the health of the boss
local function connectBossHealth(services: Dependencies, mob: Model, humanoid: Humanoid)
	local function sendHealth()
		if mob.Parent then
			services.UpdateHealthbar:FireAllClients(humanoid.Health, humanoid.MaxHealth) -- we send the health to the client
		end
	end
	
	-- we sendHealth is called once immediately so the ui shows the correct hp the moment the bar appears
	sendHealth()
	-- connect an event so everytime the health change we send it to the clients
	humanoid.HealthChanged:Connect(sendHealth)
end

-- function to handle the mob death and prevent duplicate execution
local function connectMobDeath(
	services: Dependencies,
	mob: Model,
	humanoid: Humanoid,
	state: WaveState,
	isBoss: boolean
)
	-- a variable to check if we already handled the mob death
	local deathHandled = false
	
	-- connect the death event
	humanoid.Died:Connect(function()
		-- if we already handled the death or the mob is not dead we exit
		if deathHandled or humanoid.Health > 0 then
			return
		end
		
		deathHandled = true -- we set the variable to true
		mob:SetAttribute("IsDying", true) -- we set the attribute to true
		state.remaining = math.max(state.remaining - 1, 0) -- we decrease the remaining mobs count
		updateWaveStatus(services, state) -- we update the wave status
		
		-- we wait DEATH_CLEANUP_DELAY before deleting the mob
		task.delay(DEATH_CLEANUP_DELAY, function()
			if mob.Parent then
				mob:Destroy()
			end

			if isBoss then
				services.HideHealthbar:FireAllClients() -- if this is the boss we hide the healthbar
			end
		end)
	end)
end

-- function to spawn a mob
local function spawnMob(
	mobName: string,
	services: Dependencies,
	waypoints: {BasePart},
	state: WaveState
): Model?
	
	local templateName = MobTemplateNames[mobName] -- we get the mob template name
	local template = services.MobTemplates:FindFirstChild(templateName) -- we get the mob template with his name
	
	-- if we cant find the mob template we warn and exit
	if not template or not template:IsA("Model") then
		warn("Mob template not found: " .. templateName)
		return nil
	end
	
	
	local mob = template:Clone() -- we clone the mob template
	local humanoid = mob:FindFirstChildOfClass("Humanoid") -- we get the mob humanoid

	if not humanoid then -- if there is no humanoid we print a warn and exit
		warn("Mob template has no Humanoid: " .. templateName)
		mob:Destroy()
		return nil
	end

	humanoid.BreakJointsOnDeath = false -- we disable the joints break on death
	mob:SetAttribute("IsDying", false) -- we set the IsDying attribute to false
	mob:SetAttribute("MobType", mobName) -- we set the MobType attribute to the mob name
	
	local firstWaypoint = waypoints[1] -- we get the first waypoint
	if firstWaypoint then -- if there is a first waypoint 
		mob:PivotTo(firstWaypoint.CFrame) -- we position the mob at the first waypoint
	end
	
	services.CollisionService.Assign(mob, "Mob") -- we assign the mob to the "Mob" collision group
	local isBoss = mobName == "Boss" -- we check if the mob is the boss
	
	-- we connect the mob death event
	connectMobDeath(services, mob, humanoid, state, isBoss)

	mob.Parent = services.MobFolder -- we parent the mob to the mob folder

	if isBoss then -- if the mob is the boss 
		connectBossHealth(services, mob, humanoid) -- show the healthbar
	end
	
	-- we use task.spawn so the function return immediately and multiple mobs can move concurrently without blocking the spawn loop
	task.spawn(moveMob, mob, humanoid, waypoints, services, state) 

	return mob
end

-- function to run the waves
local function waitForWaveToFinish(services: Dependencies)
	repeat -- do while loop
		task.wait(0.1) -- we do nothing
	until getAliveMobCount(services.MobFolder) == 0 -- stop until there is no mob alive
		and #services.MobFolder:GetChildren() == 0 -- this second check  is necessary because dead mobs are kept around for DEATH_CLEANUP_DELAY s to play their death animation
end

-- run a single wave
local function runWave(
	wave: WaveDefinition,
	services: Dependencies,
	waypoints: {BasePart}
)
	local total = getMobCount(wave.mobs) -- we get the total number of mobs
	local state: WaveState = { -- we create the wave state
		name = wave.name, -- we set the wave name
		total = total, -- we set the total number of mobs
		remaining = total, -- we set the remaining number of mobs
	}

	updateWaveStatus(services, state) -- we update the wave status

	local spawnList = createSpawnList(wave.mobs, wave.name ~= "5") -- we create the spawn list, we exclude 5 because this is the boss wave
	
	for _, mobName in ipairs(spawnList) do -- for each mob in the spawn list...
		spawnMob(mobName, services, waypoints, state) -- ... we spawn the mob
		task.wait(MOB_SPAWN_INTERVAL) -- we wait MOB_SPAWN_INTERVAL seconds before spawning the next mob
	end

	waitForWaveToFinish(services) -- we wait for the wave to finish
	services.UpdateStatus:FireAllClients("Wave " .. wave.name .. " cleared") -- we fire the wave cleared event
	task.wait(WAVE_BREAK_DURATION) -- we wait WAVE_BREAK_DURATION seconds before starting the next wave
end

-- main loop of service
local function runWaves(services: Dependencies)
	task.wait(FIRST_WAVE_DELAY) -- we wait FIRST_WAVE_DELAY seconds before starting the game

	local waypoints = getSortedWaypoints(services.Waypoints) -- we get the waypoints 
	if #waypoints == 0 then  -- if there is no waypoints, we stop
		-- waypoints are required
		warn("Wave service stopped because no waypoints are available")
		return
	end
	
	-- runWave(Waves[5], services, waypoints) -- debug purpose 
	
	-- for each wave...
	for _, wave in ipairs(Waves) do
		runWave(wave, services, waypoints) -- we run the wave
	end
end

-- the only public function of the module
-- function called by ServerScriptService.Init with injected dependencies
function WaveService.Start(services: Dependencies)
	validateWaves(services) -- we validate the configuration first
	task.spawn(runWaves, services) -- then we run the waves on a separate thread so the function return immediatly and dont block the caller's initialization 
end

return WaveService
