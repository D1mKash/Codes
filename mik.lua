local module = {}

local Players = game:GetService("Players")
local VirtualInputManager = game:GetService("VirtualInputManager")

local player = Players.LocalPlayer
local playerGui = player:WaitForChild("PlayerGui")

------------------------------------------------
-- CONFIG
------------------------------------------------
local HUD_NAME = "HUD"
local ABILITY_NAME = "Virtual Idol!"   -- Backpack Configuration

-- frame name -> key while the ability is equipped, and the fallback without it
-- (fallback = nil means press nothing)
local TARGETS = {
	MikuFrame = { normal = Enum.KeyCode.Three, fallback = Enum.KeyCode.One },
	KeysFrame = { normal = Enum.KeyCode.One, fallback = nil },
}

local DELAY = 0.3        -- press this long after the prompt appears
local COLLAPSE = 0.06    -- same-frame prompts closer than this count as one
local DEBUG = true

-- with the ability equipped, every Nth prompt of a frame is skipped on purpose
-- (KeysFrame = 2 -> press the 1st, skip the 2nd, press the 3rd, ...)
-- the counter restarts whenever that frame is recreated for a new round
local SKIP_EVERY = {
	KeysFrame = 2,
}

-- character animation -> key sequence, only while the named ability is in the Backpack
-- times are seconds after the animation starts, so 0.2 then 0.4 = 0.2s apart
local ANIM_COMBOS = {
	["1461127258"] = {
		ability = "Rolling Girl",
		steps = {
			{ key = Enum.KeyCode.Two, at = 0 },     -- instantly
			{ key = Enum.KeyCode.Three, at = 0.1 }, -- 0.1s later
		},
	},
}

local ANIM_COOLDOWN = 0.2   -- same animation closer than this is treated as one

------------------------------------------------
-- STATE
------------------------------------------------
local running = false
local debugEnabled = DEBUG
local boundHud = nil
local hudConn = nil      -- DescendantAdded on the current HUD
local conns = {}         -- only long-lived connections, closed by Stop()

local lastPressAt = {}   -- key name -> os.clock()
local promptCount = {}   -- frame name -> prompts seen this round

-- animation sources are kept in a weak table so a replaced character is collectible
local hookedAnimators = setmetatable({}, { __mode = "k" })
local comboAt = {}       -- animation id -> os.clock() of last trigger
local seenAnims = {}     -- animation id -> true (debug logging)
local hookedHumanoid = nil
local humanoidConn = nil

-- weak keys: a destroyed prompt must not stay alive just because we saw it
local promptFired = setmetatable({}, { __mode = "k" })

------------------------------------------------
-- HELPERS
------------------------------------------------
local function log(...)
	if not debugEnabled then return end

	local parts = {}
	for i = 1, select("#", ...) do
		parts[i] = tostring((select(i, ...)))
	end
	print("[keys] " .. table.concat(parts, " "))
end

local function pressKey(key)
	local ok = pcall(function()
		VirtualInputManager:SendKeyEvent(true, key, false, game)
		task.wait(0.01)
		VirtualInputManager:SendKeyEvent(false, key, false, game)
	end)

	if ok then
		log("pressed " .. key.Name)
	elseif type(keypress) == "function" then
		pcall(keypress, key.Name)
		log("pressed " .. key.Name .. " via keypress")
	else
		log("press failed for " .. key.Name)
	end
end

-- the ability is a Configuration in the Backpack, so a missing item is the
-- normal "not equipped" case rather than an error
local function hasAbility(name)
	local backpack = player:FindFirstChild("Backpack")
	if not backpack then return false end

	local item = backpack:FindFirstChild(name or ABILITY_NAME)
	return item ~= nil
end

-- resolved when the press fires, so an ability used in the meantime is noticed
local function resolveKey(frameName)
	local entry = TARGETS[frameName]
	if not entry then return nil, false end

	if hasAbility() then
		return entry.normal, false
	end

	return entry.fallback, true
end

-- which frame a prompt belongs to
local function frameNameFor(instance)
	if not instance or instance.Name ~= "Img" then return nil end

	local parent = instance.Parent
	if not parent then return nil end
	if not TARGETS[parent.Name] then return nil end

	return parent.Name
end

------------------------------------------------
-- TRIGGER
------------------------------------------------
local function schedulePress(frameName, label)
	local ok, err = pcall(function()
		task.delay(DELAY, function()
			if not running then return end

			local key, isFallback = resolveKey(frameName)
			if not key then
				log(label .. " -> no key without " .. ABILITY_NAME)
				return
			end

			local now = os.clock()
			local last = lastPressAt[key.Name]
			if last and (now - last) < COLLAPSE then
				log("collapsed duplicate for " .. label)
				return
			end
			lastPressAt[key.Name] = now

			-- only count real prompts: collapsed duplicates returned above
			local index = (promptCount[frameName] or 0) + 1
			promptCount[frameName] = index

			local skipEvery = SKIP_EVERY[frameName]
			if skipEvery and not isFallback and index % skipEvery == 0 then
				log(label .. " -> skipped on purpose (#" .. index .. ")")
				return
			end

			log(label .. " -> press " .. key.Name .. (isFallback and " (fallback)" or "") .. " (#" .. index .. ")")
			pressKey(key)
		end)
	end)

	if not ok then
		log("schedule error: " .. tostring(err))
	end
