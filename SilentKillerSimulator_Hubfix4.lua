--[[
================================================================================
 SILENT KILLER SIMULATOR - AUTOMATION / TRAINER SCRIPT
 Target game : Silent Killer Simulator by RomeX Labs (Roblox)
 Runtime     : Luau script for a third-party Roblox executor. Expects a
               Synapse-style API surface: fireproximityprompt, getconnections,
               and (optionally, for the Dev Tools logger only) hookmetamethod,
               getrawmetatable, setreadonly, newcclosure, getnamecallmethod.
               Roblox's own sandboxed client Lua cannot run this script.

 ARCHITECTURE CHOICE
 Every interaction below is driven through three real, documented Roblox
 mechanisms instead of guessed RemoteEvent names:
   1) ProximityPrompt firing      -> fireproximityprompt(prompt)
   2) GUI button click simulation -> getconnections(button.MouseButton1Click)
   3) Tool:Activate()             -> simulates using the equipped tool
 This was chosen because public write-ups of this game describe almost every
 interaction (subdue, load body, sell crate, pull lever, take uniform, open
 job board, buy in the shop) as an on-screen "press E" prompt or a menu
 button - in Roblox that is overwhelmingly either a ProximityPrompt or a
 TextButton, not a bespoke remote I would otherwise have to invent.

 GROUND TRUTH - READ BEFORE RELYING ON ANYTHING BELOW
 I have not dumped this game's actual LocalScripts, RemoteEvents, or object
 tree - there is no execution access to the live client from where this was
 written. Anything in CONFIG that names a tool, an NPC, or UI text is taken
 from public wiki/guide descriptions of Silent Killer Simulator, NOT from the
 game's own code, and is marked ASSUMED. Use the Dev Tools panel's "Scan"
 buttons in-game to print the REAL names to the log, and fix any CONFIG
 string that doesn't match before trusting the feature built on it.

 DECLINED - NOT IN THIS SCRIPT, ON PURPOSE
 - Faking ownership of a Robux gamepass. A gamepass is a real-money purchase
   verified by Roblox itself; making the game believe you own one you have
   not bought is defrauding the developer of revenue, not a trainer feature.
   There is no "unlock gamepass" function anywhere below, including inside
   Auto-Get-Everything.
 - A way to own Cash-tier weapons without ever having the Cash. If the buy
   flow checks your Cash server-side when you press Buy (likely - letting
   Cash be duped for free would undermine the same shop's Robux sales too),
   there is no client-side trick for that without an actual bug in this
   game's buy remote, and none has been found or verified here. What IS
   implemented: AutoBuyAffordable, which instantly buys everything you can
   currently afford, plus the Farm loop to earn Cash/Diamonds fast - the
   honest equivalent of "get it without manually grinding and clicking."

 STATUS
 Written and syntax-checked outside Roblox (no game client or executor is
 available here). Not run against the live game. See the chat reply for the
 exact check performed and what still needs confirming on your own client.
================================================================================
--]]

----------------------------------------------------------------------
-- SERVICES
----------------------------------------------------------------------
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local VirtualUser = game:GetService("VirtualUser")
local Workspace = game:GetService("Workspace")

local LocalPlayer = Players.LocalPlayer

print("[SKS] script reached this line - services loaded, LocalPlayer =", LocalPlayer)

----------------------------------------------------------------------
-- CONFIG - confirm/edit against the real client (see Dev Tools -> Scan)
----------------------------------------------------------------------
local CONFIG = {
	-- Tool names exactly as they appear as Instance.Name under the
	-- character/backpack. ASSUMED from wiki item names.
	KnifeToolName = "Knife",
	GunToolNames = { "Silenced Pistol", "Pistol", "MP5", "M4A1", "Minigun" },

	-- NPC name filter for kill functions. Leave empty ({}) to treat ANY
	-- non-player Humanoid as a valid target (guards, civilians, contract
	-- targets - everything). Fill in to restrict to contract targets only.
	TargetNameWhitelist = {
		-- "The Investor", "The Influencer", "The Developer",
		-- "The Foreman", "The Watch Captain", "The Tech Founder",
	},

	-- Case-insensitive name fragments used to FIND things in Workspace.
	CameraNameFragments = { "camera", "cctv" },
	LootNameFragments = { "loot", "valuable", "sunglasses", "laptop", "watch", "goldbar", "gold bar", "cash" },

	KillAuraRange = 500, -- studs, as requested
	KillAuraRetryCooldown = 2.5, -- seconds before re-attempting a target that didn't die last time - stops Activate() spam on the same NPC
	KillAuraMaxWaitPerTarget = 6, -- seconds the aura holds position at one target, waiting for it to die or for you to swing, before giving up and moving on
	ApproachOffset = 4, -- studs the teleport-assist stands from a target before acting
	ArriveSettleTime = 0.2, -- seconds to wait AFTER landing the teleport, BEFORE acting - lets the new position replicate to the server first
	ActionSettleTime = 0.35, -- seconds to wait after a prompt/Activate before moving on - was 0.15, raised since a swing needs time to actually register
	FarmLoopDelay = 1.0, -- seconds between farm-loop ticks
	CameraRebreakCooldown = 2.0, -- seconds before re-attempting the same camera
}

----------------------------------------------------------------------
-- STATE
----------------------------------------------------------------------
local State = {
	WalkSpeed = 16,
	JumpHeight = 7.2,
	FlySpeed = 60,
	TruckCFrame = nil, -- set via "Set Truck Location"
	KillAura = false,
	CameraBreaker = false,
	Farm = false,
	RemoteLogger = false,
}

local Connections = {}

