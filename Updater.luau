-- dahlia's sdk updater. replaces the Dahlia module and DahliaClient script with the latest versions,
-- leaving your start script and its settings alone
local ENDPOINT = "https://api.dahlia.sh"

local ChangeHistoryService = game:GetService("ChangeHistoryService")
local HttpService = game:GetService("HttpService")
local ServerScriptService = game:GetService("ServerScriptService")

local function versionOf(source: string): string?
	return string.match(source, 'local SDK_VERSION = "([^"]+)"')
end

-- compares numerically, so 0.3.10 is newer than 0.3.9
local function isNewer(a: string, b: string): boolean
	local left, right = string.split(a, "."), string.split(b, ".")
	for i = 1, math.max(#left, #right) do
		local x, y = tonumber(left[i]) or 0, tonumber(right[i]) or 0
		if x ~= y then
			return x > y
		end
	end
	return false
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

local function update()
	local module = ServerScriptService:FindFirstChild("Dahlia")
	if not (module and module:IsA("ModuleScript")) then
		warn("[Dahlia] The Dahlia SDK isn't in this game. Install it first.")
		return
	end
	local installed = versionOf((module :: ModuleScript).Source)

	local ok, latest = pcall(HttpService.GetAsync, HttpService, ENDPOINT .. "/sdk/Dahlia.luau", true)
	local latestVersion = ok and versionOf(latest)
	if not latestVersion then
		warn("[Dahlia] Couldn't download the latest SDK, so try again later. Reason: " .. tostring(if ok then "no SDK_VERSION" else latest))
		return
	end
	local recording = ChangeHistoryService:TryBeginRecording("Update Dahlia")
	if installed and not isNewer(latestVersion, installed) then
	-- still restores DahliaClient in case it was deleted
		installClient((module :: ModuleScript).Source)
		if recording then
			ChangeHistoryService:FinishRecording(recording, Enum.FinishRecordingOperation.Commit)
		end
		print(`[Dahlia] SDK {installed} · Up to date`)
		return
	end

	setSource(module :: ModuleScript, latest)
	installClient(latest)
	if recording then
		ChangeHistoryService:FinishRecording(recording, Enum.FinishRecordingOperation.Commit)
	end
	print(`[Dahlia] SDK {installed or "?"} → {latestVersion} · Publish the game in Studio so the update goes live.`)
end

HttpService.HttpEnabled = true
local ok, err = pcall(update)
if not ok then
	warn("[Dahlia] The update didn't finish. Error: " .. tostring(err))
end