end

local function onPrompt(instance, reason)
	local frameName = frameNameFor(instance)
	if not frameName then return end

	schedulePress(frameName, frameName .. "." .. instance.Name .. " (" .. reason .. ")")
end

------------------------------------------------
-- CHARACTER ANIMATION COMBOS
------------------------------------------------

local function onAnimation(track)
	if not running then return end

	local animation = track and track.Animation
	if not animation then return end

	local id = string.match(animation.AnimationId or "", "(%d+)$")
	if not id then return end

	-- first sighting of each animation, so a wrong id is visible in the console
	if not seenAnims[id] then
		seenAnims[id] = true
		log("animation " .. id .. (ANIM_COMBOS[id] and "  <== COMBO" or ""))
	end

	local combo = ANIM_COMBOS[id]
	if not combo then return end

	local now = os.clock()
	local last = comboAt[id]
	if last and (now - last) < ANIM_COOLDOWN then
		return
	end
	comboAt[id] = now

	-- checked once, so pressing 2 using up the ability still lets 3 fire
	if combo.ability and not hasAbility(combo.ability) then
		log("combo " .. id .. " ignored (no " .. combo.ability .. ")")
		return
	end

	log("combo " .. id .. " armed (" .. #combo.steps .. " keys)")

	-- delayed steps are scheduled first, so the instant press below cannot
	-- push their timers back by holding the key
	local instant = {}

	for _, step in ipairs(combo.steps) do
		local function send()
			if not running then return end
			log("combo " .. id .. " -> press " .. step.key.Name .. " at " .. step.at .. "s")
			pressKey(step.key)
		end

		if (step.at or 0) <= 0 then
			table.insert(instant, send)
		else
			task.delay(step.at, send)
		end
	end

	for _, send in ipairs(instant) do
		send()
	end
end

local function hookAnimator(animator)
	if hookedAnimators[animator] then return end

	local ok, conn = pcall(function()
		return animator.AnimationPlayed:Connect(onAnimation)
	end)

	if ok and conn then
		hookedAnimators[animator] = conn
		log("hooked " .. animator:GetFullName())
	end
end

local function isUnder(object, ancestor)
	local current = object
	while current do
		if current == ancestor then return true end
		current = current.Parent
	end
	return false
end

-- Humanoid.AnimationPlayed is the reliable source for your own character
-- (same approach as guy.lua); animator events are kept as a backup.
local function hookHumanoid(char)
	local humanoid = char:FindFirstChildOfClass("Humanoid")
	if not humanoid then
		humanoid = char:WaitForChild("Humanoid", 5)
	end
	if not humanoid then return end
	if hookedHumanoid == humanoid and humanoidConn then return end

	if humanoidConn then
		pcall(function() humanoidConn:Disconnect() end)
		humanoidConn = nil
	end

	hookedHumanoid = humanoid
	humanoidConn = humanoid.AnimationPlayed:Connect(onAnimation)
	log("hooked " .. humanoid:GetFullName())
end

-- drops hooks for animators that no longer belong to the current character, so a
-- respawn cannot pile them up
local function pruneAnimators()
	local char = player.Character

	for animator, conn in pairs(hookedAnimators) do
		if not char or not isUnder(animator, char) then
			pcall(function() conn:Disconnect() end)
			hookedAnimators[animator] = nil
		end
	end
end

local function scanCharacter()
	if not running then return end

	local char = player.Character
	if not char then return end

	hookHumanoid(char)
	pruneAnimators()

	for _, thing in ipairs(char:GetDescendants()) do
		if thing:IsA("Animator") then
			hookAnimator(thing)
		elseif thing:IsA("AnimationController") and not thing:FindFirstChildOfClass("Animator") then
			hookAnimator(thing)
		end
	end
end

------------------------------------------------
-- HOOKING
------------------------------------------------
-- A visible prompt needs no listener at all. Only the rare hidden-then-shown case
-- gets one, and it disconnects itself, so nothing accumulates over a long session.
local function watchImage(image, pressIfVisible)
	local okVisible, visible = pcall(function() return image.Visible end)
	if not okVisible then return end

	if visible then
		if pressIfVisible then
			onPrompt(image, "added")
		end
		return
	end

	local visibleConn
	local destroyedConn

	local function stopWatching()
		if visibleConn then
			visibleConn:Disconnect()
			visibleConn = nil
		end
		if destroyedConn then
			destroyedConn:Disconnect()
			destroyedConn = nil
		end
	end

	local ok, conn = pcall(function()
		return image:GetPropertyChangedSignal("Visible"):Connect(function()
			if not running then return end
			if not image.Parent then return end
			if not image.Visible then return end

			stopWatching()
			onPrompt(image, "visible")
		end)
	end)
	if ok then
		visibleConn = conn
	end

	local okDestroy, destroyConn = pcall(function()
		return image.Destroying:Connect(stopWatching)
	end)
	if okDestroy then
		destroyedConn = destroyConn
	end
end

local function hookImage(image)
	if promptFired[image] then return end
	if not frameNameFor(image) then return end

	promptFired[image] = true
	watchImage(image, true)
end

local function onDescendant(instance)
	if not instance then return end
	if typeof and typeof(instance) ~= "Instance" then return end

	-- a fresh frame means a new round, so the skip counter starts over
	if TARGETS[instance.Name] then
		promptCount[instance.Name] = 0
		log("new " .. instance.Name .. ", prompt count reset")
	end

	if instance.Name == "Img" then
		hookImage(instance)
	end
end

local function bindHud(hud)
	if not hud or boundHud == hud then return end

	if hudConn then
		pcall(function() hudConn:Disconnect() end)
		hudConn = nil
	end

	boundHud = hud

	hudConn = hud.DescendantAdded:Connect(function(instance)
		if running then
			onDescendant(instance)
		end
	end)

	-- anything already present is stale: watch it, but never press for it
	local existing = 0
	for _, instance in ipairs(hud:GetDescendants()) do
		if instance.Name == "Img" and frameNameFor(instance) and not promptFired[instance] then
			promptFired[instance] = true
			watchImage(instance, false)
			existing = existing + 1
		end
	end

	log("bound " .. hud:GetFullName() .. " (" .. existing .. " existing Img)")
end

local function findHud()
	local hud = playerGui:FindFirstChild(HUD_NAME)
	if hud then
		bindHud(hud)
	end
	return hud
end

------------------------------------------------
-- PUBLIC API
------------------------------------------------
function module.Start()
	if running then return end
	running = true

	promptCount = {}
	lastPressAt = {}
	comboAt = {}

	findHud()
	scanCharacter()

	-- HUD itself can be created after us
	table.insert(conns, playerGui.ChildAdded:Connect(function(child)
		if not running then return end
		if child.Name == HUD_NAME then
			bindHud(child)
		end
	end))

	-- new character means new animators
	table.insert(conns, player.CharacterAdded:Connect(function()
		task.wait(0.5)
		if running then
			scanCharacter()
		end
	end))

	-- keep looking until it exists
	task.spawn(function()
		while running do
			if not boundHud or not boundHud.Parent then
				boundHud = nil
				findHud()
			end
			scanCharacter()
			task.wait(1)
		end
	end)

	for frameName, entry in pairs(TARGETS) do
		local fallback = entry.fallback and ("/" .. entry.fallback.Name) or "/none"
		local skip = SKIP_EVERY[frameName]
		local skipText = skip and (" | skip every #" .. skip) or ""
		log("watching " .. HUD_NAME .. "." .. frameName .. " -> " .. entry.normal.Name .. fallback .. skipText)
	end

	for id, combo in pairs(ANIM_COMBOS) do
		local keys = {}
		for _, step in ipairs(combo.steps) do
			table.insert(keys, step.key.Name .. "@" .. step.at .. "s")
		end
		log("combo " .. id .. " (" .. tostring(combo.ability) .. ") -> " .. table.concat(keys, ", "))
	end

	log("character animations hooked: " .. module.Stats().animators)
	log("delay " .. DELAY .. "s")
end

function module.Stop()
	running = false

	for _, conn in ipairs(conns) do
		pcall(function() conn:Disconnect() end)
	end
	conns = {}

	if hudConn then
		pcall(function() hudConn:Disconnect() end)
		hudConn = nil
	end

	for _, conn in pairs(hookedAnimators) do
		pcall(function() conn:Disconnect() end)
	end
	hookedAnimators = setmetatable({}, { __mode = "k" })

	if humanoidConn then
		pcall(function() humanoidConn:Disconnect() end)
		humanoidConn = nil
	end
	hookedHumanoid = nil

	promptFired = setmetatable({}, { __mode = "k" })
	lastPressAt = {}
	promptCount = {}
	comboAt = {}
	seenAnims = {}
	boundHud = nil

	log("stopped")
end

-- lets you confirm nothing is piling up during a long session
function module.Stats()
	local prompts = 0
	for _ in pairs(promptFired) do
		prompts = prompts + 1
	end

	local counts = {}
	for frameName, count in pairs(promptCount) do
		counts[frameName] = count
	end

	local animators = 0
	for _ in pairs(hookedAnimators) do
		animators = animators + 1
	end
	if humanoidConn then
		animators = animators + 1
	end

	return {
		bound = boundHud ~= nil,
		running = running,
		prompts = prompts,
		counts = counts,
		animators = animators,
		connections = #conns + (hudConn and 1 or 0),
	}
end

function module.SetDebug(enabled)
	debugEnabled = enabled and true or false
end

-- presses the current key for a frame, to confirm input works
function module.TestPress(frameName)
	local entry = TARGETS[frameName or "MikuFrame"]
	if not entry then return false end

	local key = hasAbility() and entry.normal or entry.fallback
	if not key then
		log("no key for " .. tostring(frameName))
		return false
	end

	pressKey(key)
	return true
end

return module
