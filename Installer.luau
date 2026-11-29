-- dahlia's studio installer. the setup page's snippet runs it with a setup token:
-- loadstring(source)(token)
local ENDPOINT = "https://api.dahlia.sh"

local TOKEN = ...
if type(TOKEN) ~= "string" then
	error("[Dahlia] Open the setup link from the Dahlia website and run it again.", 0)
end

local ChangeHistoryService = game:GetService("ChangeHistoryService")
local EncodingService = game:GetService("EncodingService")
local HttpService = game:GetService("HttpService")
local RunService = game:GetService("RunService")
local ServerScriptService = game:GetService("ServerScriptService")
local ServerStorage = game:GetService("ServerStorage") -- used by the geometry reader

-- set by the modules appended at the end of this file
local Shapes, Extract, Bake

local POLL_SECONDS = 2
local WAIT_SECONDS = 10 * 60
local PART_BYTES = 2 * 1024 * 1024
local MAX_NODES = 5000
local MAX_CHILDREN = 300
local MAX_DEPTH = 8
local SERVICES = {
	"Workspace", "Players", "Lighting", "MaterialService", "ReplicatedFirst", "ReplicatedStorage",
	"ServerScriptService", "ServerStorage", "StarterGui", "StarterPack", "StarterPlayer", "Teams",
	"SoundService", "TextChatService",
}

local function makeCard()
	local gui = Instance.new("ScreenGui")
	gui.Name = "DahliaSetup"
	gui.DisplayOrder = 1000
	if not pcall(function()
		gui.Parent = game:GetService("CoreGui")
	end) then
		gui.Archivable = false
		gui.Parent = game:GetService("StarterGui")
	end

	local card = Instance.new("Frame")
	card.AnchorPoint = Vector2.new(0.5, 1)
	card.Position = UDim2.new(0.5, 0, 1, -24)
	card.Size = UDim2.fromOffset(0, 56)
	card.AutomaticSize = Enum.AutomaticSize.X
	card.BackgroundColor3 = Color3.fromHex("101010")
	card.Parent = gui
	Instance.new("UICorner", card).CornerRadius = UDim.new(0, 8)
	local padding = Instance.new("UIPadding", card)
	padding.PaddingLeft = UDim.new(0, 20)
	padding.PaddingRight = UDim.new(0, 24)
	local layout = Instance.new("UIListLayout", card)
	layout.FillDirection = Enum.FillDirection.Horizontal
	layout.VerticalAlignment = Enum.VerticalAlignment.Center
	layout.Padding = UDim.new(0, 14)

	local ring = Instance.new("Frame")
	ring.Size = UDim2.fromOffset(18, 18)
	ring.BackgroundTransparency = 1
	ring.Parent = card
	Instance.new("UICorner", ring).CornerRadius = UDim.new(1, 0)
	local stroke = Instance.new("UIStroke", ring)
	stroke.Color = Color3.fromHex("e23a6e")
	stroke.Thickness = 3
	local gradient = Instance.new("UIGradient", stroke)
	gradient.Transparency = NumberSequence.new({
		NumberSequenceKeypoint.new(0, 0),
		NumberSequenceKeypoint.new(0.5, 0),
		NumberSequenceKeypoint.new(0.501, 1),
		NumberSequenceKeypoint.new(1, 1),
	})

	local label = Instance.new("TextLabel")
	label.Size = UDim2.fromOffset(0, 24)
	label.AutomaticSize = Enum.AutomaticSize.X
	label.BackgroundTransparency = 1
	label.Font = Enum.Font.BuilderSansBold
	label.TextSize = 18
	label.TextColor3 = Color3.fromHex("ededed")
	label.Parent = card

	local spinning = true
	task.spawn(function()
		while spinning do
			gradient.Rotation = (gradient.Rotation + 8) % 360
			task.wait()
		end
	end)

	return {
		set = function(text: string)
			label.Text = text
		end,
		stop = function(text: string)
			spinning = false
			ring.Visible = false
			label.Text = text
			task.delay(8, function()
				gui:Destroy()
			end)
		end,
	}
end

local function request(path: string, body: string, contentType: string)
	local response = HttpService:RequestAsync({
		Url = ENDPOINT .. "/v1/onboarding/" .. TOKEN .. path,
		Method = "POST",
		Headers = { ["Content-Type"] = contentType },
		Body = body,
		Compress = Enum.HttpCompression.Gzip,
	})
	if not response.Success then
		local ok, decoded = pcall(HttpService.JSONDecode, HttpService, response.Body)
		error(if ok and decoded.error then decoded.error else "HTTP " .. response.StatusCode, 0)
	end
	return HttpService:JSONDecode(response.Body)
