-- JumpAssist (LocalScript) - ONE file: jump button look + auto jump
-- (replaces running JumpVisual and AutoJump separately; use it for your OWN game)
--
-- 1) LOOK of Roblox's EXISTING mobile JumpButton (visual only, no new GUI):
--    * hold that started on the ground: unpressed look while airborne,
--      normal pressed look again once you land (still holding)
--    * press that STARTS in the air (air jump / double jump): normal pressed
--      look only for a short moment (AIR_PRESS_PRESSED_SECONDS), then the same
--      rule: unpressed while still airborne, pressed again on landing
--    * releasing always restores the unpressed look at once
--    The pressed look is learned from Roblox's own button on the first press,
--    so no asset ids or sprite offsets are hardcoded.
--
-- 2) AUTO JUMP: on every landing it sets Humanoid.Jump = true (the game's own
--    jump rules, power and cooldowns still apply).
--      AUTO_JUMP_MODE = "hold"   -> keeps jumping on landing while the jump button
--                                   (touch) or Space is held down
--      AUTO_JUMP_MODE = "always" -> keeps jumping on landing without holding anything
--    It does nothing while airborne, dead, seated or typing in a text box.
--
-- Change things while playing (e.g. from your own UI or console):
--    _G.JumpAssist.ToggleAutoJump()       _G.JumpAssist.SetAutoJump(false)
--    _G.JumpAssist.SetAutoJumpMode("always")   _G.JumpAssist.SetVisual(false)
--
-- If your game uses a custom character controller that ignores Humanoid.Jump,
-- keep JUMP_METHOD = "auto" (default): when the character does not leave the
-- ground after a jump try, it moves on by itself to Humanoid:ChangeState and then
-- to a Space key tap (the key tap needs VirtualInputManager, i.e. an executor).

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local GuiService = game:GetService("GuiService")

local VirtualInputManager = nil
pcall(function()
	VirtualInputManager = game:GetService("VirtualInputManager")
end)

local player = Players.LocalPlayer
local playerGui = player:WaitForChild("PlayerGui")

-- Running the script twice replaces the old copy instead of stacking two.
-- Also shuts down the older separate JumpVisual / AutoJump scripts if they are running.
for _, cleanupName in ipairs({ "JumpAssistCleanup", "JumpVisualCleanup", "AutoJumpCleanup" }) do
	if _G[cleanupName] then
		pcall(_G[cleanupName])
	end
end

-- ===== settings =====
local ENABLE_JUMP_VISUAL = true   -- the jump button look (part 1)

local AUTO_JUMP_ENABLED = true    -- auto jump (part 2)
local AUTO_JUMP_MODE = "always"     -- "hold" or "always"
local AUTO_JUMP_MIN_INTERVAL = 0.1 -- seconds between auto jumps (safety limit)

-- How the jump is triggered on landing:
--   "humanoid" -> Humanoid.Jump = true (default Roblox controls)
--   "state"    -> Humanoid:ChangeState(Jumping)
--   "key"      -> taps the Space key through VirtualInputManager (for games whose own
--                 controller only reacts to a fresh key press; touch use, needs executor)
--   "tap"      -> sends a real virtual touch (down + up) on the game's jump button, so the
--                 game sees a fresh press while your finger keeps holding (needs an executor
--                 whose VirtualInputManager supports SendTouchEvent). Also sets Humanoid.Jump.
--   "auto"     -> starts with "humanoid" and goes on to the next method by itself
--                 when the character does not leave the ground
local JUMP_METHOD = "tap"

-- "tap" method: where the virtual touch lands relative to the jump button centre, in pixels.
-- Leave at 0, 0; nudge it only if debug shows the taps miss the button.
local TAP_OFFSET = Vector2.new(0, 0)

-- How long the virtual touch stays down, in seconds. In the logs the character started
-- jumping about 0.03-0.04 s after the virtual touch was RELEASED, so a shorter touch makes
-- the jump come sooner. 0.02 is about one or two frames; raise it if the game stops
-- reacting to the tap.
local TAP_HOLD_SECONDS = 0.01
local AUTO_FALLBACK_AFTER = 3 -- failed tries in a row before "auto" tries the next method

