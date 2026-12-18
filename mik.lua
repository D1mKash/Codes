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

-- with the ability equipped, every Nth prompt of a frame is skipped on purpose
-- (KeysFrame = 2 -> press the 1st, skip the 2nd, press the 3rd, ...)
-- the counter restarts whenever that frame is recreated for a new round
local SKIP_EVERY = {
	KeysFrame = 2,
}

-- animation id -> keys to press, with the delay for each (0 = instantly)
local ANIM_STEPS = {
	["1461127258"] = {
		{ key = Enum.KeyCode.Two, at = 0 },
		{ key = Enum.KeyCode.Three, at = 0.1 },
	},
	["1461136875"] = {
		{ key = Enum.KeyCode.One, at = 0 },
	},
}

-- animations that should drop a held left click before their keys go out
local RELEASE_CLICK_BEFORE = {
	["1461127258"] = true,
}

local ANIM_COOLDOWN = 0.05  -- same-frame duplicate events (Humanoid + Animator)

-- guy.lua style gate: animations only count for a moment after you take damage
local REQUIRE_DAMAGE = true
local DAMAGE_WINDOW = 0.5
local DAMAGE_GRACE = 0.35   -- an animation this long BEFORE the hit still counts

------------------------------------------------
-- STATE
------------------------------------------------
local running = false
local boundHud = nil
local hudConn = nil      -- DescendantAdded on the current HUD
local conns = {}         -- only long-lived connections, closed by Stop()

local lastPressAt = {}   -- key name -> os.clock()
local promptCount = {}   -- frame name -> prompts seen this round

-- animation sources are kept in a weak table so a replaced rig is collectible
local hookedAnimators = setmetatable({}, { __mode = "k" })
local animAt = {}        -- animation id -> os.clock() of last trigger
local hookedHumanoid = nil
local humanoidConn = nil

local damageUntil = 0    -- os.clock() until which animations count
local damageConn = nil
local damageSource = nil
local healthConn = nil
local healthHumanoid = nil
local pendingAnim = nil  -- { id, at } waiting for the damage stat to update
local fireAnimation

local watchedChar = nil
local charConns = {}

-- weak keys: a destroyed prompt must not stay alive just because we saw it
local promptFired = setmetatable({}, { __mode = "k" })

------------------------------------------------
-- HELPERS
------------------------------------------------
local function pressKey(key)
	local ok = pcall(function()
		VirtualInputManager:SendKeyEvent(true, key, false, game)
		task.wait(0.01)
		VirtualInputManager:SendKeyEvent(false, key, false, game)
	end)

	-- executor fallback when VirtualInputManager is blocked
	if not ok and type(keypress) == "function" then
		pcall(keypress, key.Name)
	end
end

local function releaseLeftClick()
	pcall(function()
		VirtualInputManager:SendMouseButtonEvent(0, 0, 0, false, game, 0)
	end)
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
	task.delay(DELAY, function()
		if not running then return end

		local key, isFallback = resolveKey(frameName)
		if not key then
			return
		end

		local now = os.clock()
		local last = lastPressAt[key.Name]
		if last and (now - last) < COLLAPSE then
			return
		end
		lastPressAt[key.Name] = now

		-- only count real prompts: collapsed duplicates returned above
		local index = (promptCount[frameName] or 0) + 1
		promptCount[frameName] = index

		local skipEvery = SKIP_EVERY[frameName]
		if skipEvery and not isFallback and index % skipEvery == 0 then
			return
		end

		pressKey(key)
	end)
end

local function onPrompt(instance, reason)
	local frameName = frameNameFor(instance)
	if not frameName then return end

	schedulePress(frameName, frameName .. "." .. instance.Name .. " (" .. reason .. ")")
end

------------------------------------------------
-- DAMAGE WINDOW (guy.lua style)
------------------------------------------------
local function onDamageTaken()
	local now = os.clock()
	damageUntil = now + DAMAGE_WINDOW

	-- the animation often arrives a frame or two before the stat updates
	local pending = pendingAnim
	if pending then
		pendingAnim = nil

		if (now - pending.at) <= DAMAGE_GRACE and ANIM_STEPS[pending.id] then
			animAt[pending.id] = now
			fireAnimation(pending.id)
		end
	end
end

local function watchDamageValue(value)
	if damageConn then
		pcall(function() damageConn:Disconnect() end)
		damageConn = nil
	end

	damageSource = value
	local previous = value.Value

	damageConn = value.Changed:Connect(function(newValue)
		if not running then return end
		if previous ~= nil and newValue > previous then
			onDamageTaken()
		end
		previous = newValue
	end)
end

local function watchHealth(humanoid)
	if healthHumanoid == humanoid and healthConn then return end

	if healthConn then
		pcall(function() healthConn:Disconnect() end)
		healthConn = nil
	end

	healthHumanoid = humanoid
	local previous = humanoid.Health

	healthConn = humanoid.HealthChanged:Connect(function(newHealth)
		if not running then return end
		if previous ~= nil and newHealth < previous then
			onDamageTaken()
		end
		previous = newHealth
	end)
end

local function isUnderPlayer(instance)
	local node = instance
	while node do
		if node == player then return true end
		node = node.Parent
	end
	return false
end

-- Stats.Damage is what guy.lua uses; health is the fallback
local function setupDamage()
	if damageSource and isUnderPlayer(damageSource) then return end

	local stats = player:FindFirstChild("Stats")
	local damage = stats and stats:FindFirstChild("Damage")

	if not damage then
		damage = player:FindFirstChild("Damage")
	end

	if damage and damage:IsA("NumberValue") then
		watchDamageValue(damage)
		return
	end

	local char = player.Character
	local humanoid = char and char:FindFirstChildOfClass("Humanoid")
	if humanoid then
		watchHealth(humanoid)
	end