end

-- lets the api skip maps it already has. nil just means the map uploads anyway
local function digestOf(packed: buffer): string?
	local ok, hash = pcall(function()
		return EncodingService:ComputeBufferHash(packed, Enum.HashAlgorithm.Sha256)
	end)
	if not ok then
		return nil
	end
	local hex = table.create(buffer.len(hash))
	for i = 0, buffer.len(hash) - 1 do
		hex[i + 1] = string.format("%02x", buffer.readu8(hash, i))
	end
	return table.concat(hex)
end

local function report(stage: string, extra: { [string]: any }?)
	local body = { stage = stage }
	for key, value in extra or {} do
		body[key] = value
	end
	return request("", HttpService:JSONEncode(body), "application/json")
end

local function upload(kind: string, packed: buffer, onPiece: ((number, number) -> ())?)
	local bytes = buffer.tostring(packed)
	local parts = math.max(1, math.ceil(#bytes / PART_BYTES))
	local result
	for part = 1, parts do
		local piece = string.sub(bytes, (part - 1) * PART_BYTES + 1, part * PART_BYTES)
		result = request(`/pack?pack={kind}&part={part}&parts={parts}`, piece, "application/octet-stream")
		if onPiece then
			onPiece(part, parts)
		end
	end
	return result
end

local function setSource(script: LuaSourceContainer, source: string)
-- setting Source fails while the script is open in an editor
	if not pcall(function()
		(script :: any).Source = source
	end) then
		game:GetService("ScriptEditorService"):UpdateSourceAsync(script, function()
			return source
		end)
	end
end

-- the client script's source is carried inside the sdk as CLIENT_SOURCE
local function installClient(sdkSource: string): boolean
	local source = string.match(sdkSource, "local CLIENT_SOURCE = %[=====%[\n(.-)%]=====%]")
	if not source then
		return false
	end
	local StarterPlayer = game:GetService("StarterPlayer")
	local scripts = StarterPlayer:FindFirstChildOfClass("StarterPlayerScripts")
	if not scripts then
		scripts = Instance.new("StarterPlayerScripts")
		scripts.Parent = StarterPlayer
	end
	local client = scripts:FindFirstChild("DahliaClient")
	if not (client and client:IsA("LocalScript")) then
		client = Instance.new("LocalScript")
		client.Name = "DahliaClient"
		client.Parent = scripts
	end
	if (client :: LocalScript).Source ~= source then
		setSource(client :: LocalScript, source)
	end
	return true
end

-- escapes % so a value can be used as a gsub replacement
local function literal(value: string): string
	return (string.gsub(value, "%%", "%%%%"))
end

-- points an existing start script at this game. returns false without changing anything if it
-- isn't safe to edit, e.g. its key comes from a secret
local function retarget(script: Script, key: string): boolean
	local source = script.Source
	local updated, endpoints = string.gsub(source, '(endpoint%s*=%s*)"[^"\n]*"', "%1" .. literal(`"{ENDPOINT}"`))
	local keys
	updated, keys = string.gsub(updated, '([^%w_]key%s*=%s*)"[^"\n]*"', "%1" .. literal(`"{key}"`))
	if endpoints ~= 1 or keys ~= 1 then
		return false
	end
	if string.find(updated, "allowStudio%s*=") then
		updated = string.gsub(updated, "allowStudio%s*=%s*false", "allowStudio = true")
	else
		updated = string.gsub(
			updated,
			"(Dahlia%.start%s*%(%s*{)",
			"%1\n\tallowStudio = true, -- added by dahlia setup to record studio playtests",
			1
		)
	end
	if updated ~= source then
		setSource(script, updated)
	end
	return true
end

-- disabled scripts and mentions of Dahlia.start inside comments don't count
local function startsDahlia(script: Instance): boolean
	if script.ClassName ~= "Script" then
		return false
	end
	local server = script :: Script
	if not server.Enabled or server.RunContext == Enum.RunContext.Client then
		return false
	end
	local code = string.gsub(server.Source, "%-%-%[(=*)%[.-%]%1%]", "")
	code = string.gsub(code, "%-%-[^\n]*", "")
	return string.find(code, "Dahlia%.start%s*%(") ~= nil
end

local function install(key: string, sdkSource: string)
	local recording = ChangeHistoryService:TryBeginRecording("Install Dahlia")

	local module = ServerScriptService:FindFirstChild("Dahlia")
	if not (module and module:IsA("ModuleScript")) then
		module = Instance.new("ModuleScript")
		module.Name = "Dahlia"
		module.Parent = ServerScriptService
	end
	setSource(module :: ModuleScript, sdkSource)
	installClient(sdkSource)

	local result = { added = false, updated = {}, manual = {} }
	for _, descendant in ServerScriptService:GetDescendants() do
		if startsDahlia(descendant) then
			local path = descendant:GetFullName()
			if retarget(descendant :: Script, key) then
				table.insert(result.updated, path)
				print(`[Dahlia] Pointed {path} at this game.`)
			else
				table.insert(result.manual, path)
				warn(`[Dahlia] {path} starts Dahlia with settings setup can't change. Set its endpoint to "{ENDPOINT}", its key to this game's key from dahlia.sh, and allowStudio = true.`)
			end
		end
	end
	if #result.updated == 0 and #result.manual == 0 then
		local starter = Instance.new("Script")
		starter.Name = "DahliaStart"
		starter.Parent = ServerScriptService
		setSource(starter, table.concat({
			"local Dahlia = require(game.ServerScriptService.Dahlia)",
			"",
			"Dahlia.start({",
			`	endpoint = "{ENDPOINT}",`,
			`	key = "{key}",`,
			"	allowStudio = true, -- records studio playtests. set to false once you're done setting up",
			"})",
			"",
		}, "\n"))
		result.added = true
	end

	if recording then
		ChangeHistoryService:FinishRecording(recording, Enum.FinishRecordingOperation.Commit)
	end
	return result
end

local function isListed(instance: Instance): boolean
	return instance:IsA("Folder") or instance:IsA("Model") or instance:IsA("BasePart") or instance:IsA("LuaSourceContainer")
	or instance:IsA("Configuration") or instance:IsA("Camera") or string.sub(instance.ClassName, 1, 7) == "Starter"
end

-- breadth first, so one huge service can't use up the whole budget
local function scanPlace()
	local tree, queue, count = {}, {}, 0
	for _, name in SERVICES do
		local service = game:FindService(name)
		if service then
			local node = { name = service.Name, className = service.ClassName }
			table.insert(tree, node)
			table.insert(queue, { service, node, 0 })
		end
	end

	local head = 1
	while head <= #queue do
		local instance, node, depth = table.unpack(queue[head])
		head += 1
		-- models import whole, so their children aren't listed
		local isModel = instance:IsA("Model") and instance ~= workspace
		if depth >= MAX_DEPTH or isModel or instance:IsA("BasePart") or instance:IsA("LuaSourceContainer") then
			continue
		end
		local children = {}
		for _, child in instance:GetChildren() do
			if isListed(child) then
				if count >= MAX_NODES or #children >= MAX_CHILDREN then
					node.truncated = true
					break
				end
				count += 1
				local childNode = { name = child.Name, className = child.ClassName }
				table.insert(children, childNode)
				table.insert(queue, { child, childNode, depth + 1 })
			end
		end
		if #children > 0 then
			node.children = children
		end
	end
	return tree
end

local function resolve(path: string): Instance?
	local names = string.split(path, ".")
	local instance = game:FindService(names[1])
	for i = 2, #names do
		instance = instance and instance:FindFirstChild(names[i])
	end
	return instance
end

-- a selected folder or service is a scene folder, and each model or part inside it is a template
local function rootsFor(paths: { string })
	local roots = Extract.discoverRoots({})
	local added, sceneFolders = {}, {}
	for _, instance in roots do
		added[instance] = true
	end

	local function addFolder(folder: Instance)
		if not table.find(sceneFolders, folder:GetFullName()) then
			table.insert(sceneFolders, folder:GetFullName())
		end
	end
	local function addRoot(instance: Instance)
		if added[instance] then
			return
		end
		added[instance] = true
		local prefix = (instance.Parent :: Instance).Name
		local path, number = prefix .. "/" .. instance.Name, 1
		while roots[path] do
			number += 1
			path = prefix .. "/" .. instance.Name .. "#" .. number
		end
		roots[path] = instance
	end
	local function addContainer(container: Instance)
		addFolder(container)
		for _, child in container:GetChildren() do
			if child:IsA("Folder") then
				addContainer(child)
			elseif child:IsA("Model") or child:IsA("BasePart") then
				addRoot(child)
			end
		end
	end

	for _, path in paths do
		local instance = resolve(path)
		-- workspace is always read already
		if instance and instance ~= workspace and not instance:IsDescendantOf(workspace) then
			if instance:IsA("Model") or instance:IsA("BasePart") then
				addFolder(instance.Parent :: Instance)
				addRoot(instance)
			else
				addContainer(instance)
			end
		end
	end
	return roots, sceneFolders
end

local function main(card)
	local function step(text: string)
		print("[Dahlia] " .. text)
		card.set(text)
	end

	if game.PlaceId == 0 then
		error("Publish this place first, so Dahlia knows which game it belongs to.", 0)
	end

	step("Connecting to Studio…")
	local connected = report("connected", { placeId = game.PlaceId, universeId = game.GameId, placeVersion = game.PlaceVersion })

	-- "update map" from settings only re-reads the map and leaves the place alone
	if not connected.mapOnly then
		step("Installing Dahlia…")
		local installed = install(connected.key, connected.sdk)
		report("installed", { install = installed })

		step("Scanning your place…")
		report("scanned", { tree = scanPlace() })
	end

	local selection = connected.selection
	if not selection then
		step("Choose what to import on dahlia.sh")
		local deadline = os.clock() + WAIT_SECONDS
		repeat
			task.wait(POLL_SECONDS)
			selection = report("waiting").selection
		until selection or os.clock() > deadline
		if not selection then
			error("Timed out waiting for a choice on dahlia.sh. Paste the snippet again to carry on.", 0)
		end
	end

	local lastReport = 0
	local function progress(stage: string, values: { [string]: any }, force: boolean?)
		if not force and os.clock() - lastReport < 1 then
			return
		end
		lastReport = os.clock()
		pcall(report, stage, { progress = values })
	end

	step("Reading instances…")
	report("reading")
	local roots, sceneFolders = rootsFor(selection)
	local packed, stats = Extract.extract(roots, function(value)
		return HttpService:JSONEncode(value)
	end, function()
		task.wait()
	end, {}, false, function(sofar, total)
		card.set(`Reading instances… {sofar.templates} of {total}`)
		progress("reading", { reading = { done = sofar.templates, total = total, parts = sofar.parts } })
	end)
	progress("reading", { reading = { done = stats.templates, total = stats.templates, parts = stats.parts } }, true)

	-- if only scripts changed, the map is the same and the api reuses the last upload
	local uploading = report("uploading", { stats = stats, digest = digestOf(packed) })
	if uploading.unchanged then
		report("done", { sceneFolders = sceneFolders })
		card.stop("Done! Head back to dahlia.sh")
		print(`[Dahlia] The map hasn't changed since version {uploading.unchanged}, so nothing needed uploading.`)
		return
	end

	step("Uploading your map…")
	upload("geometry", packed, function(part, parts)
		card.set(`Uploading your map… {part} of {parts}`)
	end)

	-- baking is allowed to fail: without shapes the viewer just draws meshes as boxes
	local known = {}
	for _, key in uploading.knownShapes or {} do
		known[key] = true
	end
	step("Baking shapes…")
	report("baking")
	local baked, bakedPack, bakeStats = pcall(Bake.bake, roots, known, {}, false, function(sofar)
		local done = sofar.baked + sofar.failed
		card.set(`Baking shapes… {done} of {sofar.wanted}`)
		progress("baking", { baking = { done = done, total = sofar.wanted } })
	end)
	local shapesLeft = 0
	if not baked then
		shapesLeft = 1
		warn("[Dahlia] Couldn't bake shapes, so meshes will show as boxes:", bakedPack)
	elseif bakeStats.wanted > 0 then
		upload("shapes", bakedPack, function(part, parts)
			card.set(`Uploading shapes… {part} of {parts}`)
		end)
		shapesLeft = bakeStats.remaining
		if shapesLeft > 0 then
			warn(`[Dahlia] {shapesLeft} shapes weren't baked in time. Read the map again to bake the rest.`)
		end
	end

	report("done", { sceneFolders = sceneFolders, shapesLeft = shapesLeft })
	card.stop("Done! Head back to dahlia.sh")
	print(`[Dahlia] Imported {stats.templates} templates and {stats.parts} parts at place version {game.PlaceVersion}.`)
end

local function run()
	if not RunService:IsEdit() then
		warn("[Dahlia] Run this in Edit mode, not during a playtest.")
		return
	end
	HttpService.HttpEnabled = true
	local card = makeCard()
	local ok, err = pcall(main, card)
	if not ok then
		warn("[Dahlia] Setup stopped: " .. tostring(err))
		pcall(report, "failed", { error = tostring(err) })
		card.stop("Setup stopped. See Output for details")
	end
end

--{{MODULES}}

task.spawn(run)