-- How long (seconds) the character must stay on the ground after landing before the
-- auto jump fires. Gives the game's landing animation / Landed state time to show,
-- so you do not look like you are jumping from mid-air. 0 = jump on the very first
-- grounded frame. In the logs a press about 0.05 s after landing or earlier was ignored by
-- the game, so stay at 0.06 or more; raise it if some jumps do not happen.
local AUTO_JUMP_LANDING_DELAY = 0.04

-- One jump try (one tap) per landing. With false, the script repeats the try every
-- AUTO_JUMP_MIN_INTERVAL seconds until the character leaves the ground, which can be
-- several taps for a single landing. With true, if a try does not make the character
-- leave the ground, it tries once more after AUTO_JUMP_RETRY_AFTER seconds.
local AUTO_JUMP_ONCE_PER_LANDING = true
local AUTO_JUMP_RETRY_AFTER = 0.4

-- Extra GUI objects (matched by name, any case) that count as "holding jump" while
-- touched. Use this when your game has its own jump button instead of Roblox's.
local EXTRA_JUMP_BUTTON_NAMES = { "JumpButton", "Jump" }

-- How long (seconds) a press that STARTS in mid-air (e.g. a double jump) keeps the
-- normal pressed look. After that, holding in the air shows the unpressed look
-- until you land. A quick tap is pressed for its whole length. 0 = never.
local AIR_PRESS_PRESSED_SECONDS = 0.2

-- DEBUG: prints what the script sees and copies a short log to the clipboard
-- every time you let go of the jump button. Set to false when it works.
local DEBUG = false

local STEP_NAME = "JumpAssistStep"
local LOOK_PROPS = { "Image", "ImageRectOffset", "ImageRectSize", "ImageColor3", "ImageTransparency" }

-- ---------- debug helpers ----------
local logLines = {}

local function log(message)
	if not DEBUG then
		return
	end
	table.insert(logLines, string.format("%.2f %s", os.clock() % 10000, message))
	if #logLines > 150 then
		table.remove(logLines, 1)
	end
	print("[JumpAssist] " .. message)
end

local function copyLog()
	if DEBUG and typeof(setclipboard) == "function" then
		pcall(setclipboard, table.concat(logLines, "\n"))
	end
end

local function describeLook(look)
	local parts = {}
	for _, prop in ipairs(LOOK_PROPS) do
		table.insert(parts, prop .. "=" .. tostring(look[prop]))
	end
	return table.concat(parts, ", ")
end

-- ---------- button helpers ----------
local function findJumpButton()
	local gui = playerGui:FindFirstChild("TouchGui")
	if not gui then return nil end
	local ctrl = gui:FindFirstChild("TouchControlFrame")
	if not ctrl then return nil end
	return ctrl:FindFirstChild("JumpButton", true)
end

local JumpVisual = {
	button = nil,
	holding = false,
	activeInput = nil,
	idleLook = nil,    -- Roblox's unpressed look
	pressedLook = nil, -- Roblox's pressed look (learned from a real press)
	releasedAt = 0,
	lastSearch = 0,
	lastGrounded = nil,
	airPressUntil = 0,
	learnDeadline = 0,
	learnFailedLogged = false,
	sawHold = false,
	connection = nil,
	stateConn = nil,
}

local function snapshotLook(btn)
	local look = {}
	for _, prop in ipairs(LOOK_PROPS) do
		look[prop] = btn[prop]
	end
	return look
end

local function looksEqual(a, b)
	for _, prop in ipairs(LOOK_PROPS) do
		if a[prop] ~= b[prop] then
			return false
		end
	end
	return true
end

local function applyLook(btn, look)
	if not ENABLE_JUMP_VISUAL then
		return
	end
	for _, prop in ipairs(LOOK_PROPS) do
		if btn[prop] ~= look[prop] then
			btn[prop] = look[prop]
		end
	end
end

local function isPressInput(input)
	return input.UserInputType == Enum.UserInputType.Touch
		or input.UserInputType == Enum.UserInputType.MouseButton1
end

local function isCharacterGrounded()
	local character = player.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	return humanoid ~= nil
		and humanoid.Health > 0
		and humanoid.FloorMaterial ~= Enum.Material.Air
end