end

------------------------------------------------
-- ANIMATION KEYS
------------------------------------------------
fireAnimation = function(id)
	local steps = ANIM_STEPS[id]
	if not steps then return end

	-- drop a held left click first, so the ability does not fire while holding M1
	if RELEASE_CLICK_BEFORE[id] then
		releaseLeftClick()
	end

	-- delayed steps are scheduled first, so the instant press below cannot
	-- push their timers back by holding the key
	local instant = {}

	for _, step in ipairs(steps) do
		local function send()
			if not running then return end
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

local function onAnimation(track)
	if not running then return end

	local animation = track and track.Animation
	if not animation then return end

	local id = string.match(animation.AnimationId or "", "(%d+)$")
	if not id then return end

	if not ANIM_STEPS[id] then return end

	local now = os.clock()
	local last = animAt[id]
	if last and (now - last) < ANIM_COOLDOWN then
		return
	end

	-- only reacts for a moment after you take damage; if the hit has not
	-- landed yet, wait briefly for it instead of dropping the animation
	if REQUIRE_DAMAGE and now > damageUntil then
		pendingAnim = { id = id, at = now }
		return
	end

	animAt[id] = now
	fireAnimation(id)
end

local function hookAnimator(animator)
	if hookedAnimators[animator] then return end

	local ok, conn = pcall(function()
		return animator.AnimationPlayed:Connect(onAnimation)
	end)

	if ok and conn then
		hookedAnimators[animator] = conn
	end
end

-- Humanoid.AnimationPlayed is the reliable source for your own character
-- (same approach as guy.lua); animator events are kept as a backup.
-- Never yields: if the Humanoid is not in yet, watchCharacter() catches it.
local function hookHumanoid(char)
	local humanoid = char:FindFirstChildOfClass("Humanoid")
	if not humanoid then return end
	if hookedHumanoid == humanoid and humanoidConn then return end

	if humanoidConn then
		pcall(function() humanoidConn:Disconnect() end)
		humanoidConn = nil
	end

	hookedHumanoid = humanoid
	humanoidConn = humanoid.AnimationPlayed:Connect(onAnimation)
end

local function hookModel(model)
	if not model then return end

	for _, thing in ipairs(model:GetDescendants()) do
		if thing:IsA("Animator") then
			hookAnimator(thing)
		elseif thing:IsA("AnimationController") and not thing:FindFirstChildOfClass("Animator") then
			hookAnimator(thing)
		end
	end
end

-- the character is built piece by piece, so catch the Humanoid / Animator the
-- moment they are added instead of waiting for the next rescan
local function watchCharacter(char)
	if char == watchedChar then return end

	for _, conn in ipairs(charConns) do
		pcall(function() conn:Disconnect() end)
	end
	charConns = {}
	watchedChar = char

	local ok, conn = pcall(function()
		return char.DescendantAdded:Connect(function(thing)
			if not running then return end

			if thing:IsA("Humanoid") then
				hookHumanoid(char)
			elseif thing:IsA("Animator") then
				hookAnimator(thing)
			elseif thing:IsA("AnimationController") and not thing:FindFirstChildOfClass("Animator") then
				hookAnimator(thing)
			end
		end)
	end)

	if ok and conn then
		table.insert(charConns, conn)
	end
end

-- your character, your stand and your Live copy: the animation is caught
-- wherever the game happens to play it
local function scanAll()
	if not running then return end

	local char = player.Character
	if char then
		watchCharacter(char)
		hookHumanoid(char)
		hookModel(char)
	end

	local stands = workspace:FindFirstChild("Stands")
	if stands then
		hookModel(stands:FindFirstChild(player.Name))

		if char then
			hookModel(stands:FindFirstChild(char.Name))
		end
	end

	local live = workspace:FindFirstChild("Live")
	if live and char then
		local copy = live:FindFirstChild(char.Name) or live:FindFirstChild(player.Name)
		if copy and copy ~= char then
			hookModel(copy)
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
	animAt = {}
	damageUntil = 0
	pendingAnim = nil

	findHud()
	scanAll()
	setupDamage()

	-- HUD itself can be created after us
	table.insert(conns, playerGui.ChildAdded:Connect(function(child)
		if not running then return end
		if child.Name == HUD_NAME then
			bindHud(child)
		end
	end))

	-- new character: hook straight away, then re-check once it is fully built
	table.insert(conns, player.CharacterAdded:Connect(function()
		if not running then return end

		scanAll()
		setupDamage()

		task.delay(0.5, function()
			if running then
				scanAll()
				setupDamage()
			end
		end)
	end))

	-- keep looking until it exists
	task.spawn(function()
		while running do
			if not boundHud or not boundHud.Parent then
				boundHud = nil
				findHud()
			end
			scanAll()
			setupDamage()
			task.wait(1)
		end
	end)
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

	if damageConn then
		pcall(function() damageConn:Disconnect() end)
		damageConn = nil
	end
	damageSource = nil

	if healthConn then
		pcall(function() healthConn:Disconnect() end)
		healthConn = nil
	end
	healthHumanoid = nil

	for _, conn in ipairs(charConns) do
		pcall(function() conn:Disconnect() end)
	end
	charConns = {}
	watchedChar = nil

	damageUntil = 0
	pendingAnim = nil

	promptFired = setmetatable({}, { __mode = "k" })
	lastPressAt = {}
	promptCount = {}
	animAt = {}
	boundHud = nil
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

-- presses the current key for a frame, to confirm input works
function module.TestPress(frameName)
	local entry = TARGETS[frameName or "MikuFrame"]
	if not entry then return false end

	local key = hasAbility() and entry.normal or entry.fallback
	if not key then
		return false
	end

	pressKey(key)
	return true
end

return module