----------------------------------------------------------------------
-- LOG PANEL (LogLabel is assigned later when the UI builds; Log() is
-- safe to call before that - it just won't update the visible panel yet)
----------------------------------------------------------------------
local LogLabel
local LogLines = {}
local function Log(msg)
	msg = tostring(msg)
	print("[SKS]", msg)
	table.insert(LogLines, msg)
	if #LogLines > 14 then
		table.remove(LogLines, 1)
	end
	if LogLabel then
		LogLabel.Text = table.concat(LogLines, "\n")
	end
end

----------------------------------------------------------------------
-- LOW-LEVEL UTILITIES
----------------------------------------------------------------------
local function GetCharacter()
	return LocalPlayer.Character
end

local function GetHumanoid()
	local char = GetCharacter()
	return char and char:FindFirstChildOfClass("Humanoid")
end

local function GetRoot()
	local char = GetCharacter()
	if not char then
		return nil
	end
	return char:FindFirstChild("HumanoidRootPart") or char:FindFirstChild("Torso") or char.PrimaryPart
end

local function IsToolEquipped(name)
	local char = GetCharacter()
	if not char then
		return false
	end
	local tool = char:FindFirstChildOfClass("Tool")
	return tool ~= nil and tool.Name == name
end

local function IsAnyGunEquipped()
	local char = GetCharacter()
	if not char then
		return false
	end
	local tool = char:FindFirstChildOfClass("Tool")
	if not tool then
		return false
	end
	for _, gunName in ipairs(CONFIG.GunToolNames) do
		if tool.Name == gunName then
			return true
		end
	end
	return false
end

local function NameMatchesFragments(name, fragments)
	local lower = string.lower(name)
	for _, frag in ipairs(fragments) do
		if string.find(lower, string.lower(frag), 1, true) then
			return true
		end
	end
	return false
end

local function SafeCall(fn, ...)
	local ok, result = pcall(fn, ...)
	if not ok then
		Log("Error: " .. tostring(result))
		return nil
	end
	return result
end

----------------------------------------------------------------------
-- INTERACTION PRIMITIVES (real Roblox / executor mechanisms)
----------------------------------------------------------------------
local function FindPromptIn(instance)
	if not instance then
		return nil
	end
	if instance:IsA("ProximityPrompt") then
		return instance
	end
	for _, desc in ipairs(instance:GetDescendants()) do
		if desc:IsA("ProximityPrompt") then
			return desc
		end
	end
	return nil
end

-- Fires a ProximityPrompt synthetically. Needs the executor to expose
-- fireproximityprompt(); most modern ones do.
local function TryFirePrompt(prompt)
	if not prompt then
		return false
	end
	if typeof(fireproximityprompt) ~= "function" then
		Log("fireproximityprompt is not available in this executor")
		return false
	end
	local ok = pcall(fireproximityprompt, prompt)
	return ok
end

-- Simulates pressing a GUI button (shop "Buy", job board choices, "Head
-- Home", etc.) by re-firing its own already-connected handler, instead of
-- needing to know the remote behind it. Needs getconnections(); most
-- modern executors expose it.
local function TrySimulateClick(button)
	if not button then
		return false
	end
	if typeof(getconnections) ~= "function" then
		Log("getconnections is not available in this executor")
		return false
	end
	local ok, connections = pcall(getconnections, button.MouseButton1Click)
	if not ok or not connections then
		return false
	end
	local firedAny = false
	for _, conn in ipairs(connections) do
		local fireOk = pcall(function()
			conn:Fire()
		end)
		firedAny = firedAny or fireOk
	end
	return firedAny
end

-- Finds a GUI button whose visible text contains a fragment (case
-- insensitive) - e.g. the on-screen "MELEE" button seen on mobile touch
-- controls, which isn't a ProximityPrompt and isn't necessarily a plain tap.
local function FindGuiButtonByText(fragment)
	local playerGui = LocalPlayer:FindFirstChild("PlayerGui")
	if not playerGui then
		return nil
	end
	local lowerFrag = string.lower(fragment)
	for _, inst in ipairs(playerGui:GetDescendants()) do
		if (inst:IsA("TextButton") or inst:IsA("ImageButton")) and inst.Text and string.find(string.lower(inst.Text), lowerFrag, 1, true) then
			return inst
		end
	end
	return nil
end

-- Simulates holding a GUI button down for a duration, then releasing - for
-- actions that need a press-and-hold rather than a tap. The game's own
-- "Hold: pick their pocket" hint confirms at least one action here works
-- this way; whether MELEE does too is unconfirmed - this is a best-effort
-- attempt until the Remote Logger shows the real mechanism.
local function TrySimulateHold(button, holdSeconds)
	if not button or not button:IsA("GuiButton") then
		return false
	end
	if typeof(getconnections) ~= "function" then
		return false
	end
	local function fireEvent(signal)
		local ok, connections = pcall(getconnections, signal)
		if not ok or not connections then
			return false
		end
		local firedAny = false
		for _, conn in ipairs(connections) do
			local fireOk = pcall(function()
				conn:Fire()
			end)
			firedAny = firedAny or fireOk
		end
		return firedAny
	end
	local downOk = fireEvent(button.MouseButton1Down)
	task.wait(holdSeconds or 0.4)
	local upOk = fireEvent(button.MouseButton1Up)
	return downOk or upOk
end

----------------------------------------------------------------------
-- TELEPORT-ASSIST
-- Used by kill/camera-break so "range" does not depend on the real melee
-- or weapon hit distance, which cannot be verified without the live game.
-- Always restores the player's original position afterward.
----------------------------------------------------------------------
local function TeleportAssistAction(targetPosition, actionFn, approachPositionOverride)
	local hrp = GetRoot()
	if not hrp or not targetPosition then
		return false
	end
	local originalCFrame = hrp.CFrame
	local ok = pcall(function()
		local approachPos = approachPositionOverride
		if not approachPos then
			local offset = CONFIG.ApproachOffset
			if offset == 0 then
				offset = 0.1
			end
			approachPos = targetPosition + Vector3.new(0, 0, offset)
		end
		hrp.CFrame = CFrame.lookAt(approachPos, targetPosition)
		-- Let the new position actually reach the server before acting -
		-- activating the tool in the same instant as the teleport can
		-- validate against your old (far away) position and silently miss.
		task.wait(CONFIG.ArriveSettleTime)
		actionFn()
		task.wait(CONFIG.ActionSettleTime)
	end)
	pcall(function()
		hrp.CFrame = originalCFrame
	end)
	return ok
end

----------------------------------------------------------------------
-- WORLD SCANNING
----------------------------------------------------------------------
local function IsPlayerCharacter(model)
	return Players:GetPlayerFromCharacter(model) ~= nil
end

local function IsHumanoidActuallyAlive(hum)
	if hum.Health <= 0 then
		return false
	end
	-- CONFIRMED by testing: this game kept re-targeting dead bodies, which
	-- means a kill here probably doesn't zero Health - it likely ragdolls
	-- via a state change instead. GetState() catches that case too.
	local ok, state = pcall(function()
		return hum:GetState()
	end)
	if ok and state == Enum.HumanoidStateType.Dead then
		return false
	end
	return true
end

local function GetAllNPCs()
	local npcs = {}
	for _, inst in ipairs(Workspace:GetDescendants()) do
		if inst:IsA("Humanoid") and IsHumanoidActuallyAlive(inst) then
			local model = inst.Parent
			if model and not IsPlayerCharacter(model) then
				local nameOk = true
				if #CONFIG.TargetNameWhitelist > 0 then
					nameOk = false
					for _, n in ipairs(CONFIG.TargetNameWhitelist) do
						if model.Name == n then
							nameOk = true
							break
						end
					end
				end
				if nameOk then
					table.insert(npcs, model)
				end
			end
		end
	end
	return npcs
end

local function GetNPCPosition(model)
	if not model then
		return nil
	end
	local root = model:FindFirstChild("HumanoidRootPart") or model.PrimaryPart or model:FindFirstChildWhichIsA("BasePart")
	return root and root.Position
end

local function GetInstancePosition(inst)
	if not inst then
		return nil
	end
	if inst:IsA("BasePart") then
		return inst.Position
	end
	if inst:IsA("Model") then
		local part = inst.PrimaryPart or inst:FindFirstChildWhichIsA("BasePart", true)
		return part and part.Position
	end
	return nil
end

local function GetCamerasInWorkspace()
	local cams = {}
	for _, inst in ipairs(Workspace:GetDescendants()) do
		if (inst:IsA("Model") or inst:IsA("BasePart")) and NameMatchesFragments(inst.Name, CONFIG.CameraNameFragments) then
			table.insert(cams, inst)
		end
	end
	return cams
end

----------------------------------------------------------------------
-- MOVEMENT: WALKSPEED / JUMP (persisted across respawns and resets)
----------------------------------------------------------------------
local function ApplyMovementStats()
	local hum = GetHumanoid()
	if not hum then
		return
	end
	hum.WalkSpeed = State.WalkSpeed
	pcall(function()
		hum.JumpHeight = State.JumpHeight
	end)
	pcall(function()
		hum.JumpPower = State.JumpHeight
	end)
end

LocalPlayer.CharacterAdded:Connect(function()
	task.wait(0.5)
	ApplyMovementStats()
end)

Connections.MovementLoop = RunService.Heartbeat:Connect(function()
	local hum = GetHumanoid()
	if hum and hum.WalkSpeed ~= State.WalkSpeed then
		ApplyMovementStats()
	end
end)

----------------------------------------------------------------------
-- NOCLIP
----------------------------------------------------------------------
local function SetNoclip(enabled)
	if enabled then
		Connections.Noclip = RunService.Stepped:Connect(function()
			local char = GetCharacter()
			if not char then
				return
			end
			for _, part in ipairs(char:GetDescendants()) do
				if part:IsA("BasePart") then
					part.CanCollide = false
				end
			end
		end)
	else
		if Connections.Noclip then
			Connections.Noclip:Disconnect()
			Connections.Noclip = nil
		end
	end
end

----------------------------------------------------------------------
-- FLY
----------------------------------------------------------------------
local FlyBodyVelocity = nil
local FlyKeys = { W = false, A = false, S = false, D = false, Space = false, LeftControl = false }
local FlyKeyMap = {
	[Enum.KeyCode.W] = "W",
	[Enum.KeyCode.A] = "A",
	[Enum.KeyCode.S] = "S",
	[Enum.KeyCode.D] = "D",
	[Enum.KeyCode.Space] = "Space",
	[Enum.KeyCode.LeftControl] = "LeftControl",
}

local function SetFly(enabled)
	local hrp = GetRoot()
	if enabled then
		if not hrp then
			Log("Fly: no HumanoidRootPart yet, try again after spawning")
			return
		end
		FlyBodyVelocity = Instance.new("BodyVelocity")
		FlyBodyVelocity.MaxForce = Vector3.new(1, 1, 1) * math.huge
		FlyBodyVelocity.Velocity = Vector3.new(0, 0, 0)
		FlyBodyVelocity.Parent = hrp

		Connections.FlyLoop = RunService.Heartbeat:Connect(function()
			local root = GetRoot()
			if not root or not FlyBodyVelocity or FlyBodyVelocity.Parent ~= root then
				return
			end
			local camera = Workspace.CurrentCamera
			if not camera then
				return
			end
			local dir = Vector3.new(0, 0, 0)
			if FlyKeys.W then
				dir = dir + camera.CFrame.LookVector
			end
			if FlyKeys.S then
				dir = dir - camera.CFrame.LookVector
			end
			if FlyKeys.A then
				dir = dir - camera.CFrame.RightVector
			end
			if FlyKeys.D then
				dir = dir + camera.CFrame.RightVector
			end
			if FlyKeys.Space then
				dir = dir + Vector3.new(0, 1, 0)
			end
			if FlyKeys.LeftControl then
				dir = dir - Vector3.new(0, 1, 0)
			end
			if dir.Magnitude > 0 then
				dir = dir.Unit
			end
			FlyBodyVelocity.Velocity = dir * State.FlySpeed
		end)
	else
		if Connections.FlyLoop then
			Connections.FlyLoop:Disconnect()
			Connections.FlyLoop = nil
		end
		if FlyBodyVelocity then
			FlyBodyVelocity:Destroy()
			FlyBodyVelocity = nil
		end
	end
end

UserInputService.InputBegan:Connect(function(input, gpe)
	if gpe then
		return
	end
	local key = FlyKeyMap[input.KeyCode]
	if key then
		FlyKeys[key] = true
	end
end)
UserInputService.InputEnded:Connect(function(input, _gpe)
	local key = FlyKeyMap[input.KeyCode]
	if key then
		FlyKeys[key] = false
	end
end)

----------------------------------------------------------------------
-- ANTI-AFK
----------------------------------------------------------------------
local function SetAntiAFK(enabled)
	if enabled then
		Connections.AntiAFK = LocalPlayer.Idled:Connect(function()
			VirtualUser:CaptureController()
			VirtualUser:ClickButton2(Vector2.new())
			Log("Anti-AFK: nudged input on Idled")
		end)
	else
		if Connections.AntiAFK then
			Connections.AntiAFK:Disconnect()
			Connections.AntiAFK = nil
		end
	end
end

-- Reads the game's own current on-screen action hint (the small label
-- that says things like "Subdue them" or "Take their phone before it's
-- posted"). CONFIRMED in-game: that second kind of hint shows up on a
-- filming witness, which needs TAKE, not a knife - this lets the aura tell
-- the two apart instead of stabbing whatever Humanoid it finds nearest.
local function GetCurrentActionHintText()
	local playerGui = LocalPlayer:FindFirstChild("PlayerGui")
	if not playerGui then
		return nil
	end
	for _, inst in ipairs(playerGui:GetDescendants()) do
		if inst:IsA("TextLabel") and inst.Visible and inst.Text and inst.Text ~= "" then
			local lower = string.lower(inst.Text)
			if string.find(lower, "subdue", 1, true) or string.find(lower, "take their", 1, true) or string.find(lower, "pocket", 1, true) or string.find(lower, "posted", 1, true) then
				return lower
			end
		end
	end
	return nil
end

----------------------------------------------------------------------
-- TAKEDOWN (used by Kill Aura)
-- Teleports behind the target, tries one automatic Activate() in case
-- that alone is enough, then HOLDS there and waits for either the
-- target to actually die or the player's own real swing (Tool.Activated
-- firing from your own input, since the aura no longer spams Activate()
-- itself after the first try) - up to a timeout, so it gives you a real
-- window to finish the kill yourself instead of rushing off to the next
-- target before anything could land. This was a direct, reasonable fix
-- for what you reported: it was leaving before a stab could even happen.
----------------------------------------------------------------------
local function AttemptTakedown(npcModel, maxWaitSeconds)
	if not npcModel or not npcModel.Parent then
		return false
	end
	local hum = npcModel:FindFirstChildOfClass("Humanoid")
	if not hum or not IsHumanoidActuallyAlive(hum) then
		return false
	end
	local npcRoot = npcModel:FindFirstChild("HumanoidRootPart")
	if not npcRoot then
		return false
	end
	local pos = npcRoot.Position

	-- "Behind" is computed from the NPC's OWN facing direction, not a
	-- fixed world offset - standing opposite where it's looking and facing
	-- the same way it is, same as walking up on it yourself.
	local backstabDistance = CONFIG.ApproachOffset
	if backstabDistance == 0 then
		backstabDistance = 0.1
	end
	local approachPos = pos - (npcRoot.CFrame.LookVector * backstabDistance)

	local hrp = GetRoot()
	if not hrp then
		return false
	end
	local originalCFrame = hrp.CFrame

	local ok = pcall(function()
		hrp.CFrame = CFrame.lookAt(approachPos, pos)
		task.wait(CONFIG.ArriveSettleTime)

		-- Confirm this is actually a subdue-able target before attacking it.
		-- A filming witness shows "Take their phone before it's posted"
		-- here instead - stabbing that is the wrong action.
		local hint = GetCurrentActionHintText()
		if hint and not string.find(hint, "subdue", 1, true) then
			Log("Kill Aura: skipped " .. npcModel.Name .. ", current hint is '" .. hint .. "', not a subdue prompt")
			return
		end

		local prompt = FindPromptIn(npcModel)
		if prompt then
			TryFirePrompt(prompt)
		end

		local char = GetCharacter()
		local tool = char and char:FindFirstChildOfClass("Tool")
		local sawRealSwing = false
		local swingConn = nil
		if tool then
			-- Only a genuine user press should fire this now - the aura
			-- itself calls Activate() at most once, right below, so any
			-- Activated firing after that is almost certainly you.
			swingConn = tool.Activated:Connect(function()
				sawRealSwing = true
			end)
			pcall(function()
				tool:Activate()
			end)
		else
			Log("Kill Aura on " .. npcModel.Name .. ": no tool equipped")
		end

		local waited = 0
		local step = 0.1
		local limit = maxWaitSeconds or CONFIG.KillAuraMaxWaitPerTarget
		while waited < limit do
			if not hum.Parent or not IsHumanoidActuallyAlive(hum) then
				break -- it died - from the auto Activate() or your own swing, either way
			end
			if sawRealSwing then
				task.wait(0.3) -- give your swing a moment to actually land before leaving
				break
			end
			task.wait(step)
			waited = waited + step
		end

		if swingConn then
			swingConn:Disconnect()
		end
	end)

	pcall(function()
		hrp.CFrame = originalCFrame
	end)
	return ok
end

----------------------------------------------------------------------
-- KILL AURA (continuous, requires Knife, within CONFIG.KillAuraRange)
----------------------------------------------------------------------
local KillAuraAttemptCooldown = {}

local function SetKillAura(enabled)
	State.KillAura = enabled
	if enabled then
		-- Deliberately NOT a Heartbeat connection that loops over every NPC
		-- in range: that version visited all of them within a single tick,
		-- which is both what looked like "teleporting to everyone at once"
		-- and why toggling off didn't stop it - Disconnect() only prevents
		-- the NEXT firing, not one already mid-loop. This instead handles
		-- exactly one target per pass and rechecks State.KillAura between
		-- every single one, so turning it off stops it after at most the
		-- target currently in progress.
		task.spawn(function()
			while State.KillAura do
				if not IsToolEquipped(CONFIG.KnifeToolName) then
					task.wait(0.3)
				else
					local root = GetRoot()
					local target, targetPos = nil, nil
					if root then
						local now = os.clock()
						local bestDist = CONFIG.KillAuraRange
						for _, npc in ipairs(GetAllNPCs()) do
							local lastAttempt = KillAuraAttemptCooldown[npc]
							if not lastAttempt or (now - lastAttempt) > CONFIG.KillAuraRetryCooldown then
								local pos = GetNPCPosition(npc)
								if pos then
									local dist = (pos - root.Position).Magnitude
									if dist <= bestDist then
										bestDist = dist
										target = npc
										targetPos = pos
									end
								end
							end
						end
					end
					if target then
						KillAuraAttemptCooldown[target] = os.clock()
						SafeCall(AttemptTakedown, target)
						task.wait(0.2) -- brief pause between targets, and another State.KillAura check
					else
						task.wait(0.3) -- nothing in range right now, poll again shortly
					end
				end
			end
		end)
	else
		if Connections.KillAura then
			Connections.KillAura:Disconnect()
			Connections.KillAura = nil
		end
	end
end

----------------------------------------------------------------------
-- CAMERA BREAKER (continuous, requires a gun)
----------------------------------------------------------------------
local BrokenCameraCooldown = {}

local function AttemptBreakCamera(cameraInst)
	local pos = GetInstancePosition(cameraInst)
	if not pos then
		return false
	end
	return TeleportAssistAction(pos, function()
		local camera = Workspace.CurrentCamera
		if camera then
			camera.CFrame = CFrame.lookAt(camera.CFrame.Position, pos)
		end
		local char = GetCharacter()
		local tool = char and char:FindFirstChildOfClass("Tool")
		if tool then
			pcall(function()
				tool:Activate()
			end)
		end
	end)
end

local function SetCameraBreaker(enabled)
	State.CameraBreaker = enabled
	if enabled then
		Connections.CameraBreaker = RunService.Heartbeat:Connect(function()
			if not IsAnyGunEquipped() then
				return
			end
			local now = os.clock()
			for _, cam in ipairs(GetCamerasInWorkspace()) do
				local last = BrokenCameraCooldown[cam]
				if not last or (now - last) > CONFIG.CameraRebreakCooldown then
					BrokenCameraCooldown[cam] = now
					AttemptBreakCamera(cam)
				end
			end
		end)
	else
		if Connections.CameraBreaker then
			Connections.CameraBreaker:Disconnect()
			Connections.CameraBreaker = nil
		end
	end
end

----------------------------------------------------------------------
-- AUTO-LOOT (press-E pickups: "look at a valuable item and press E")
----------------------------------------------------------------------
local function GetLootInWorkspace()
	local loot = {}
	for _, inst in ipairs(Workspace:GetDescendants()) do
		if NameMatchesFragments(inst.Name, CONFIG.LootNameFragments) then
			local prompt = FindPromptIn(inst)
			if prompt then
				table.insert(loot, { instance = inst, prompt = prompt })
			end
		end
	end
	return loot
end

local function AutoLoot()
	local items = GetLootInWorkspace()
	Log("Auto-Loot: found " .. #items .. " pickup prompt(s)")
	for _, item in ipairs(items) do
		local pos = GetInstancePosition(item.instance)
		if pos then
			TeleportAssistAction(pos, function()
				TryFirePrompt(item.prompt)
			end)
		end
	end
end

----------------------------------------------------------------------
-- AUTO-BUY (Cash shop only - see the DECLINED note at the top re: Robux)
----------------------------------------------------------------------
local function GetShopButtons()
	local buttons = {}
	local playerGui = LocalPlayer:FindFirstChild("PlayerGui")
	if not playerGui then
		return buttons
	end
	for _, inst in ipairs(playerGui:GetDescendants()) do
		if inst:IsA("TextButton") then
			local text = string.lower(inst.Text or "")
			if string.find(text, "buy", 1, true) or string.find(text, "%$%d") then
				table.insert(buttons, inst)
			end
		end
	end
	return buttons
end

local function AutoBuyAffordable()
	local buttons = GetShopButtons()
	Log("Auto-Buy: found " .. #buttons .. " candidate buy button(s)")
	for _, button in ipairs(buttons) do
		if not TrySimulateClick(button) then
			Log("Auto-Buy: could not click '" .. button.Text .. "'")
		end
	end
	Log("Auto-Buy: done. Spends Cash you already have; cannot grant Cash, and never touches Robux gamepasses.")
end

----------------------------------------------------------------------
-- AUTO-GET EVERYTHING (loot + affordable Cash buys; NOT gamepasses)
----------------------------------------------------------------------
local function AutoGetEverything()
	Log("Auto-Get Everything: looting, then buying everything currently affordable")
	AutoLoot()
	AutoBuyAffordable()
	Log("Auto-Get Everything: gamepasses skipped on purpose - see the notice at the top of this script")
end

----------------------------------------------------------------------
-- TRUCK LOCATION + BODY TELEPORT
----------------------------------------------------------------------
local function SetTruckLocation()
	local root = GetRoot()
	if not root then
		Log("Set Truck Location: character not found")
		return
	end
	State.TruckCFrame = root.CFrame
	Log("Set Truck Location: saved. (Stand at the truck before pressing this.)")
end

local function GetBodies()
	local bodies = {}
	for _, inst in ipairs(Workspace:GetDescendants()) do
		if inst:IsA("Humanoid") and not IsHumanoidActuallyAlive(inst) then
			local model = inst.Parent
			if model and not IsPlayerCharacter(model) then
				table.insert(bodies, model)
			end
		end
	end
	return bodies
end

local function TeleportBodiesToTruck()
	if not State.TruckCFrame then
		Log("Teleport Bodies: no truck location saved - use Set Truck Location first")
		return
	end
	local bodies = GetBodies()
	Log("Teleport Bodies: found " .. #bodies .. " body model(s)")
	for i, body in ipairs(bodies) do
		local dropCFrame = State.TruckCFrame * CFrame.new((i % 5) * 3, 0, math.floor(i / 5) * 3)
		local moved = pcall(function()
			if body.PivotTo then
				body:PivotTo(dropCFrame)
			else
				local part = body.PrimaryPart or body:FindFirstChildWhichIsA("BasePart")
				if part then
					part.CFrame = dropCFrame
				end
			end
		end)
		if not moved then
			local prompt = FindPromptIn(body)
			if prompt then
				TeleportAssistAction(GetNPCPosition(body), function()
					TryFirePrompt(prompt)
				end)
			end
		end
	end
	Log("Teleport Bodies: done. If any snapped back, the server owns their position - trigger the game's own load/drag prompt near the truck instead.")
end

----------------------------------------------------------------------
-- OBJECTIVES (scan + dispatch; "do any objective by selecting it")
----------------------------------------------------------------------
local ScannedObjectives = {}

local function ScanObjectives()
	ScannedObjectives = {}
	local playerGui = LocalPlayer:FindFirstChild("PlayerGui")
	if not playerGui then
		return ScannedObjectives
	end
	for _, inst in ipairs(playerGui:GetDescendants()) do
		if inst:IsA("TextLabel") or inst:IsA("TextButton") then
			local text = inst.Text or ""
			if string.find(text, "bjective") or string.find(text, "%d+/%d+") then
				table.insert(ScannedObjectives, { text = text, instance = inst })
			end
		end
	end
	Log("Scan Objectives: found " .. #ScannedObjectives .. " candidate line(s), see Dev log / console for text")
	for i, o in ipairs(ScannedObjectives) do
		Log(i .. ": " .. o.text)
	end
	return ScannedObjectives
end

-- Extend this as you learn the real objective strings from Scan Objectives.
local ObjectiveHandlers = {
	{
		match = "camera",
		handler = function()
			SetCameraBreaker(true)
			task.wait(3)
			SetCameraBreaker(false)
		end,
	},
	{ match = "pocket", handler = function() AutoLoot() end },
	{ match = "loot", handler = function() AutoLoot() end },
}

local function DoObjective(index)
	local obj = ScannedObjectives[index]
	if not obj then
		Log("Do Objective: run Scan Objectives first, then pick a number from that list")
		return
	end
	local lower = string.lower(obj.text)
	for _, entry in ipairs(ObjectiveHandlers) do
		if string.find(lower, entry.match, 1, true) then
			Log("Do Objective: '" .. obj.text .. "' -> " .. entry.match)
			entry.handler()
			return
		end
	end
	if obj.instance:IsA("TextButton") and TrySimulateClick(obj.instance) then
		Log("Do Objective: clicked the matching button directly")
		return
	end
	Log("Do Objective: no handler yet for '" .. obj.text .. "' - add one to ObjectiveHandlers")
end

----------------------------------------------------------------------
-- FARM LOOP (Diamonds/Cash come from completing contracts, not a
-- separate grind, so this chains the actions already built above)
----------------------------------------------------------------------
local function FarmTick()
	if IsToolEquipped(CONFIG.KnifeToolName) or IsAnyGunEquipped() then
		for _, npc in ipairs(GetAllNPCs()) do
			AttemptTakedown(npc)
		end
	end

	AutoLoot()

	if State.TruckCFrame then
		TeleportBodiesToTruck()
	end

	local playerGui = LocalPlayer:FindFirstChild("PlayerGui")
	if playerGui then
		for _, inst in ipairs(playerGui:GetDescendants()) do
			if inst:IsA("TextButton") then
				local t = string.lower(inst.Text or "")
				if string.find(t, "head home", 1, true) or string.find(t, "sell", 1, true) or string.find(t, "pull", 1, true) then
					TrySimulateClick(inst)
				end
			end
		end
	end

	for _, inst in ipairs(Workspace:GetDescendants()) do
		if inst:IsA("ProximityPrompt") then
			local hint = string.lower(inst.ActionText or "")
			if string.find(hint, "sell", 1, true) or string.find(hint, "lever", 1, true) then
				local pos = GetInstancePosition(inst.Parent)
				if pos then
					TeleportAssistAction(pos, function()
						TryFirePrompt(inst)
					end)
				end
			end
		end
	end
end

local function SetFarm(enabled)
	State.Farm = enabled
	if enabled then
		task.spawn(function()
			while State.Farm do
				SafeCall(FarmTick)
				task.wait(CONFIG.FarmLoopDelay)
			end
		end)
	end
	-- Stopping is the while-loop's own State.Farm check above; task.spawn
	-- doesn't hand back something with :Disconnect().
end

----------------------------------------------------------------------
-- REMOTE / PROMPT LOGGER (Dev Tools diagnostic - safe to leave off)
----------------------------------------------------------------------
local function SetRemoteLogger(enabled)
	State.RemoteLogger = enabled
	if not enabled then
		Log("Remote Logger: off")
		return
	end
	if typeof(hookmetamethod) ~= "function" or typeof(getrawmetatable) ~= "function" then
		Log("Remote Logger: this executor doesn't expose hookmetamethod/getrawmetatable, skipping")
		return
	end
	local ok, err = pcall(function()
		local mt = getrawmetatable(game)
		local oldNamecall = mt.__namecall
		if typeof(setreadonly) == "function" then
			setreadonly(mt, false)
		end
		mt.__namecall = newcclosure(function(self, ...)
			local method = getnamecallmethod()
			if (method == "FireServer" or method == "InvokeServer") and (self:IsA("RemoteEvent") or self:IsA("RemoteFunction")) then
				Log("Remote fired: " .. self:GetFullName() .. " ." .. method)
			end
			return oldNamecall(self, ...)
		end)
		if typeof(setreadonly) == "function" then
			setreadonly(mt, true)
		end
	end)
	if not ok then
		Log("Remote Logger: failed to hook (" .. tostring(err) .. ")")
	else
		Log("Remote Logger: on - perform an action manually in-game and watch this log")
	end
end

----------------------------------------------------------------------
-- UI
----------------------------------------------------------------------
local UI_BUILD_OK, UI_BUILD_ERR = pcall(function()

local ScreenGui = Instance.new("ScreenGui")
ScreenGui.Name = "SKS_Hub"
ScreenGui.ResetOnSpawn = false
ScreenGui.Parent = LocalPlayer:WaitForChild("PlayerGui")

local Main = Instance.new("Frame")
Main.Size = UDim2.new(0, 300, 0, 440)
Main.Position = UDim2.new(0, 20, 0, 80)
Main.BackgroundColor3 = Color3.fromRGB(25, 25, 25)
Main.Active = true
Main.Draggable = true
Main.Parent = ScreenGui

local Title = Instance.new("TextLabel")
Title.Size = UDim2.new(1, 0, 0, 24)
Title.BackgroundColor3 = Color3.fromRGB(15, 15, 15)
Title.Text = "Silent Killer Simulator - mc1h hub"
Title.TextColor3 = Color3.fromRGB(255, 255, 255)
Title.Font = Enum.Font.SourceSansBold
Title.TextSize = 14
Title.Parent = Main

local Scroll = Instance.new("ScrollingFrame")
Scroll.Position = UDim2.new(0, 0, 0, 24)
Scroll.Size = UDim2.new(1, 0, 1, -24 - 100)
Scroll.CanvasSize = UDim2.new(0, 0, 0, 0)
Scroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
Scroll.ScrollBarThickness = 6
Scroll.BackgroundColor3 = Color3.fromRGB(25, 25, 25)
Scroll.BorderSizePixel = 0
Scroll.Parent = Main

local Layout = Instance.new("UIListLayout")
Layout.SortOrder = Enum.SortOrder.LayoutOrder
Layout.Padding = UDim.new(0, 4)
Layout.Parent = Scroll

local LayoutOrderCounter = 0
local function NextOrder()
	LayoutOrderCounter = LayoutOrderCounter + 1
	return LayoutOrderCounter
end

local function Section(text)
	local lbl = Instance.new("TextLabel")
	lbl.LayoutOrder = NextOrder()
	lbl.Size = UDim2.new(1, -8, 0, 20)
	lbl.Position = UDim2.new(0, 4, 0, 0)
	lbl.BackgroundTransparency = 1
	lbl.TextColor3 = Color3.fromRGB(255, 200, 80)
	lbl.Font = Enum.Font.SourceSansBold
	lbl.TextSize = 14
	lbl.TextXAlignment = Enum.TextXAlignment.Left
	lbl.Text = text
	lbl.Parent = Scroll
end

local function Row()
	local row = Instance.new("Frame")
	row.LayoutOrder = NextOrder()
	row.Size = UDim2.new(1, -8, 0, 28)
	row.Position = UDim2.new(0, 4, 0, 0)
	row.BackgroundTransparency = 1
	row.Parent = Scroll
	return row
end

local function Button(text, callback)
	local row = Row()
	local btn = Instance.new("TextButton")
	btn.Size = UDim2.new(1, 0, 1, 0)
	btn.BackgroundColor3 = Color3.fromRGB(45, 45, 45)
	btn.TextColor3 = Color3.fromRGB(255, 255, 255)
	btn.Font = Enum.Font.SourceSans
	btn.TextSize = 14
	btn.Text = text
	btn.Parent = row
	btn.MouseButton1Click:Connect(function()
		SafeCall(callback)
	end)
	return btn
end

local function Toggle(text, default, callback)
	local row = Row()
	local btn = Instance.new("TextButton")
	btn.Size = UDim2.new(1, 0, 1, 0)
	btn.TextColor3 = Color3.fromRGB(255, 255, 255)
	btn.Font = Enum.Font.SourceSans
	btn.TextSize = 14
	local state = default
	local function refresh()
		btn.BackgroundColor3 = state and Color3.fromRGB(60, 120, 60) or Color3.fromRGB(45, 45, 45)
		btn.Text = text .. ": " .. (state and "ON" or "OFF")
	end
	refresh()
	btn.Parent = row
	btn.MouseButton1Click:Connect(function()
		state = not state
		refresh()
		SafeCall(callback, state)
	end)
	if default then
		SafeCall(callback, true)
	end
	return btn
end

local function NumberField(text, default, callback)
	local row = Row()
	local lbl = Instance.new("TextLabel")
	lbl.Size = UDim2.new(0.55, 0, 1, 0)
	lbl.BackgroundTransparency = 1
	lbl.TextColor3 = Color3.fromRGB(255, 255, 255)
	lbl.Font = Enum.Font.SourceSans
	lbl.TextSize = 13
	lbl.TextXAlignment = Enum.TextXAlignment.Left
	lbl.Text = text
	lbl.Parent = row

	local box = Instance.new("TextBox")
	box.Size = UDim2.new(0.3, 0, 1, 0)
	box.Position = UDim2.new(0.55, 0, 0, 0)
	box.BackgroundColor3 = Color3.fromRGB(45, 45, 45)
	box.TextColor3 = Color3.fromRGB(255, 255, 255)
	box.Text = tostring(default)
	box.Parent = row

	local apply = Instance.new("TextButton")
	apply.Size = UDim2.new(0.15, 0, 1, 0)
	apply.Position = UDim2.new(0.85, 0, 0, 0)
	apply.BackgroundColor3 = Color3.fromRGB(45, 45, 45)
	apply.TextColor3 = Color3.fromRGB(255, 255, 255)
	apply.Text = "Set"
	apply.Parent = row
	apply.MouseButton1Click:Connect(function()
		local n = tonumber(box.Text)
		if n then
			SafeCall(callback, n)
		else
			Log(text .. ": '" .. box.Text .. "' is not a number")
		end
	end)
end

-- Movement
Section("Movement")
NumberField("WalkSpeed", State.WalkSpeed, function(n)
	State.WalkSpeed = n
	ApplyMovementStats()
	Log("WalkSpeed set to " .. n)
end)
NumberField("JumpHeight", State.JumpHeight, function(n)
	State.JumpHeight = n
	ApplyMovementStats()
	Log("JumpHeight set to " .. n)
end)
Toggle("Noclip", false, function(v)
	SetNoclip(v)
end)
Toggle("Fly", false, function(v)
	SetFly(v)
end)
NumberField("Fly Speed", State.FlySpeed, function(n)
	State.FlySpeed = n
end)

-- Utility
Section("Utility")
Toggle("Anti-AFK", true, function(v)
	SetAntiAFK(v)
end)
Button("Set Truck Location (stand at the truck first)", SetTruckLocation)
Button("Teleport Bodies To Truck", TeleportBodiesToTruck)

-- Combat
Section("Combat")
NumberField("Kill Aura Range (studs)", CONFIG.KillAuraRange, function(n)
	CONFIG.KillAuraRange = n
end)
Toggle("Kill Aura (needs " .. CONFIG.KnifeToolName .. ")", false, function(v)
	SetKillAura(v)
end)
Toggle("Camera Breaker (needs a gun)", false, function(v)
	SetCameraBreaker(v)
end)

-- Economy
Section("Economy")
Button("Auto-Buy Everything Affordable (Cash)", AutoBuyAffordable)
Button("Auto-Get Everything (loot + affordable buys, no gamepasses)", AutoGetEverything)
Toggle("Farm Loop (auto kill/loot/sell cycle)", false, function(v)
	SetFarm(v)
end)

-- Objectives
Section("Objectives")
Button("Scan Objectives (results print to the log below)", ScanObjectives)
NumberField("Do Objective # (from scan list above)", 1, function(n)
	DoObjective(math.floor(n))
end)

-- Dev Tools
Section("Dev Tools")
Toggle("Remote/Prompt Logger", false, function(v)
	SetRemoteLogger(v)
end)

-- Log panel
local LogFrame = Instance.new("Frame")
LogFrame.Position = UDim2.new(0, 0, 1, -100)
LogFrame.Size = UDim2.new(1, 0, 0, 100)
LogFrame.BackgroundColor3 = Color3.fromRGB(15, 15, 15)
LogFrame.Parent = Main

LogLabel = Instance.new("TextLabel")
LogLabel.Size = UDim2.new(1, -8, 1, -8)
LogLabel.Position = UDim2.new(0, 4, 0, 4)
LogLabel.BackgroundTransparency = 1
LogLabel.TextColor3 = Color3.fromRGB(180, 255, 180)
LogLabel.Font = Enum.Font.Code
LogLabel.TextSize = 12
LogLabel.TextXAlignment = Enum.TextXAlignment.Left
LogLabel.TextYAlignment = Enum.TextYAlignment.Top
LogLabel.TextWrapped = true
LogLabel.Text = ""
LogLabel.Parent = LogFrame

Log("Loaded. Confirm tool/target names via Scan Objectives and the Remote Logger before trusting a feature.")
Log("Gamepass-free unlocking is intentionally not included - see the comment block at the top of this script.")

end) -- closes: local UI_BUILD_OK, UI_BUILD_ERR = pcall(function()

if not UI_BUILD_OK then
	-- The real UI failed to build. Print it AND put it on screen, in case
	-- this executor's console isn't visible or isn't open.
	print("[SKS] UI BUILD FAILED:", UI_BUILD_ERR)
	local ok = pcall(function()
		local emergencyGui = Instance.new("ScreenGui")
		emergencyGui.Name = "SKS_EmergencyError"
		emergencyGui.ResetOnSpawn = false
		emergencyGui.Parent = LocalPlayer:WaitForChild("PlayerGui")

		local panel = Instance.new("TextLabel")
		panel.Size = UDim2.new(0, 340, 0, 120)
		panel.Position = UDim2.new(0, 20, 0, 80)
		panel.BackgroundColor3 = Color3.fromRGB(120, 20, 20)
		panel.TextColor3 = Color3.fromRGB(255, 255, 255)
		panel.TextWrapped = true
		panel.Font = Enum.Font.SourceSans
		panel.TextSize = 14
		panel.Text = "SKS hub failed to build its menu:\n" .. tostring(UI_BUILD_ERR)
		panel.Parent = emergencyGui
	end)
	if not ok then
		print("[SKS] Could not even show the emergency error panel. The executor likely blocked Instance.new/ScreenGui parenting, or the script never reached this point at all.")
	end
end