local function releaseHold(reason)
	local jv = JumpVisual
	local btn = jv.button
	jv.holding = false
	jv.activeInput = nil
	jv.lastGrounded = nil
	jv.airPressUntil = 0
	jv.releasedAt = os.clock()
	if jv.stateConn then
		jv.stateConn:Disconnect()
		jv.stateConn = nil
	end
	log("released (" .. tostring(reason) .. ")")

	if btn and jv.idleLook then
		-- Back to the normal unpressed look immediately...
		applyLook(btn, jv.idleLook)
		-- ...and once more next frame, in case Roblox's own release handler
		-- ran after ours.
		task.defer(function()
			if not jv.holding and jv.button == btn and jv.idleLook then
				applyLook(btn, jv.idleLook)
			end
		end)
	end
	copyLog()
end

local function logChildren(btn)
	local ok, children = pcall(function() return btn:GetChildren() end)
	if ok and children then
		local names = {}
		for _, child in ipairs(children) do
			table.insert(names, tostring(child.Name) .. ":" .. tostring(child.ClassName))
		end
		log("button children: " .. (#names > 0 and table.concat(names, ", ") or "(none)"))
	end
end

local function hookJumpButton(btn)
	local jv = JumpVisual
	if jv.connection then
		jv.connection:Disconnect()
		jv.connection = nil
	end

	jv.button = btn
	jv.holding = false
	jv.activeInput = nil
	jv.pressedLook = nil
	jv.idleLook = snapshotLook(btn)
	log("button found: " .. tostring(btn.Name) .. " (" .. tostring(btn.ClassName) .. ") idle: " .. describeLook(jv.idleLook))
	logChildren(btn)

	jv.connection = btn.InputBegan:Connect(function(input)
		if jv.button ~= btn or not isPressInput(input) then
			return
		end
		-- Already tracking a real finger? Then a second touch (e.g. our own virtual tap)
		-- must not replace it, or releasing the tap would look like releasing the hold.
		local cur = jv.activeInput
		if jv.holding and cur and cur ~= input
			and cur.UserInputState ~= Enum.UserInputState.End
			and cur.UserInputState ~= Enum.UserInputState.Cancel then
			return
		end
		if jv.stateConn then
			jv.stateConn:Disconnect()
			jv.stateConn = nil
		end
		jv.holding = true
		jv.activeInput = input
		jv.lastGrounded = nil
		jv.sawHold = false
		pcall(function()
			jv.stateConn = input:GetPropertyChangedSignal("UserInputState"):Connect(function()
				if jv.activeInput == input
					and (input.UserInputState == Enum.UserInputState.End
						or input.UserInputState == Enum.UserInputState.Cancel) then
					releaseHold("input state changed")
				end
			end)
		end)
		jv.learnFailedLogged = false
		jv.learnDeadline = os.clock() + 0.5
		local groundedAtPress = isCharacterGrounded()
		if groundedAtPress then
			jv.airPressUntil = 0
		else
			jv.airPressUntil = os.clock() + AIR_PRESS_PRESSED_SECONDS
		end
		log("press began: " .. tostring(input.UserInputType) .. " grounded=" .. tostring(groundedAtPress)
			.. " airPress=" .. tostring(not groundedAtPress and AIR_PRESS_PRESSED_SECONDS > 0))
	end)
end

local endedConn = UserInputService.InputEnded:Connect(function(input)
	local jv = JumpVisual
	if jv.holding and input == jv.activeInput then
		releaseHold("input ended")
	end
end)

-- ---------- extra "holding jump" sources ----------
local heldInputs = {}                                  -- [InputObject] = true
local hookedButtons = setmetatable({}, { __mode = "k" }) -- [GuiObject] = connection
local jumpNameSet = {}
for _, name in ipairs(EXTRA_JUMP_BUTTON_NAMES) do
	jumpNameSet[string.lower(name)] = true
end

local function tryHookExtraButton(obj)
	if hookedButtons[obj] or not obj:IsA("GuiObject") then
		return
	end
	if not jumpNameSet[string.lower(obj.Name)] then
		return
	end
	hookedButtons[obj] = obj.InputBegan:Connect(function(input)
		if isPressInput(input) then
			heldInputs[input] = true
		end
	end)
	log("extra jump button hooked: " .. obj:GetFullName())
end

for _, d in ipairs(playerGui:GetDescendants()) do
	tryHookExtraButton(d)
end
local descendantConn = playerGui.DescendantAdded:Connect(tryHookExtraButton)

local heldEndedConn = UserInputService.InputEnded:Connect(function(input)
	heldInputs[input] = nil
end)

local function isHoldingExtra()
	for input in pairs(heldInputs) do
		local st = input.UserInputState
		if st == Enum.UserInputState.End or st == Enum.UserInputState.Cancel then
			heldInputs[input] = nil
		end
	end
	return next(heldInputs) ~= nil
end

-- Runs at the very last render priority so nothing else (including Roblox's
-- own touch-control script) can redraw the button after us in the same frame.
local function stepInner()
	local jv = JumpVisual
	local btn = jv.button

	-- (Re)find the button, e.g. after respawn when Roblox rebuilds TouchGui.
	if not btn or not btn:IsDescendantOf(playerGui) then
		local now = os.clock()
		if now - jv.lastSearch >= 0.25 then
			jv.lastSearch = now
			local found = findJumpButton()
			if found then
				hookJumpButton(found)
			end
		end
		return
	end

	if jv.holding then
		local input = jv.activeInput
		local ended = input ~= nil and (
			input.UserInputState == Enum.UserInputState.End
			or input.UserInputState == Enum.UserInputState.Cancel
		)
		if ended then
			releaseHold("input state ended")
			return
		end

		if not jv.sawHold then
			jv.sawHold = true
			log("step sees the hold; pressed look known=" .. tostring(jv.pressedLook ~= nil))
		end

		-- Learn Roblox's own pressed look (it sets it when the press starts).
		if not jv.pressedLook and jv.idleLook then
			local current = snapshotLook(btn)
			if not looksEqual(current, jv.idleLook) then
				jv.pressedLook = current
				log("learned pressed look: " .. describeLook(current))
			elseif os.clock() > jv.learnDeadline and not jv.learnFailedLogged then
				jv.learnFailedLogged = true
				log("FAILED to learn pressed look. idle: " .. describeLook(jv.idleLook)
					.. " | while pressed: " .. describeLook(current))
				warn("[JumpAssist] Could not detect this JumpButton's pressed look; the button look effect stays off.")
			end
		end

		if jv.pressedLook and jv.idleLook then
			local grounded = isCharacterGrounded()
			local inAirPressWindow = os.clock() < jv.airPressUntil
			local showPressed = grounded or inAirPressWindow
			if showPressed ~= jv.lastGrounded then
				jv.lastGrounded = showPressed
				log("holding, grounded=" .. tostring(grounded) .. " airPressWindow=" .. tostring(inAirPressWindow)
					.. " -> " .. (showPressed and "PRESSED" or "unpressed"))
			end
			applyLook(btn, showPressed and jv.pressedLook or jv.idleLook)
		end
	elseif os.clock() - jv.releasedAt > 0.25 and jv.idleLook then
		-- Not touched: keep following whatever Roblox shows as "unpressed".
		for _, prop in ipairs(LOOK_PROPS) do
			if btn[prop] ~= jv.idleLook[prop] then
				jv.idleLook[prop] = btn[prop]
			end
		end
	end
end

-- ---------- auto jump ----------
local lastAutoJump = 0
local METHOD_ORDER = { "humanoid", "state", "tap", "key" }
local methodIndex = 1
local failStreak = 0
local pendingCheck = nil   -- { at = time of the first try } while we wait to see the character leave the ground
local selfSpaceUntil = 0   -- ignore Space "held" readings caused by our own key tap
local groundedSince = nil -- when the character last touched the ground (nil while airborne)
local triedThisLanding = false -- already tried to jump since the last landing

local function sendSpace(isDown)
	pcall(function()
		VirtualInputManager:SendKeyEvent(isDown, Enum.KeyCode.Space, false, game)
	end)
end

local function tapSpace()
	if not VirtualInputManager then
		return false
	end
	if UserInputService:IsKeyDown(Enum.KeyCode.Space) then
		-- Space is already down (held): release and press again so the game sees a
		-- fresh press, and the key ends up down again so the hold keeps working.
		sendSpace(false)
		task.delay(0.03, function()
			sendSpace(true)
		end)
	else
		selfSpaceUntil = os.clock() + 0.15
		sendSpace(true)
		task.delay(0.05, function()
			sendSpace(false)
		end)
	end
	return true
end

local TAP_TOUCH_ID = 77

local function jumpButtonCenter()
	local btn = JumpVisual.button
	if not btn or not btn:IsDescendantOf(playerGui) or btn.AbsoluteSize.X < 1 then
		return nil
	end
	local pos = btn.AbsolutePosition + btn.AbsoluteSize / 2
	local screenGui = btn:FindFirstAncestorWhichIsA("ScreenGui")
	if screenGui and not screenGui.IgnoreGuiInset then
		pos = pos + GuiService:GetGuiInset()
	end
	return pos + TAP_OFFSET
end

local function tapJumpButton()
	if not VirtualInputManager then
		return false
	end
	local p = jumpButtonCenter()
	if not p then
		return false
	end
	local okDown = pcall(function()
		VirtualInputManager:SendTouchEvent(TAP_TOUCH_ID, Enum.UserInputState.Begin.Value, p.X, p.Y)
	end)
	if not okDown then
		return false
	end
	log(string.format("tap at %.0f, %.0f", p.X, p.Y))
	task.delay(TAP_HOLD_SECONDS, function()
		pcall(function()
			VirtualInputManager:SendTouchEvent(TAP_TOUCH_ID, Enum.UserInputState.End.Value, p.X, p.Y)
		end)
	end)
	return true
end

local function currentMethod()
	if JUMP_METHOD == "auto" then
		return METHOD_ORDER[methodIndex]
	end
	return JUMP_METHOD
end

local function fireJump(humanoid, method)
	if method == "state" then
		humanoid:ChangeState(Enum.HumanoidStateType.Jumping)
	elseif method == "tap" then
		tapJumpButton()
		humanoid.Jump = true -- also jump directly, in case the virtual tap is ignored
	elseif method == "key" then
		if not tapSpace() then
			humanoid.Jump = true
		end
	else
		humanoid.Jump = true
	end
end

local function escalateMethod()
	local nextIndex = methodIndex + 1
	local nextMethod = METHOD_ORDER[nextIndex]
	if (nextMethod == "key" or nextMethod == "tap") and not VirtualInputManager then
		return -- no VirtualInputManager here, so a key tap is not possible
	end
	if nextMethod then
		methodIndex = nextIndex
		failStreak = 0
		log("auto jump: switching to method '" .. nextMethod .. "'")
		print("[JumpAssist] jump method -> " .. nextMethod)
	end
end

local function autoJumpStep()
	if not AUTO_JUMP_ENABLED then
		groundedSince = nil
		triedThisLanding = false
		return
	end

	local character = player.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	if not humanoid or humanoid.Health <= 0 or humanoid.Sit then
		groundedSince = nil
		triedThisLanding = false
		return
	end

	local now = os.clock()
	local grounded = humanoid.FloorMaterial ~= Enum.Material.Air
	if grounded then
		if not groundedSince then
			groundedSince = now
		end
	else
		groundedSince = nil
		triedThisLanding = false -- airborne: the next landing gets a fresh try
	end

	-- Did the last try work? Success = the character left the ground.
	if pendingCheck then
		if not grounded then
			failStreak = 0
			pendingCheck = nil
		elseif now - pendingCheck.at > 0.3 then
			failStreak = failStreak + 1
			log("jump try did not leave the ground (" .. failStreak .. ")")
			pendingCheck = nil
			if JUMP_METHOD == "auto" and failStreak >= AUTO_FALLBACK_AFTER then
				escalateMethod()
			end
		end
	end

	-- a new jump only starts when standing on something (i.e. on landing)
	if not grounded then
		return
	end

	-- let the landing show first (animation / Landed state) before jumping again
	if now - groundedSince < AUTO_JUMP_LANDING_DELAY then
		return
	end

	local spaceDown = now >= selfSpaceUntil
		and UserInputService:GetFocusedTextBox() == nil
		and UserInputService:IsKeyDown(Enum.KeyCode.Space)
	local wants = AUTO_JUMP_MODE == "always"
		or JumpVisual.holding
		or isHoldingExtra()
		or spaceDown
	if not wants then
		return
	end

	if now - lastAutoJump < AUTO_JUMP_MIN_INTERVAL then
		return
	end
	if AUTO_JUMP_ONCE_PER_LANDING and triedThisLanding and now - lastAutoJump < AUTO_JUMP_RETRY_AFTER then
		return
	end
	triedThisLanding = true
	lastAutoJump = now
	if not pendingCheck then
		pendingCheck = { at = now }
	end
	fireJump(humanoid, currentMethod())
end

-- Each part runs in its own pcall, so a problem in one can never stop the other.
local lastStepError = nil
local lastAutoJumpError = nil
local function step()
	local ok, err = pcall(stepInner)
	if not ok and tostring(err) ~= lastStepError then
		lastStepError = tostring(err)
		log("STEP ERROR: " .. lastStepError)
		warn("[JumpAssist] look error: " .. lastStepError)
	end

	local ok2, err2 = pcall(autoJumpStep)
	if not ok2 and tostring(err2) ~= lastAutoJumpError then
		lastAutoJumpError = tostring(err2)
		log("AUTO JUMP ERROR: " .. lastAutoJumpError)
		warn("[JumpAssist] auto jump error: " .. lastAutoJumpError)
	end
end

local heartbeatConn
do
	local ok, err = pcall(function()
		RunService:BindToRenderStep(STEP_NAME, Enum.RenderPriority.Last.Value, step)
	end)
	if ok then
		log("render step bound")
	else
		log("BindToRenderStep failed (" .. tostring(err) .. "), using Heartbeat instead")
		heartbeatConn = RunService.Heartbeat:Connect(step)
	end
end

-- ===== controls =====
_G.JumpAssist = {
	SetAutoJump = function(value) AUTO_JUMP_ENABLED = value and true or false end,
	ToggleAutoJump = function() AUTO_JUMP_ENABLED = not AUTO_JUMP_ENABLED return AUTO_JUMP_ENABLED end,
	SetAutoJumpMode = function(mode)
		if mode == "hold" or mode == "always" then
			AUTO_JUMP_MODE = mode
		end
	end,
	SetTapHold = function(seconds)
		if type(seconds) == "number" and seconds >= 0 then
			TAP_HOLD_SECONDS = seconds
		end
	end,
	SetLandingDelay = function(seconds)
		if type(seconds) == "number" and seconds >= 0 then
			AUTO_JUMP_LANDING_DELAY = seconds
		end
	end,
	SetJumpMethod = function(method)
		if method == "auto" or method == "humanoid" or method == "state" or method == "tap" or method == "key" then
			JUMP_METHOD = method
			methodIndex = 1
			failStreak = 0
			pendingCheck = nil
		end
	end,
	SetVisual = function(value)
		ENABLE_JUMP_VISUAL = value and true or false
		local btn, idle = JumpVisual.button, JumpVisual.idleLook
		if not ENABLE_JUMP_VISUAL and btn and idle then
			-- hand the button back to Roblox in its normal look
			for _, prop in ipairs(LOOK_PROPS) do
				pcall(function() btn[prop] = idle[prop] end)
			end
		end
	end,
}

_G.JumpAssistCleanup = function()
	pcall(function() RunService:UnbindFromRenderStep(STEP_NAME) end)
	if heartbeatConn then heartbeatConn:Disconnect() end
	if endedConn then endedConn:Disconnect() end
	if heldEndedConn then heldEndedConn:Disconnect() end
	if descendantConn then descendantConn:Disconnect() end
	for _, c in pairs(hookedButtons) do pcall(function() c:Disconnect() end) end
	if JumpVisual.connection then JumpVisual.connection:Disconnect() end
	if JumpVisual.stateConn then JumpVisual.stateConn:Disconnect() end
	local btn, idle = JumpVisual.button, JumpVisual.idleLook
	if btn and idle then pcall(applyLook, btn, idle) end
	_G.JumpAssist = nil
end

log("JumpAssist v2.4 loaded")
print("[JumpAssist] Loaded (auto jump: " .. AUTO_JUMP_MODE .. ", method: " .. JUMP_METHOD .. ", debug " .. (DEBUG and "ON" or "OFF") .. ")")
