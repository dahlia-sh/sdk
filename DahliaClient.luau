-- dahlia's report buttons and ghost playback. added by setup alongside the Dahlia module

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local player = Players.LocalPlayer

-- ghosts are animated here on the client so the server never has to move them
task.spawn(function()
	local RunService = game:GetService("RunService")
	local ghostsFolder = ReplicatedStorage:WaitForChild("DahliaGhosts", math.huge)
	local play = ghostsFolder:WaitForChild("Play", math.huge) :: RemoteEvent

	-- roblox's default r15 animations
	local ANIMATIONS = {
		idle = "rbxassetid://507766388",
		run = "rbxassetid://507767714",
		jump = "rbxassetid://507765000",
		fall = "rbxassetid://507767968",
		climb = "rbxassetid://507765644",
		swim = "rbxassetid://913384386",
	}
	local RUN_SPEED = 16
	local DEAD, ABSENT = 15, 255
	local TURN = math.pi * 2

	local ghosts = {}
	-- a start can arrive before its ghost has finished loading
	local pendingStarts = {}

	-- binary search for the last index whose value is at most `value`
	local function indexAt(list, value: number, step: number): number
		local low, high = 1, math.floor(#list / step)
		while low < high do
			local middle = (low + high + 1) // 2
			if list[(middle - 1) * step + 1] <= value then
				low = middle
			else
				high = middle - 1
			end
		end
		return low
	end

	local function remove(id)
		local ghost = ghosts[id]
		if ghost then
			ghosts[id] = nil
			ghost.rig:Destroy()
		end
	end

	local function load(id, data)
		remove(id)
		local source = data.rig
		local path = data.path
		-- the rig arrives as nil if it hasn't replicated yet
		if source == nil and type(data.rigName) == "string" then
			source = ghostsFolder:WaitForChild("Rigs"):WaitForChild(data.rigName, 10)
		end
		if typeof(source) ~= "Instance" or not source:IsA("Model") or type(path) ~= "table" or type(path.t) ~= "table" or #path.t < 2 then
			return
		end
		local rig = source:Clone()
		local alpha = data.transparency
		for _, item in rig:GetDescendants() do
			if item:IsA("BasePart") then
				item.Transparency = if item.Name == "HumanoidRootPart" then 1 else 1 - (1 - item.Transparency) * (1 - alpha)
			elseif item:IsA("Decal") then
				item.Transparency = 1 - (1 - item.Transparency) * (1 - alpha)
			end
		end
		local humanoid = rig:FindFirstChildOfClass("Humanoid")
		local tracks = {}
		if humanoid then
			humanoid.EvaluateStateMachine = false
			humanoid.DisplayName = if type(data.name) == "string" then data.name else ""
			humanoid.DisplayDistanceType = Enum.HumanoidDisplayDistanceType.Viewer
			humanoid.HealthDisplayType = Enum.HumanoidHealthDisplayType.AlwaysOff
			if humanoid.RigType == Enum.HumanoidRigType.R15 then
				local animator = humanoid:FindFirstChildOfClass("Animator") or Instance.new("Animator", humanoid)
				for name, asset in ANIMATIONS do
					local animation = Instance.new("Animation")
					animation.AnimationId = asset
					local ok, track = pcall(animator.LoadAnimation, animator, animation)
					if ok then
						track.Looped = name ~= "jump"
						tracks[name] = track
					end
				end
			end
		end
		ghosts[id] = { rig = rig, path = path, tracks = tracks, startedAt = pendingStarts[id], playing = nil }
		pendingStarts[id] = nil
	end

	local function animate(ghost, name: string, speed: number)
		if ghost.playing ~= name then
			if ghost.playing and ghost.tracks[ghost.playing] then
				ghost.tracks[ghost.playing]:Stop(0.15)
			end
			ghost.playing = name
			if ghost.tracks[name] then
				ghost.tracks[name]:Play(0.15)
			end
		end
		if name == "run" and ghost.tracks.run then
			ghost.tracks.run:AdjustSpeed(math.max(speed / RUN_SPEED, 0.3))
		end
	end

	local function show(ghost, visible: boolean)
		local parent = if visible then workspace else nil
		if ghost.rig.Parent ~= parent then
			ghost.rig.Parent = parent
		end
	end

	local function step(ghost, now: number)
		local path = ghost.path
		local tick = (now - ghost.startedAt) * path.tickHz
		local count = #path.t
		-- hold at the finish for a second, then hide
		if tick > path.t[count] + path.tickHz then
			ghost.startedAt = nil
			show(ghost, false)
			return
		end
		local state = if #path.states >= 2 then path.states[indexAt(path.states, tick, 2) * 2] else 8
		if path.states[1] ~= nil and tick < path.states[1] then
			state = 8
		end
		if state == DEAD or state == ABSENT then
			show(ghost, false)
			return
		end
		local a = indexAt(path.t, tick, 1)
		local b = math.min(a + 1, count)
		local span = path.t[b] - path.t[a]
		local f = if span > 0 then math.clamp((tick - path.t[a]) / span, 0, 1) else 0
		local position = Vector3.new(path.x[a], path.y[a], path.z[a]):Lerp(Vector3.new(path.x[b], path.y[b], path.z[b]), f)
		local from, to = path.yaw[a] / 256 * TURN, path.yaw[b] / 256 * TURN
		local yaw = from + math.atan2(math.sin(to - from), math.cos(to - from)) * f
		ghost.rig:PivotTo(CFrame.new(position) * CFrame.Angles(0, yaw, 0))
		show(ghost, true)

		local speed = if span > 0 then Vector2.new(path.x[b] - path.x[a], path.z[b] - path.z[a]).Magnitude / (span / path.tickHz) else 0
		if state == 3 then
			animate(ghost, "jump", speed)
		elseif state == 5 then
			animate(ghost, "fall", speed)
		elseif state == 12 then
			animate(ghost, "climb", speed)
		elseif state == 4 then
			animate(ghost, "swim", speed)
		elseif speed > 1 then
			animate(ghost, "run", speed)
		else
			animate(ghost, "idle", speed)
		end
	end

	play.OnClientEvent:Connect(function(message, id, value)
		if message == "load" and type(value) == "table" then
			load(id, value)
		elseif message == "start" and type(value) == "number" then
			if ghosts[id] then
				ghosts[id].startedAt = value
			else
				pendingStarts[id] = value
			end
		elseif message == "stop" then
			pendingStarts[id] = nil
			remove(id)
		end
	end)

	RunService.RenderStepped:Connect(function()
		local now = workspace:GetServerTimeNow()
		for _, ghost in ghosts do
			if ghost.startedAt then
				step(ghost, now)
			end
		end
	end)

	play:FireServer("ready")
end)

-- waits forever without warning, since games that aren't recording never create this
local folder = ReplicatedStorage:WaitForChild("DahliaReports", math.huge)
local send = folder:WaitForChild("Send", math.huge) :: RemoteFunction

local BUTTON_SIZE = 44
local INK = Color3.fromHex("ededed")
local MUTED = Color3.fromHex("8f8f8f")
local PANEL = Color3.fromHex("101010")
local RAISED = Color3.fromHex("1f1f1f")
local ACCENT = Color3.fromHex("e23a6e")

-- the site's phosphor icons, uploaded white so ImageColor3 can tint them
local ICONS = {
	flag = "rbxassetid://128400966278260", -- Flag, fill
	bug = "rbxassetid://88572188570206", -- Bug, fill
	close = "rbxassetid://98691329063579", -- X, bold
}

local COPY = {
	playerTitle = "Report a player",
	playerNote = "The game's team will watch a replay of what happened.",
	who = "Who is it?",
	why = "What did they do?",
	alone = "No one else is here right now.",
	bugTitle = "Report a bug",
	bugNote = "The game's team will see a replay of what you saw.",
	whatKind = "What went wrong?",
	send = "Send",
	pickFirst = "Pick one first!",
	sending = "Sending...",
	sent = "Thanks! It's on its way.",
	failed = "That didn't send :( Try again in a bit.",
}

-- games often move, resize or restyle every gui in PlayerGui without checking whose it is.
-- so every property dahlia sets is pinned and put back if something else changes it,
-- anything another script puts inside is removed, and the buttons are rebuilt if destroyed
local owned: { [Instance]: boolean } = setmetatable({}, { __mode = "k" }) :: any
local pinned: { [Instance]: { [string]: any } } = setmetatable({}, { __mode = "k" }) :: any

local function set(instance: Instance, property: string, value: any)
	local props = pinned[instance]
	if not props then
		props = {}
		pinned[instance] = props
	end
	if props[property] == nil then
		instance:GetPropertyChangedSignal(property):Connect(function()
			local want = props[property]
			if (instance :: any)[property] ~= want then
			-- fails once the instance is destroyed, which is fine
				pcall(function()
					(instance :: any)[property] = want
				end)
			end
		end)
	end
	props[property] = value;
	(instance :: any)[property] = value
end

local function new(className: string, parent: Instance?, props: { [string]: any }?): any
	local instance = Instance.new(className)
	owned[instance] = true
	if props then
		for property, value in props do
			set(instance, property, value)
		end
	end
	if parent then
		set(instance, "Parent", parent)
	end
	return instance
end

-- "speed_hack" -> "Speed hack"
local function labelOf(id: string): string
	local text = string.gsub(id, "_", " ")
	return string.upper(string.sub(text, 1, 1)) .. string.sub(text, 2)
end

local function listOf(attribute: string): { string }
	local value = folder:GetAttribute(attribute)
	local list = {}
	if type(value) == "string" then
		for _, id in string.split(value, ",") do
			if id ~= "" then
				table.insert(list, id)
			end
		end
	end
	return list
end

local function corner(parent: Instance, radius: number)
	new("UICorner", parent, { CornerRadius = UDim.new(0, radius) })
end

local function text(parent: Instance, value: string, size: number, color: Color3?, order: number?): TextLabel
	return new("TextLabel", parent, {
		LayoutOrder = order or 0,
		BackgroundTransparency = 1,
		Size = UDim2.new(1, 0, 0, size + 6),
		Font = Enum.Font.BuilderSansBold,
		TextSize = size,
		TextColor3 = color or INK,
		TextXAlignment = Enum.TextXAlignment.Left,
		TextTruncate = Enum.TextTruncate.AtEnd,
		Text = value,
	})
end

-- a line of text that wraps instead of cutting off
local function note(parent: Instance, value: string, order: number): TextLabel
	return new("TextLabel", parent, {
		LayoutOrder = order,
		BackgroundTransparency = 1,
		Size = UDim2.fromScale(1, 0),
		AutomaticSize = Enum.AutomaticSize.Y,
		Font = Enum.Font.BuilderSans,
		TextSize = 15,
		TextColor3 = MUTED,
		TextXAlignment = Enum.TextXAlignment.Left,
		TextWrapped = true,
		Text = value,
	})
end

local function button(parent: Instance, value: string, order: number): TextButton
	local item = new("TextButton", nil, {
		LayoutOrder = order,
		AutoButtonColor = true,
		BackgroundColor3 = RAISED,
		Size = UDim2.new(1, 0, 0, 36),
		Font = Enum.Font.BuilderSansBold,
		TextSize = 16,
		TextColor3 = INK,
		Text = value,
	})
	corner(item, 6)
	set(item, "Parent", parent)
	return item
end

local function list(parent: Instance, padding: number, props: { [string]: any }?)
	local layout = new("UIListLayout", nil, { SortOrder = Enum.SortOrder.LayoutOrder, Padding = UDim.new(0, padding) })
	if props then
		for property, value in props do
			set(layout, property, value)
		end
	end
	set(layout, "Parent", parent)
end

local function icon(parent: Instance, image: string, size: number, color: Color3)
	new("ImageLabel", parent, {
		BackgroundTransparency = 1,
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromScale(0.5, 0.5),
		Size = UDim2.fromOffset(size, size),
		Image = image,
		ImageColor3 = color,
	})
end

local playerGui = player:WaitForChild("PlayerGui")
local gui: ScreenGui? = nil
local panels: ScreenGui? = nil
local playerButton: ImageButton? = nil
local bugButton: ImageButton? = nil

local open: Frame? = nil
local openKind: string? = nil -- "review" or "reports"

local function close()
	if open then
		pcall(open.Destroy, open)
		open = nil
		openKind = nil
	end
end

local function panel(kind: string, title: string): (Frame, Frame)
	close()
	local frame = new("Frame", nil, {
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromScale(0.5, 0.5),
		Size = UDim2.fromOffset(320, 0),
		AutomaticSize = Enum.AutomaticSize.Y,
		BackgroundColor3 = PANEL,
	})
	corner(frame, 10)
	local padding = new("UIPadding", frame)
	for _, side in { "PaddingTop", "PaddingBottom", "PaddingLeft", "PaddingRight" } do
		set(padding, side, UDim.new(0, 16))
	end
	list(frame, 10)

	local header = new("Frame", frame, { BackgroundTransparency = 1, Size = UDim2.new(1, 0, 0, 28) })
	set(text(header, title, 20), "Size", UDim2.new(1, -32, 1, 0))
	local x = new("ImageButton", nil, {
		AnchorPoint = Vector2.new(1, 0),
		Position = UDim2.fromScale(1, 0),
		Size = UDim2.fromOffset(28, 28),
		BackgroundTransparency = 1,
	})
	icon(x, ICONS.close, 16, MUTED)
	set(x, "Parent", header)
	x.Activated:Connect(close)

	local body = new("Frame", frame, {
		LayoutOrder = 1,
		BackgroundTransparency = 1,
		Size = UDim2.fromScale(1, 0),
		AutomaticSize = Enum.AutomaticSize.Y,
	})
	list(body, 6)

	set(frame, "Parent", panels)
	open = frame
	openKind = kind
	return frame, body
end

local function choices(parent: Instance, order: number, ids: { string }, labels: { string }, onPick: (string) -> ())
	local box = new("ScrollingFrame", nil, {
		LayoutOrder = order,
		BackgroundTransparency = 1,
		BorderSizePixel = 0,
		ScrollBarThickness = 4,
		Size = UDim2.new(1, 0, 0, math.min(#ids, 5) * 42),
		AutomaticCanvasSize = Enum.AutomaticSize.Y,
		CanvasSize = UDim2.new(),
	})
	list(box, 6)
	local items = {}
	for index, id in ids do
		local item = button(box, labels[index], index)
		items[id] = item
		item.Activated:Connect(function()
			for other, otherItem in items do
				set(otherItem, "BackgroundColor3", if other == id then ACCENT else RAISED)
			end
			onPick(id)
		end)
	end
	set(box, "Parent", parent)
end

local function footer(parent: Instance, ready: () -> boolean, submit: () -> boolean)
	local status = text(parent, "", 14, MUTED, 98)
	local sendButton = button(parent, COPY.send, 99)
	set(sendButton, "BackgroundColor3", ACCENT)
	local sending = false
	sendButton.Activated:Connect(function()
		if sending then
			return
		end
		if not ready() then
			set(status, "Text", COPY.pickFirst)
			return
		end
		sending = true
		set(status, "Text", COPY.sending)
		local ok, taken = pcall(submit)
		if ok and taken == true then
			set(status, "Text", COPY.sent)
			task.delay(1.5, function()
				if open and status:IsDescendantOf(open) then
					close()
				end
			end)
		else
			set(status, "Text", COPY.failed)
			sending = false
		end
	end)
end

local function reportPlayer()
	local _, body = panel("review", COPY.playerTitle)
	local others = {}
	for _, other in Players:GetPlayers() do
		if other ~= player then
			table.insert(others, other)
		end
	end
	if #others == 0 then
		note(body, COPY.alone, 0)
		return
	end
	table.sort(others, function(a, b)
		return a.DisplayName < b.DisplayName
	end)
	local ids, names = {}, {}
	for index, other in others do
		ids[index] = tostring(other.UserId)
		names[index] = `{other.DisplayName} (@{other.Name})`
	end
	local reasons = listOf("playerReasons")
	local reasonLabels = table.create(#reasons)
	for index, id in reasons do
		reasonLabels[index] = labelOf(id)
	end

	local target: Player? = nil
	local reason: string? = nil
	note(body, COPY.playerNote, 0)
	text(body, COPY.who, 14, MUTED, 1)
	choices(body, 2, ids, names, function(id)
		target = Players:GetPlayerByUserId(tonumber(id) :: number)
	end)
	text(body, COPY.why, 14, MUTED, 3)
	choices(body, 4, reasons, reasonLabels, function(id)
		reason = id
	end)
	footer(body, function()
		return target ~= nil and target.Parent ~= nil and reason ~= nil
	end, function()
		return send:InvokeServer("player", target, reason)
	end)
end

local function reportBug()
	local _, body = panel("reports", COPY.bugTitle)
	local categories = listOf("bugCategories")
	local labels = table.create(#categories)
	for index, id in categories do
		labels[index] = labelOf(id)
	end
	local category: string? = nil
	note(body, COPY.bugNote, 0)
	text(body, COPY.whatKind, 14, MUTED, 1)
	choices(body, 2, categories, labels, function(id)
		category = id
	end)
	footer(body, function()
		return category ~= nil
	end, function()
		return send:InvokeServer("bug", category)
	end)
end

local function refresh()
	if playerButton and bugButton then
		set(playerButton, "Visible", folder:GetAttribute("review") == true)
		set(bugButton, "Visible", folder:GetAttribute("reports") == true)
	end
	-- close the panel if its add-on was just turned off
	local review, reports = folder:GetAttribute("review") == true, folder:GetAttribute("reports") == true
	if (openKind == "review" and not review) or (openKind == "reports" and not reports) then
		close()
	end
end

-- removes anything another script puts inside dahlia's guis, like a UIScale or UIStroke
local function keepOut(screen: ScreenGui)
	screen.DescendantAdded:Connect(function(descendant)
		if not owned[descendant] then
			pcall(descendant.Destroy, descendant)
		end
	end)
end

local mount: () -> ()
local lastMount = -math.huge
local remounting = false

-- waits a second between rebuilds, in case a script clears PlayerGui every frame
local function remount()
	if remounting then
		return
	end
	remounting = true
	task.delay(math.max(0, lastMount + 1 - os.clock()), function()
		remounting = false
		mount()
	end)
end

local function topbarButton(bar: Frame, image: string, order: number): ImageButton
	local item = new("ImageButton", nil, {
		LayoutOrder = order,
		Size = UDim2.fromOffset(BUTTON_SIZE, BUTTON_SIZE),
		BackgroundColor3 = Color3.new(0, 0, 0),
		BackgroundTransparency = 0.3,
		AutoButtonColor = true,
		Visible = false,
	})
	new("UICorner", item, { CornerRadius = UDim.new(1, 0) })
	icon(item, image, 22, INK)
	set(item, "Parent", bar)
	return item
end

function mount()
	lastMount = os.clock()
	close()
	local oldGui, oldPanels = gui, panels
	gui, panels, playerButton, bugButton = nil, nil, nil, nil
	for _, old in { oldGui, oldPanels } do
		pcall(old.Destroy, old)
	end

	local topbar = new("ScreenGui", nil, {
		Name = "DahliaReports",
		Enabled = true,
		ResetOnSpawn = false,
		DisplayOrder = 100,
		ScreenInsets = Enum.ScreenInsets.TopbarSafeInsets,
	})
	-- panels need their own gui, since the topbar one is only as tall as the topbar
	local panelGui = new("ScreenGui", nil, {
		Name = "DahliaReportPanel",
		Enabled = true,
		ResetOnSpawn = false,
		DisplayOrder = 100,
	})

	local bar = new("Frame", topbar, { BackgroundTransparency = 1, Size = UDim2.fromScale(1, 1) })
	new("UIPadding", bar, { PaddingRight = UDim.new(0, 12) })
	list(bar, 12, {
		FillDirection = Enum.FillDirection.Horizontal,
		HorizontalAlignment = Enum.HorizontalAlignment.Right,
		VerticalAlignment = Enum.VerticalAlignment.Center,
	})
	local reportPlayerButton = topbarButton(bar, ICONS.flag, 1)
	local reportBugButton = topbarButton(bar, ICONS.bug, 2)
	reportPlayerButton.Activated:Connect(reportPlayer)
	reportBugButton.Activated:Connect(reportBug)

	gui, panels, playerButton, bugButton = topbar, panelGui, reportPlayerButton, reportBugButton
	for _, screen in { topbar, panelGui } do
		keepOut(screen)
		screen.Destroying:Connect(function()
			if screen == gui or screen == panels then
				remount()
			end
		end)
	end
	-- a script destroying or taking one of the topbar buttons
	topbar.DescendantRemoving:Connect(function(descendant)
		if owned[descendant] and topbar == gui then
			remount()
		end
	end)
	set(topbar, "Parent", playerGui)
	set(panelGui, "Parent", playerGui)
	refresh()
end

folder.AttributeChanged:Connect(refresh)
mount()
