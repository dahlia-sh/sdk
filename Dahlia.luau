--[[
	Dahlia, server-side session recording for Roblox
	https://github.com/dahlia-sh/sdk | https://dahlia.sh

	local Dahlia = require(path.to.Dahlia)
	Dahlia.start({
		endpoint = "https://api.dahlia.sh",
		key = "your-game-key", -- or secretName = "dahlia_key" to read it from a secret
	})

	Every other option is optional, see DEFAULTS below.
	Don't update this SDK manually. Use an update link to migrate
]]

local HttpService = game:GetService("HttpService")
local Players = game:GetService("Players")
local TweenService = game:GetService("TweenService")
local RunService = game:GetService("RunService")
local TeleportService = game:GetService("TeleportService")

local SDK_VERSION = "1.0.0"
local FORMAT_VERSION = 3

-- BEGIN embedded packages/format/recording.luau
local Format = (function()
-- recording format v3 encoder. samples live in flat numeric arrays to keep garbage low
	local TWO_PI = math.pi * 2
	local POSITION_SCALE = 100

	local Format = {}
	Format.TRACK = { YAW = 1, POSE = 2 }
	Format.STATE_ABSENT = 255
	Format.STATE_NONE = 254 -- no humanoid, e.g. a marble

	local function zigzag(value: number): number
		return bit32.bxor(bit32.lshift(value, 1), if value < 0 then 0xFFFFFFFF else 0)
	end

	local Writer = {}
	Writer.__index = Writer

	function Writer.new(size: number)
		return setmetatable({ bytes = buffer.create(size), length = 0 }, Writer)
	end

	function Writer:reserve(extra: number)
		local capacity = buffer.len(self.bytes)
		if self.length + extra > capacity then
			local grown = buffer.create(math.max(capacity * 2, self.length + extra))
			buffer.copy(grown, 0, self.bytes, 0, self.length)
			self.bytes = grown
		end
	end

	function Writer:u8(value: number)
		self:reserve(1)
		buffer.writeu8(self.bytes, self.length, value)
		self.length += 1
	end

	function Writer:varint(value: number)
		self:reserve(5)
		local bytes, at = self.bytes, self.length
		while value > 127 do
			buffer.writeu8(bytes, at, bit32.bor(bit32.band(value, 127), 128))
			at += 1
			value = bit32.rshift(value, 7)
		end
		buffer.writeu8(bytes, at, value)
		self.length = at + 1
	end

	function Writer:i16(value: number)
		self:reserve(2)
		buffer.writei16(self.bytes, self.length, value)
		self.length += 2
	end

	function Writer:string(value: string)
		self:reserve(#value)
		buffer.writestring(self.bytes, self.length, value)
		self.length += #value
	end

	function Writer:append(other)
		self:reserve(other.length)
		buffer.copy(self.bytes, self.length, other.bytes, 0, other.length)
		self.length += other.length
	end

	function Writer:finish(): buffer
		local out = buffer.create(self.length)
		buffer.copy(out, 0, self.bytes, 0, self.length)
		return out
	end

	Format.Writer = Writer

	local function yawToByte(yaw: number): number
	-- rounds halves up to match javascript's Math.round
		return math.floor((yaw % TWO_PI) / TWO_PI * 256 + 0.5) % 256
	end

	local function roundUp(value: number): number
		return math.floor(value + 0.5)
	end

	-- tracks: { { subject, kind, ticks, xs, ys, zs, yaws or qs, states } }
	-- qs holds four numbers per sample, and states alternates tick, state
	function Format.encodeChunk(headerJson: string, tracks): buffer
		local writer = Writer.new(4096)
		writer:string("DHR3")
		writer:varint(#headerJson)
		writer:string(headerJson)
		writer:varint(#tracks)
		local body = Writer.new(1024)
		for _, track in tracks do
			body.length = 0
			local count = #track.ticks
			body:varint(count)
			local previous = 0
			for _, tick in track.ticks do
				body:varint(tick - previous)
				previous = tick
			end
			for _, axis in { track.xs, track.ys, track.zs } do
				previous = 0
				for _, value in axis do
					local scaled = roundUp(value * POSITION_SCALE)
					body:varint(zigzag(scaled - previous))
					previous = scaled
				end
			end
			if track.kind == Format.TRACK.POSE then
				for _, part in track.qs do
					body:i16(roundUp(part * 32767))
				end
			else
				for _, yaw in track.yaws do
					body:u8(yawToByte(yaw))
				end
			end
			local states = track.states or {}
			body:varint(#states / 2)
			previous = 0
			for index = 1, #states, 2 do
				body:varint(states[index] - previous)
				previous = states[index]
				body:u8(states[index + 1])
			end
			writer:varint(track.subject)
			writer:u8(track.kind)
			writer:varint(body.length)
			writer:append(body)
		end
		return writer:finish()
	end

	-- built from the matrix since ToAxisAngle is wrong near 180 degrees. w is kept positive
	local function quaternion(cf: CFrame): (number, number, number, number)
		local _, _, _, r00, r01, r02, r10, r11, r12, r20, r21, r22 = cf:GetComponents()
		local x, y, z, w
		local trace = r00 + r11 + r22
		if trace > 0 then
			local s = math.sqrt(trace + 1) * 2
			w, x, y, z = s / 4, (r21 - r12) / s, (r02 - r20) / s, (r10 - r01) / s
		elseif r00 >= r11 and r00 >= r22 then
			local s = math.sqrt(1 + r00 - r11 - r22) * 2
			w, x, y, z = (r21 - r12) / s, s / 4, (r01 + r10) / s, (r02 + r20) / s
		elseif r11 >= r22 then
			local s = math.sqrt(1 + r11 - r00 - r22) * 2
			w, x, y, z = (r02 - r20) / s, (r01 + r10) / s, s / 4, (r12 + r21) / s
		else
			local s = math.sqrt(1 + r22 - r00 - r11) * 2
			w, x, y, z = (r10 - r01) / s, (r02 + r20) / s, (r12 + r21) / s, s / 4
		end
		local length = math.sqrt(x * x + y * y + z * z + w * w)
		local sign = if w < 0 then -1 else 1
		return sign * x / length, sign * y / length, sign * z / length, sign * w / length
	end

	Format.quaternion = quaternion

	local function angleBetween(a: number, b: number): number
		return math.abs(math.atan2(math.sin(a - b), math.cos(a - b)))
	end

	function Format.createSimplifier(tolerance: number, yawTolerance: number, maxWindow: number, onKeep)
		local toleranceSquared = tolerance * tolerance
		local hasAnchor = false
		local aTick, aX, aY, aZ, aYaw = 0, 0, 0, 0, 0
		local count = 0
		local ticks, xs, ys, zs, yaws = table.create(maxWindow, 0), table.create(maxWindow, 0), table.create(maxWindow, 0), table.create(maxWindow, 0), table.create(maxWindow, 0)

		local function tooFar(tick, x, y, z, yaw): boolean
			local span = tick - aTick
			local dx, dy, dz = x - aX, y - aY, z - aZ
			local turn = math.atan2(math.sin(yaw - aYaw), math.cos(yaw - aYaw))
			for index = 1, count do
				local f = (ticks[index] - aTick) / span
				local ex, ey, ez = aX + dx * f - xs[index], aY + dy * f - ys[index], aZ + dz * f - zs[index]
				if ex * ex + ey * ey + ez * ez > toleranceSquared then
					return true
				end
				if angleBetween(aYaw + turn * f, yaws[index]) > yawTolerance then
					return true
				end
			end
			return false
		end

		local function setAnchor(tick, x, y, z, yaw)
			hasAnchor = true
			aTick, aX, aY, aZ, aYaw = tick, x, y, z, yaw
			onKeep(tick, x, y, z, yaw)
		end

		local simplifier = {}

		function simplifier.push(tick: number, x: number, y: number, z: number, yaw: number)
			if not hasAnchor then
				setAnchor(tick, x, y, z, yaw)
				return
			end
			if count > 0 and tooFar(tick, x, y, z, yaw) then
				setAnchor(ticks[count], xs[count], ys[count], zs[count], yaws[count])
				count = 0
			end
			count += 1
			ticks[count], xs[count], ys[count], zs[count], yaws[count] = tick, x, y, z, yaw
			-- measured in ticks, not samples, since a busy server can skip ticks
			if tick - aTick >= maxWindow then
				setAnchor(tick, x, y, z, yaw)
				count = 0
			end
		end

		function simplifier.flush()
			if count > 0 then
				onKeep(ticks[count], xs[count], ys[count], zs[count], yaws[count])
			end
			hasAnchor = false
			count = 0
		end

		return simplifier
	end

	-- like createSimplifier, but for objects with a full rotation. onKeep gets tick, x, y, z, qx, qy, qz, qw
	function Format.createPoseSimplifier(tolerance: number, angleTolerance: number, maxWindow: number, onKeep)
		local toleranceSquared = tolerance * tolerance
		local cosHalf = math.cos(angleTolerance / 2)
		local hasAnchor = false
		local aTick, aX, aY, aZ, aQx, aQy, aQz, aQw = 0, 0, 0, 0, 0, 0, 0, 1
		local count = 0
		local ticks, xs, ys, zs = table.create(maxWindow, 0), table.create(maxWindow, 0), table.create(maxWindow, 0), table.create(maxWindow, 0)
		local qxs, qys, qzs, qws = table.create(maxWindow, 0), table.create(maxWindow, 0), table.create(maxWindow, 0), table.create(maxWindow, 0)

		local function tooFar(tick, x, y, z, qx, qy, qz, qw): boolean
			local span = tick - aTick
			local dx, dy, dz = x - aX, y - aY, z - aZ
			local dot = aQx * qx + aQy * qy + aQz * qz + aQw * qw
			local sign = if dot < 0 then -1 else 1
			dot *= sign
			-- nlerp for nearly identical rotations, where slerp is unstable
			local nearly = dot > 0.9995
			local theta = if nearly then 0 else math.acos(dot)
			local s = if nearly then 1 else math.sin(theta)
			for index = 1, count do
				local f = (ticks[index] - aTick) / span
				local ex, ey, ez = aX + dx * f - xs[index], aY + dy * f - ys[index], aZ + dz * f - zs[index]
				if ex * ex + ey * ey + ez * ez > toleranceSquared then
					return true
				end
				local ix, iy, iz, iw
				if nearly then
					ix, iy, iz, iw = aQx + (qx * sign - aQx) * f, aQy + (qy * sign - aQy) * f, aQz + (qz * sign - aQz) * f, aQw + (qw * sign - aQw) * f
					local length = math.sqrt(ix * ix + iy * iy + iz * iz + iw * iw)
					if length == 0 then
						length = 1
					end
					ix, iy, iz, iw = ix / length, iy / length, iz / length, iw / length
				else
					local wa = math.sin((1 - f) * theta) / s
					local wb = math.sin(f * theta) / s * sign
					ix, iy, iz, iw = aQx * wa + qx * wb, aQy * wa + qy * wb, aQz * wa + qz * wb, aQw * wa + qw * wb
				end
				if math.abs(ix * qxs[index] + iy * qys[index] + iz * qzs[index] + iw * qws[index]) < cosHalf then
					return true
				end
			end
			return false
		end

		local function setAnchor(tick, x, y, z, qx, qy, qz, qw)
			hasAnchor = true
			aTick, aX, aY, aZ, aQx, aQy, aQz, aQw = tick, x, y, z, qx, qy, qz, qw
			onKeep(tick, x, y, z, qx, qy, qz, qw)
		end

		local simplifier = {}

		function simplifier.push(tick: number, x: number, y: number, z: number, qx: number, qy: number, qz: number, qw: number)
			if not hasAnchor then
				setAnchor(tick, x, y, z, qx, qy, qz, qw)
				return
			end
			if count > 0 and tooFar(tick, x, y, z, qx, qy, qz, qw) then
				setAnchor(ticks[count], xs[count], ys[count], zs[count], qxs[count], qys[count], qzs[count], qws[count])
				count = 0
			end
			count += 1
			ticks[count], xs[count], ys[count], zs[count] = tick, x, y, z
			qxs[count], qys[count], qzs[count], qws[count] = qx, qy, qz, qw
			if tick - aTick >= maxWindow then
				setAnchor(tick, x, y, z, qx, qy, qz, qw)
				count = 0
			end
		end

		function simplifier.flush()
			if count > 0 then
				onKeep(ticks[count], xs[count], ys[count], zs[count], qxs[count], qys[count], qzs[count], qws[count])
			end
			hasAnchor = false
			count = 0
		end

		function simplifier.setTolerance(nextTolerance: number, nextAngleTolerance: number)
			toleranceSquared = nextTolerance * nextTolerance
			cosHalf = math.cos(nextAngleTolerance / 2)
		end

		return simplifier
	end

	return Format
end)()
-- END embedded packages/format/recording.luau

local DEFAULTS = {
	-- use instead of `key` to read it from an experience secret
	secretName = false,

	sampleHz = 20,
	flushSeconds = 60, -- the backend can change this
	-- first upload goes sooner so new recordings show up quickly
	firstFlushSeconds = 5,
	maxBufferedRecords = 20000,
	maxPendingChunks = 4,
	-- path simplification limits
	toleranceStuds = 0.25,
	yawTolerance = 0.1,
	pathWindow = 32,
	-- deprecated, no longer used
	objectHz = 5,

	-- function(player) returning a BasePart or Model to follow. defaults to the HumanoidRootPart
	subjectOf = false,

	-- how long a Dahlia.credit counts towards a death
	creditSeconds = 10,

	maxEventsPerChunk = 200,
	maxEventBytes = 1024,

	-- rounds end by themselves once all their players have left
	maxActiveRounds = 100,
	maxRoundTeams = 16,

	-- report limits per player, and shared across reports with no player
	maxReportsPerMinute = 3,
	maxGameReportsPerMinute = 30,
	-- uploads this soon after a report
	reportFlushSeconds = 3,

	-- topbar buttons for reporting players and bugs. turn off to use your own ui with
	-- Dahlia.Review.report and Dahlia.Reports.bug. list entries are short ids like "speed_hack"
	reportButtons = true,
	playerReportReasons = { "exploiting", "harassment", "inappropriate", "scamming", "other" },
	bugCategories = { "stuck", "broken", "menus", "lag", "other" },

	-- runtime models or folders in workspace with at least minSceneParts parts count as scenes
	minSceneParts = 25,
	sceneFolders = {},

	-- deprecated, no longer used
	spawnSources = {},

	-- only needed to give something a name in the replay, since moving parts are found automatically
	trackedObjects = {},

	-- finds and records parts that move, a little each frame
	autoTrackMovers = true,
	moverSweepMs = 0.5,
	moverThreshold = 0.05,
	moverTolerance = 0.1,
	moverNearStuds = 200,
	moverFarStuds = 600,
	maxMovers = 256,
	-- parts per mover the replay can place. extra parts in bigger assemblies stay put
	maxMoverParts = 256,

	-- uploads what scripts build at runtime, which the saved map doesn't have
	autoCollectGeometry = true,
	geometryBudgetMs = 1,
	geometryBatchParts = 1000,
	geometrySendSeconds = 4,
	maxHeldParts = 50000,

	-- large things scripts add to an active scene, like a random map variant
	minSpawnParts = 10,
	maxSceneSpawns = 16,
	spawnSettleSeconds = 1,

	allowStudio = false,

	-- only record in private servers, for limited live testing
	onlyPrivateServers = false,
}

-- stops a bad backend reply from making servers upload every frame
local MIN_FLUSH_SECONDS = 2

-- roblox allows 30 seconds for BindToClose
local SHUTDOWN_UPLOAD_SECONDS = 15

local function setFlushSeconds(config, value: any)
	if type(value) == "number" and value == value then
		config.flushSeconds = math.max(MIN_FLUSH_SECONDS, value)
	end
end

local function r2(n: number): number
	return math.round(n * 100) / 100
end

local function r3(n: number): number
	return math.round(n * 1000) / 1000
end

local function r5(n: number): number
	return math.round(n * 100000) / 100000
end

local function fullCFrame(cf: CFrame): { number }
	local x, y, z, w = Format.quaternion(cf)
	return { r2(cf.X), r2(cf.Y), r2(cf.Z), r5(x), r5(y), r5(z), r5(w) }
end

-- strips anything that could identify a player (long digit runs, player names) from game text
local function replacePlain(text: string, target: string, replacement: string): string
	local out, position = {}, 1
	while true do
		local first, last = string.find(text, target, position, true)
		if not first then
			table.insert(out, string.sub(text, position))
			return table.concat(out)
		end
		table.insert(out, string.sub(text, position, first - 1))
		table.insert(out, replacement)
		position = last + 1
	end
end

local function sanitizeName(name: string, players): string
	local clean = string.gsub(name, "%d%d%d%d%d%d+", "#")
	for _, player in players:GetPlayers() do
		for _, identity in { player.Name, player.DisplayName } do
			if type(identity) == "string" and #identity >= 3 then
				clean = replacePlain(clean, identity, "#")
			end
		end
	end
	return clean
end

-- tracks server frame times in 1ms buckets, so we can check dahlia isn't making things worse
local function createFrameMonitor(signal)
	local monitor = {}
	local buckets = table.create(251, 0)
	local frames, worst, over33, over50, over100 = 0, 0, 0, 0, 0

	local connection = signal:Connect(function(dt)
		local ms = dt * 1000
		local index = math.clamp(math.floor(ms) + 1, 1, 251)
		buckets[index] += 1
		frames += 1
		worst = math.max(worst, ms)
		if ms > 33.4 then
			over33 += 1
		end
		if ms > 50 then
			over50 += 1
		end
		if ms > 100 then
			over100 += 1
		end
	end)

	local function percentile(fraction: number): number
		local target = math.ceil(frames * fraction)
		local seen = 0
		for index, count in buckets do
			seen += count
			if seen >= target then
				return index - 1
			end
		end
		return 250
	end

	-- returns the window since the last call and starts a new one
	function monitor.take()
		local window = {
			frames = frames,
			p50 = if frames > 0 then percentile(0.5) else 0,
			p99 = if frames > 0 then percentile(0.99) else 0,
			worst = math.round(worst * 10) / 10,
			over33 = over33,
			over50 = over50,
			over100 = over100,
		}
		table.clear(buckets)
		for index = 1, 251 do
			buckets[index] = 0
		end
		frames, worst, over33, over50, over100 = 0, 0, 0, 0, 0
		return window
	end

	function monitor.stop()
		connection:Disconnect()
	end

	return monitor
end

local KIND = {
	Block = 0,
	Ball = 1,
	Cylinder = 2,
	Wedge = 3,
	CornerWedge = 4,
	Truss = 5,
	Mesh = 6, -- shape is baked separately from the mesh id
	Union = 7, -- scripts can't read a union's id, so it stays a box
	SpecialMesh = 8,
}

local function kindOf(part: BasePart): number
	if part:IsA("MeshPart") then
		return KIND.Mesh
	elseif part:IsA("PartOperation") then
		return KIND.Union
	elseif part:FindFirstChildWhichIsA("DataModelMesh") then
		return KIND.SpecialMesh
	elseif part:IsA("WedgePart") then
		return KIND.Wedge
	elseif part:IsA("CornerWedgePart") then
		return KIND.CornerWedge
	elseif part:IsA("TrussPart") then
		return KIND.Truss
	elseif part:IsA("Part") then
		return KIND[(part :: Part).Shape.Name] or KIND.Block
	end
	return KIND.Block
end

local function assetIdOf(value: any): string?
	return if type(value) == "string" then string.match(value, "%d+") else nil
end

-- some properties can't be read on a live server
local function readProperty(instance: Instance, property: string): any
	local ok, value = pcall(function()
		return (instance :: any)[property]
	end)
	return if ok then value else nil
end

-- [kind, x, y, z, qx, qy, qz, qw, sx, sy, sz, r, g, b, material, transparency, flags, extras?]
local function encodePart(part: BasePart, relativeTo: CFrame?): { any }
	local cf = if relativeTo then relativeTo:ToObjectSpace(part.CFrame) else part.CFrame
	local size = part.Size
	local color = part.Color
	local qx, qy, qz, qw = Format.quaternion(cf)
	local kind = kindOf(part)
	local flags = if part.CanCollide then 1 else 0
	if not part.CastShadow then
		flags += 2
	end
	local row: { any } = {
		kind,
		r2(cf.X),
		r2(cf.Y),
		r2(cf.Z),
		r5(qx),
		r5(qy),
		r5(qz),
		r5(qw),
		r3(size.X),
		r3(size.Y),
		r3(size.Z),
		math.round(color.R * 255),
		math.round(color.G * 255),
		math.round(color.B * 255),
		part.Material.Value,
		r2(part.Transparency),
		flags,
	}
	local extras: any = {}
	if part.Reflectance > 0 then
		extras.reflectance = r2(part.Reflectance)
	end
	if kind == KIND.Mesh then
		local id = assetIdOf(readProperty(part, "MeshId"))
		if id then
			extras.shape = "m" .. id
		end
		extras.texture = assetIdOf(readProperty(part, "TextureID"))
	elseif kind == KIND.SpecialMesh then
		local mesh = part:FindFirstChildWhichIsA("DataModelMesh") :: any
		local s, f = mesh.Scale, mesh.Offset
		local isFile = mesh:IsA("FileMesh") and (not mesh:IsA("SpecialMesh") or mesh.MeshType == Enum.MeshType.FileMesh)
		if isFile then
			local id = assetIdOf(readProperty(mesh, "MeshId"))
			if id then
				extras.fileMesh = { "m" .. id, r3(s.X), r3(s.Y), r3(s.Z), r3(f.X), r3(f.Y), r3(f.Z) }
			end
			extras.texture = assetIdOf(readProperty(mesh, "TextureId"))
		else
			local name = if mesh:IsA("SpecialMesh") then mesh.MeshType.Name elseif mesh:IsA("CylinderMesh") then "CylinderMesh" else "BlockMesh"
			extras.special = { name, r3(s.X), r3(s.Y), r3(s.Z), r3(f.X), r3(f.Y), r3(f.Z) }
		end
	end
	for _, child in part:GetChildren() do
		if child:IsA("FaceInstance") and child.Transparency < 1 then
			local id = assetIdOf(child.Texture)
			if id then
				local c = child.Color3
				local surface = { child.Face.Value, id, r3(c.R), r3(c.G), r3(c.B), r3(1 - child.Transparency) }
				if child:IsA("Texture") then
					table.insert(surface, r3(child.StudsPerTileU))
					table.insert(surface, r3(child.StudsPerTileV))
					table.insert(surface, r3(child.OffsetStudsU))
					table.insert(surface, r3(child.OffsetStudsV))
				end
				extras.surface = extras.surface or {}
				table.insert(extras.surface, surface)
			end
		end
	end
	if next(extras) then
		table.insert(row, extras)
	end
	return row
end

local function partsOf(root: Instance): { Instance }
	local list = root:GetDescendants()
	if root:IsA("BasePart") then
		table.insert(list, root)
	end
	return list
end

local function colorList(color: Color3): { number }
	return { r3(color.R), r3(color.G), r3(color.B) }
end

local function readLighting(lighting): any
	local state: any = {
		lighting = {
			clock = r2(lighting.ClockTime),
			latitude = r2(lighting.GeographicLatitude),
			brightness = r2(lighting.Brightness),
			ambient = colorList(lighting.Ambient),
			outdoor = colorList(lighting.OutdoorAmbient),
			exposure = r2(lighting.ExposureCompensation),
			shiftTop = colorList(lighting.ColorShift_Top),
			fogColor = colorList(lighting.FogColor),
			fogStart = r2(lighting.FogStart),
			fogEnd = r2(lighting.FogEnd),
		},
	}
	local effects = {}
	for _, child in lighting:GetChildren() do
		if child:IsA("Sky") then
			state.sky = {
				faces = {
					assetIdOf(readProperty(child, "SkyboxRt")) or 0, assetIdOf(readProperty(child, "SkyboxLf")) or 0, assetIdOf(readProperty(child, "SkyboxUp")) or 0,
					assetIdOf(readProperty(child, "SkyboxDn")) or 0, assetIdOf(readProperty(child, "SkyboxBk")) or 0, assetIdOf(readProperty(child, "SkyboxFt")) or 0,
				},
			}
		elseif child:IsA("Atmosphere") then
			state.atmosphere = { density = r3(child.Density), haze = r3(child.Haze), color = colorList(child.Color) }
		elseif child:IsA("BloomEffect") and child.Enabled then
			table.insert(effects, { kind = "bloom", intensity = r3(child.Intensity), threshold = r3(child.Threshold) })
		elseif child:IsA("ColorCorrectionEffect") and child.Enabled then
			table.insert(effects, { kind = "color", brightness = r3(child.Brightness), contrast = r3(child.Contrast), saturation = r3(child.Saturation), tint = colorList(child.TintColor) })
		end
	end
	state.effects = effects
	return state
end

-- runtime additions are fingerprinted so each one only uploads once across all servers

local TWO_32 = 4294967296

-- plain multiplication loses bits past 2^53
local function mul32(a: number, b: number): number
	local high = math.floor(a / 65536)
	local low = a % 65536
	return ((high * b % 65536) * 65536 + low * b) % TWO_32
end

local function hashString(text: string): (number, number)
	local a, b = 2166136261, 0x2f1b4d63
	for i = 1, #text do
		local byte = string.byte(text, i)
		a = mul32(bit32.bxor(a, byte), 16777619)
		b = bit32.bxor(mul32(b, 16777619), byte)
	end
	return a, b
end

-- deterministic: dictionary keys are sorted
local function serialize(value: any, out: { string })
	if type(value) == "table" then
		if #value > 0 or next(value) == nil then
			table.insert(out, "[")
			for _, item in value do
				serialize(item, out)
				table.insert(out, ",")
			end
			table.insert(out, "]")
		else
			local keys = {}
			for key in value do
				table.insert(keys, key)
			end
			table.sort(keys)
			table.insert(out, "{")
			for _, key in keys do
				table.insert(out, key)
				table.insert(out, "=")
				serialize(value[key], out)
				table.insert(out, ",")
			end
			table.insert(out, "}")
		end
	elseif value == 0 then
	-- avoid printing -0
		table.insert(out, "0")
	else
		table.insert(out, tostring(value))
	end
end

local function pivotOf(root: Instance): CFrame?
	if root:IsA("PVInstance") then
		return (root :: any):GetPivot()
	end
	return nil
end

local function createGeometryCollector(config, deps)
	local collector = {
		stats = { fingerprints = 0, templates = 0, parts = 0, skipped = 0, batches = 0, failed = 0, maxSliceMs = 0, maxListMs = 0 },
	}
	local waiting = {} -- { root, list, callback }
	local held = {} -- fingerprint -> { fp, root, list, parts }
	local heldOrder = {} -- oldest first
	local heldParts = 0
	local assigned: string? = nil
	local uploading = false
	local stopped = false
	local stopAt = math.huge
	local lastSend = -math.huge

	local function halted(): boolean
		return stopped or deps.clock() >= stopAt
	end

	local sliceStart = deps.clock()
	local function maybeYield()
		local sliceMs = (deps.clock() - sliceStart) * 1000
		if sliceMs >= config.geometryBudgetMs then
			collector.stats.maxSliceMs = math.max(collector.stats.maxSliceMs, sliceMs)
			deps.yield()
			sliceStart = deps.clock()
		end
	end

	-- parts are listed now, since the root may be destroyed before its turn
	function collector.add(root: Instance, callback: (fp: string, parts: number) -> ())
		local listStart = deps.clock()
		local list = partsOf(root)
		collector.stats.maxListMs = math.max(collector.stats.maxListMs, (deps.clock() - listStart) * 1000)
		table.insert(waiting, { root = root, list = list, callback = callback })
	end

	local function hold(item)
		if held[item.fp] then
			return
		end
		held[item.fp] = item
		table.insert(heldOrder, item)
		heldParts += item.parts
		while heldParts > config.maxHeldParts and #heldOrder > 1 do
			local oldest = table.remove(heldOrder, 1)
			if oldest.fp == assigned and uploading then
				table.insert(heldOrder, oldest)
				break
			end
			held[oldest.fp] = nil
			heldParts -= oldest.parts
		end
	end

	local function fingerprint(item): string?
		local pivot = pivotOf(item.root)
		local a, b, count = 0, 0, 0
		for index, inst in item.list do
			if halted() then
				return nil
			end
			if inst:IsA("BasePart") and inst.Transparency < 1 then
			-- coarser than the upload, so float noise from moving a clone rarely changes it
				local row = encodePart(inst, pivot)
				for i = 2, 4 do
					row[i] = math.round(row[i] * 20)
				end
				for i = 5, 8 do
					row[i] = math.round(row[i] * 1000)
				end
				local out = {}
				serialize(row, out)
				local ha, hb = hashString(table.concat(out))
				a = (a + ha) % TWO_32
				b = (b + hb) % TWO_32
				count += 1
			end
			if index % 32 == 0 then
				maybeYield()
			end
		end
		return string.format("%08x%08x-%d", a, b, count), count
	end

	function collector.held(): { string }
		local list = {}
		for i = #heldOrder, math.max(1, #heldOrder - 49), -1 do
			table.insert(list, heldOrder[i].fp)
		end
		return list
	end

	function collector.assign(fp: any)
		if type(fp) == "string" and held[fp] and not uploading then
			assigned = fp
		end
	end

	local function sendBatch(body): boolean
		local elapsed = deps.clock() - lastSend
		if elapsed < config.geometrySendSeconds then
			deps.wait(config.geometrySendSeconds - elapsed)
		end
		for attempt = 1, 3 do
			if halted() then
				return false
			end
			lastSend = deps.clock()
			local ok = deps.post("/v1/geometry/parts", body)
			if ok then
				collector.stats.batches += 1
				return true
			end
			deps.wait(config.geometrySendSeconds * 2 ^ attempt)
		end
		return false
	end

	local function upload(item): boolean
		local batch = {}
		local named = {}
		local partIndex = 0
		local seq = 0
		local root = item.root
		local pivot = if root:IsA("PVInstance") then fullCFrame((root :: any):GetPivot()) else nil

		local function send(done: boolean): boolean
			local body = {
				recordingId = deps.recordingId,
				fp = item.fp,
				seq = seq,
				done = done,
				pivot = pivot,
				parts = batch,
				named = named,
			}
			if not sendBatch(body) then
				return false
			end
			seq += 1
			batch = {}
			named = {}
			sliceStart = deps.clock()
			return true
		end

		for index, inst in item.list do
			if halted() then
				return false
			end
			if inst:IsA("BasePart") then
				if inst.Transparency >= 1 then
					collector.stats.skipped += 1
				else
					table.insert(batch, encodePart(inst))
					collector.stats.parts += 1
					local trackedName = deps.tracked and deps.tracked[inst]
					if trackedName then
						named[trackedName] = partIndex
					end
					partIndex += 1
				end
				if #batch >= config.geometryBatchParts and not send(false) then
					return false
				end
			end
			if index % 32 == 0 then
				maybeYield()
			end
		end
		return send(true)
	end

	function collector.run()
		if uploading then
			return
		end
		uploading = true
		sliceStart = deps.clock()
		-- a closing server only finishes uploads
		while not halted() and stopAt == math.huge do
			local item = table.remove(waiting, 1)
			if not item then
				break
			end
			local fp, count = fingerprint(item)
			if fp then
				collector.stats.fingerprints += 1
				hold({ fp = fp, root = item.root, list = item.list, parts = count })
				item.callback(fp, count)
			end
		end
		local fp = assigned
		if fp and held[fp] and not halted() then
			if upload(held[fp]) then
				collector.stats.templates += 1
				local item = held[fp]
				held[fp] = nil
				heldParts -= item.parts
				table.remove(heldOrder, table.find(heldOrder, item))
			else
				collector.stats.failed += 1
			end
		end
		if assigned == fp then
			assigned = nil
		end
		uploading = false
	end

	function collector.busy(): boolean
		return uploading
	end

	function collector.hasWork(): boolean
		return #waiting > 0 or assigned ~= nil
	end

	function collector.stop(seconds: number?)
		if seconds then
			stopAt = math.min(stopAt, deps.clock() + seconds)
		else
			stopped = true
		end
	end

	return collector
end

-- finds parts that move on their own, like doors and elevators. each part is compared with where it
-- was first seen, so slow movement is still caught and physics jitter isn't
local function createMoverFinder(config, deps)
	local finder = { stats = { parts = 0, passes = 0, lastPassSeconds = 0, found = 0 } }
	local parts, homes, seen = {}, {}, {}
	local indexOf: { [Instance]: number } = {}
	local continuing: { [Instance]: boolean } = {}
	local claimed: { [Instance]: boolean } = {}
	local pending = {} -- { list, at }, added a slice at a time
	local cursor = 1
	local passStart = deps.clock()

	local function addPart(part: BasePart, home: CFrame?, isContinuing: boolean?)
		if indexOf[part] or claimed[part] or part:IsA("Terrain") or (deps.isExcluded and deps.isExcluded(part)) then
			return
		end
		local index = #parts + 1
		parts[index], homes[index], seen[index] = part, home or part.CFrame, deps.clock()
		indexOf[part] = index
		continuing[part] = isContinuing or nil
		finder.stats.parts = index
	end

	local function removeAt(index: number)
		local part = parts[index]
		local last = #parts
		indexOf[part] = nil
		continuing[part] = nil
		if index ~= last then
			parts[index], homes[index], seen[index] = parts[last], homes[last], seen[last]
			indexOf[parts[index]] = index
		end
		parts[last], homes[last], seen[last] = nil, nil, nil
		finder.stats.parts = last - 1
	end

	function finder.addTree(root: Instance)
		if root:IsA("BasePart") then
			addPart(root)
		end
		table.insert(pending, { list = root:GetDescendants(), at = 1 })
	end

	-- like addTree, but immediately, before anything has had a chance to move
	function finder.addTreeNow(root: Instance)
		for _, inst in root:GetDescendants() do
			if inst:IsA("BasePart") then
				addPart(inst)
			end
		end
	end

	-- isContinuing skips drawing the part going back home first
	function finder.add(part: BasePart, home: CFrame?, isContinuing: boolean?)
		claimed[part] = nil
		addPart(part, home, isContinuing)
	end

	function finder.remove(part: Instance)
		claimed[part] = nil
		local index = indexOf[part]
		if index then
			removeAt(index)
			if cursor > #parts then
				cursor = 1
			end
		end
	end

	function finder.claim(part: Instance)
		claimed[part] = true
		local index = indexOf[part]
		if index then
			removeAt(index)
		end
	end

	function finder.homeOf(part: Instance): CFrame?
		local index = indexOf[part]
		return if index then homes[index] else nil
	end

	local function hasMoved(part: BasePart, cf: CFrame, home: CFrame): boolean
		local threshold = config.moverThreshold
		if (cf.Position - home.Position).Magnitude > threshold then
			return true
		end
		-- turning moves the ends of a long part furthest, so allow less angle for bigger parts
		local reach = math.max(part.Size.Magnitude / 2, 1)
		local limit = math.cos(threshold / reach)
		return cf.LookVector:Dot(home.LookVector) < limit or cf.UpVector:Dot(home.UpVector) < limit
	end

	-- returns { part, home, seenAt } for each part that moved
	function finder.step(budget: number)
		local started = deps.clock()
		local deadline = started + budget
		local found = {}
		local checked = 0

		while #pending > 0 do
			local batch = pending[1]
			local list = batch.list
			while batch.at <= #list do
				local inst = list[batch.at]
				batch.at += 1
				if inst:IsA("BasePart") then
					addPart(inst)
				end
				if batch.at % 64 == 0 and deps.clock() > deadline then
					return found
				end
			end
			table.remove(pending, 1)
		end

		local now = started
		local total = #parts
		while #parts > 0 do
			if cursor > #parts then
				cursor = 1
				finder.stats.passes += 1
				finder.stats.lastPassSeconds = now - passStart
				passStart = now
			end
			local part = parts[cursor]
			local cf = part.CFrame
			local home = homes[cursor]
			-- most parts haven't moved at all, which is the cheapest check
			if cf == home or not hasMoved(part, cf, home) then
				seen[cursor] = now
				cursor += 1
			else
				table.insert(found, { part = part, home = home, seenAt = if continuing[part] then nil else seen[cursor] })
				finder.stats.found += 1
				claimed[part] = true
				removeAt(cursor)
			end
			checked += 1
			if checked >= total then
				break
			end
			if checked % 32 == 0 then
				now = deps.clock()
				if now > deadline then
					break
				end
			end
		end
		return found
	end

	return finder
end

local function createSession(config, deps)
	local session = {
		recordingId = deps.recordingId,
		flushSoon = false,
		stats = { records = 0, dropped = 0, chunksSent = 0, chunksFailed = 0, samples = 0, sampleMsTotal = 0, sampleMsMax = 0, movers = 0, moversSkipped = 0 },
	}

	local startedAt = deps.clock()
	local tickHz = config.sampleHz
	local events = {}
	local customEvents = 0
	local tracks = {}
	local keptSamples = 0
	local pendingChunks = {}
	local nextSeq = 0
	local droppedSinceChunk = 0
	local sending = false
	local chunkStartTick = 0
	local snapshotScenes, snapshotSpawns = {}, {}
	local snapshotRounds = {}
	local snapshotLighting = nil
	local lastLighting = nil
	local lastLightingJson = nil
	local warnedLighting = false

	local nextSubjectId = 1
	local playerIds: { [any]: number } = {}
	local credits: { [any]: { by: any, at: number } } = {}

	local nextSceneId = 1
	local activeScenes: { [Instance]: { id: number, path: string, pivot: { number }?, fp: string?, connections: { RBXScriptConnection } } } = {}
	local nextSpawnId = 1
	-- `players` maps each player to their team name, or true
	local nextRoundId = 1
	local activeRounds: { [number]: { id: number, name: string, players: { [any]: string | boolean }, hadPlayers: boolean } } = {}
	local roundCount = 0
	local warnedRounds = false
	-- "game" holds reports with no player
	local reportTimes: { [any]: { number } } = {}
	-- seconds into the recording, for Dahlia.Rewind.watch
	local lastDeaths: { [any]: number } = {}
	local activeSpawns: { [Instance]: { id: number, scene: number, path: string, pivot: { number }?, fp: string? } } = {}

	-- { id, instance, radius, last, restTick, samples, mover? }
	local objects = {}
	local finder = nil
	local moverOf: { [Instance]: any } = {}
	local moverCount = 0
	local checkCursor = 1
	local playerPositions: { Vector3 } = {}
	local connections = {}
	local finished = false
	local windowSampleMax = 0
	local lastGeometryBatches = 0

	local function now(): number
		return deps.clock() - startedAt
	end

	local function currentTick(): number
		return math.round(now() * tickHz)
	end

	local function emit(name: string, subject: number?, payload)
		if #events >= config.maxBufferedRecords then
			droppedSinceChunk += 1
			session.stats.dropped += 1
			return
		end
		-- arrays can't hold nil, so 0 means no subject and false means no payload
		table.insert(events, { r2(now() - chunkStartTick / tickHz), name, subject or 0, if payload == nil then false else payload })
		session.stats.records += 1
	end

	local function hasRoom(): boolean
		if keptSamples >= config.maxBufferedRecords then
			droppedSinceChunk += 1
			session.stats.dropped += 1
			return false
		end
		keptSamples += 1
		session.stats.records += 1
		return true
	end

	local function newTrack(subject: number, kind: number, radius: number?)
		local track = {
			subject = subject,
			kind = kind,
			ticks = {},
			xs = {},
			ys = {},
			zs = {},
			yaws = {},
			qs = {},
			states = {},
			lastTick = -1,
			lastState = nil,
			gone = false,
		}
		if kind == Format.TRACK.YAW then
			track.simplifier = Format.createSimplifier(config.toleranceStuds, config.yawTolerance, config.pathWindow, function(tick, x, y, z, yaw)
				if hasRoom() then
					local index = #track.ticks + 1
					track.ticks[index], track.xs[index], track.ys[index], track.zs[index], track.yaws[index] = tick, x, y, z, yaw
				end
			end)
		else
			local reach = math.max(radius or 1, 1)
			track.simplifier = Format.createPoseSimplifier(config.moverTolerance, config.moverTolerance / reach, config.pathWindow, function(tick, x, y, z, qx, qy, qz, qw)
				if hasRoom() then
					local index = #track.ticks + 1
					track.ticks[index], track.xs[index], track.ys[index], track.zs[index] = tick, x, y, z
					local qs = track.qs
					qs[#qs + 1], qs[#qs + 2], qs[#qs + 3], qs[#qs + 4] = qx, qy, qz, qw
				end
			end)
		end
		tracks[subject] = track
		return track
	end

	local function setState(track, tick: number, state: number)
		if track.lastState ~= state then
			track.lastState = state
			table.insert(track.states, tick)
			table.insert(track.states, state)
		end
	end

	local function cleanValue(value, depth: number)
		if type(value) == "string" then
			return sanitizeName(value, deps.players)
		elseif type(value) == "table" and depth > 0 then
			local out = {}
			for key, item in value do
				out[if type(key) == "string" then sanitizeName(key, deps.players) else key] = cleanValue(item, depth - 1)
			end
			return out
		elseif type(value) == "number" or type(value) == "boolean" then
			return value
		end
		return nil
	end

	function session.event(name: string, payload, player)
		if finished or type(name) ~= "string" or customEvents >= config.maxEventsPerChunk then
			return
		end
		local clean = cleanValue(payload, 3)
		if clean ~= nil and #HttpService:JSONEncode(clean) > config.maxEventBytes then
			clean = nil
		end
		customEvents += 1
		emit("game." .. sanitizeName(string.sub(name, 1, 64), deps.players), player and playerIds[player], clean)
	end

	function session.credit(victim, attacker)
		if finished or victim == nil or attacker == nil or victim == attacker then
			return
		end
		credits[victim] = { by = attacker, at = deps.clock() }
	end

	local function cleanTeam(team): string | boolean
		if type(team) == "string" and team ~= "" then
			return sanitizeName(string.sub(team, 1, 32), deps.players)
		end
		return true
	end

	-- json can't tell an empty table from an empty list, so `teams` is omitted when empty
	local function membersOf(round)
		local players, teams, teamCount = {}, {}, 0
		for player, team in round.players do
			local id = playerIds[player]
			if id then
				table.insert(players, id)
				if type(team) == "string" then
					if not teams[team] then
						teams[team] = {}
						teamCount += 1
					end
					table.insert(teams[team], id)
				end
			end
		end
		table.sort(players)
		return players, if teamCount > 0 then teams else nil
	end

	local function endRound(round, result)
		if not activeRounds[round.id] then
			return
		end
		activeRounds[round.id] = nil
		roundCount -= 1
		emit("dahlia.round.end", nil, { id = round.id, result = result })
	end

	-- past maxRoundTeams, new teams become none
	local function teamIn(round, team): string | boolean
		local clean = cleanTeam(team)
		if type(clean) ~= "string" then
			return true
		end
		local teams = {}
		local count = 0
		for _, other in round.players do
			if type(other) == "string" and not teams[other] then
				teams[other] = true
				count += 1
			end
		end
		return if teams[clean] or count < config.maxRoundTeams then clean else true
	end

	local function joinRound(round, player, team)
		if not activeRounds[round.id] or player == nil then
			return
		end
		local clean = teamIn(round, team)
		if round.players[player] == clean then
			return
		end
		round.players[player] = clean
		round.hadPlayers = true
		local id = playerIds[player]
		if id then
			emit("dahlia.round.join", id, { round = round.id, team = if type(clean) == "string" then clean else nil })
		end
	end

	local function leaveRound(round, player)
		if not activeRounds[round.id] or round.players[player] == nil then
			return
		end
		round.players[player] = nil
		local id = playerIds[player]
		if id then
			emit("dahlia.round.leave", id, { round = round.id })
		end
	end

	local noRound = {
		add = function() end,
		remove = function() end,
		finish = function() end,
	}

	-- returns a no-op handle when not recording, so game code never breaks
	function session.round(options)
		if finished or type(options) ~= "table" then
			return noRound
		end
		if roundCount >= config.maxActiveRounds then
			if not warnedRounds then
				warnedRounds = true
				warn(`[Dahlia] more than {config.maxActiveRounds} rounds open at once. Call :finish() on rounds that are over.`)
			end
			return noRound
		end
		local round = {
			id = nextRoundId,
			name = sanitizeName(string.sub(if type(options.name) == "string" then options.name else "Round", 1, 64), deps.players),
			players = {},
			hadPlayers = false,
		}
		nextRoundId += 1
		roundCount += 1
		activeRounds[round.id] = round
		if type(options.teams) == "table" then
			for team, members in options.teams do
				if type(members) == "table" then
					for _, player in members do
						round.players[player] = teamIn(round, team)
					end
				end
			end
		end
		if type(options.players) == "table" then
			for _, player in options.players do
				if round.players[player] == nil then
					round.players[player] = true
				end
			end
		end
		round.hadPlayers = next(round.players) ~= nil
		local players, teams = membersOf(round)
		emit("dahlia.round.start", nil, { id = round.id, name = round.name, players = players, teams = teams })

		return {
			add = function(_, player, team)
				joinRound(round, player, team)
			end,
			remove = function(_, player)
				leaveRound(round, player)
			end,
			finish = function(_, result)
				if not activeRounds[round.id] then
					return
				end
				local clean = cleanValue(result, 2)
				if clean ~= nil and #HttpService:JSONEncode(clean) > config.maxEventBytes then
					clean = nil
				end
				endRound(round, clean)
			end,
		}
	end

	local function underLimit(reporter): boolean
		local key = reporter or "game"
		local limit = if reporter then config.maxReportsPerMinute else config.maxGameReportsPerMinute
		local now = deps.clock()
		local times = reportTimes[key] or {}
		local recent = {}
		for _, at in times do
			if now - at < 60 then
				table.insert(recent, at)
			end
		end
		if #recent >= limit then
			reportTimes[key] = recent
			return false
		end
		table.insert(recent, now)
		reportTimes[key] = recent
		return true
	end

	function session.report(kind: string, reporter, target, reason, details): boolean
		if finished or (kind ~= "player" and kind ~= "bug") then
			return false
		end
		if not underLimit(reporter) then
			return false
		end
		local clean = cleanValue(details, 2)
		if clean ~= nil and (type(clean) ~= "table" or #HttpService:JSONEncode(clean) > config.maxEventBytes) then
			clean = nil
		end
		local label = if type(reason) == "string" and reason ~= "" then reason else kind
		emit("dahlia.report", reporter and playerIds[reporter], {
			kind = kind,
			target = target and playerIds[target] or nil,
			reason = sanitizeName(string.sub(label, 1, 64), deps.players),
			details = clean,
		})
		session.flushSoon = true
		return true
	end

	function session.elapsed(): number
		return now()
	end

	function session.lastDeath(player): number?
		return lastDeaths[player]
	end

	-- a round with no players left in the server is over
	local function roundsAfterLeaving(player)
		for _, round in activeRounds do
			if round.players[player] ~= nil then
				round.players[player] = nil
				if round.hadPlayers and next(round.players) == nil then
					endRound(round, nil)
				end
			end
		end
	end

	-- whoever was credited recently, or the "creator" ObjectValue classic weapons use
	local function killerOf(player, humanoid): number?
		local killer = nil
		local credit = credits[player]
		if credit and deps.clock() - credit.at <= config.creditSeconds then
			killer = credit.by
		else
			local ok, value = pcall(function()
				local tag = humanoid:FindFirstChild("creator")
				return tag and tag.Value
			end)
			killer = if ok then value else nil
		end
		credits[player] = nil
		if killer == nil or killer == player then
			return nil
		end
		return playerIds[killer]
	end

	local function watchCharacter(player, character)
		local humanoid = character:FindFirstChildOfClass("Humanoid") or character:WaitForChild("Humanoid", 10)
		if not humanoid or not humanoid:IsA("Humanoid") then
			return
		end
		-- not stored in `connections`, as it dies with the character
		humanoid.Died:Connect(function()
			local id = playerIds[player]
			if id and not finished then
				lastDeaths[player] = now()
				local root = character:FindFirstChild("HumanoidRootPart")
				local position = if root and root:IsA("BasePart") then root.Position else Vector3.zero
				emit("dahlia.death", id, { x = r2(position.X), y = r2(position.Y), z = r2(position.Z), killer = killerOf(player, humanoid) })
			end
		end)
	end

	local function onPlayerAdded(player)
		if playerIds[player] then
			return
		end
		local id = nextSubjectId
		nextSubjectId += 1
		playerIds[player] = id
		emit("dahlia.join", id, { userId = player.UserId, name = player.Name, displayName = player.DisplayName })

		player.CharacterAdded:Connect(function(character)
			watchCharacter(player, character)
		end)
		if player.Character then
			task.spawn(watchCharacter, player, player.Character)
		end
	end

	local function onPlayerRemoving(player)
		local id = playerIds[player]
		credits[player] = nil
		reportTimes[player] = nil
		lastDeaths[player] = nil
		if id then
			roundsAfterLeaving(player)
			emit("dahlia.leave", id)
			playerIds[player] = nil
			if tracks[id] then
				tracks[id].gone = true
			end
		end
	end

	local function cframeOf(inst: any): CFrame?
		if typeof(inst) ~= "Instance" then
			return nil
		elseif inst:IsA("BasePart") then
			return inst.CFrame
		elseif inst:IsA("Model") then
			return inst:GetPivot()
		end
		return nil
	end

	local function isCharacterPart(part: Instance): boolean
		local model = part:FindFirstAncestorOfClass("Model")
		while model do
			if deps.players:GetPlayerFromCharacter(model) then
				return true
			end
			model = model:FindFirstAncestorOfClass("Model")
		end
		return false
	end

	local function subjectFor(player): (any, any)
		if config.subjectOf then
			local ok, subject = pcall(config.subjectOf, player)
			return if ok then subject else nil, nil
		end
		local character = player.Character
		return character and character:FindFirstChild("HumanoidRootPart"), character
	end

	local function samplePlayers()
		local absolute = currentTick()
		local tick = absolute - chunkStartTick
		table.clear(playerPositions)
		for player, id in playerIds do
			local subject, character = subjectFor(player)
			local cf = cframeOf(subject)
			local track = tracks[id]
			if cf then
				track = track or newTrack(id, Format.TRACK.YAW)
				table.insert(playerPositions, cf.Position)
				if tick > track.lastTick then
					track.lastTick = tick
					local humanoid = character and character:FindFirstChildOfClass("Humanoid")
					local state = if humanoid then humanoid:GetState().Value else Format.STATE_NONE
					setState(track, tick, state)
					local look = cf.LookVector
					local yaw = math.atan2(-look.X, -look.Z)
					track.simplifier.push(tick, cf.X, cf.Y, cf.Z, yaw)
					if deps.onPlayerSample then
						deps.onPlayerSample(player, absolute, cf.X, cf.Y, cf.Z, yaw, state)
					end
				end
			elseif track then
				setState(track, tick, Format.STATE_ABSENT)
				if deps.onPlayerSample then
					deps.onPlayerSample(player, absolute, nil, nil, nil, nil, Format.STATE_ABSENT)
				end
			end
		end
	end

	local function isCharacter(inst: Instance): boolean
		return deps.players:GetPlayerFromCharacter(inst) ~= nil or inst:FindFirstChildOfClass("Humanoid") ~= nil
	end

	local function hasAtLeastParts(root: Instance, minimum: number): boolean
		local count = if root:IsA("BasePart") then 1 else 0
		if count >= minimum then
			return true
		end
		for _, inst in root:GetDescendants() do
			if inst:IsA("BasePart") then
				count += 1
				if count >= minimum then
					return true
				end
			end
		end
		return false
	end

	local function findTemplate(name: string): (Instance?, string?)
		for _, folder in config.sceneFolders do
			local template = folder:FindFirstChild(name)
			if template then
				return template, folder.Name .. "/" .. name
			end
		end
		return nil, nil
	end

	local function watchSceneSpawns(root: Instance, scene)
		local spawnCount = 0

		table.insert(scene.connections, root.ChildAdded:Connect(function(added)
			if not (added:IsA("Model") or added:IsA("Folder") or added:IsA("BasePart")) then
				return
			end
			if isCharacter(added) or spawnCount >= config.maxSceneSpawns then
				return
			end
			-- scripts may parent an empty model and fill it after, so wait a moment
			task.delay(config.spawnSettleSeconds, function()
				if finished or added.Parent ~= root or spawnCount >= config.maxSceneSpawns then
					return
				end
				if not hasAtLeastParts(added, config.minSpawnParts) then
					return
				end
				spawnCount += 1
				local id = nextSpawnId
				nextSpawnId += 1
				local path = "Spawned/" .. scene.path .. "/" .. sanitizeName(added.Name, deps.players)
				local pivot = if added:IsA("PVInstance") then fullCFrame((added :: any):GetPivot()) else nil
				activeSpawns[added] = { id = id, scene = scene.id, path = path, pivot = pivot }
				emit("dahlia.spawn.add", nil, { scene = scene.id, id = id, path = path, pivot = pivot })
				if finder then
					finder.addTree(added)
				end
				if deps.collector then
					local spawn = activeSpawns[added]
					deps.collector.add(added, function(fp)
						if not finished then
							spawn.fp = fp
							emit("dahlia.fingerprint", nil, { spawn = id, fp = fp })
						end
					end)
				end
			end)
		end))

		table.insert(scene.connections, root.ChildRemoved:Connect(function(removed)
			local spawn = activeSpawns[removed]
			if spawn then
				activeSpawns[removed] = nil
				emit("dahlia.spawn.remove", nil, { id = spawn.id })
			end
		end))
	end

	local function onWorldChildAdded(child: Instance)
		if not (child:IsA("Model") or child:IsA("Folder")) or isCharacter(child) then
			return
		end
		local template, templatePath = findTemplate(child.Name)
		if not template and not hasAtLeastParts(child, config.minSceneParts) then
			return
		end

		local path = templatePath or ("Live/" .. sanitizeName(child.Name, deps.players))
		local id = nextSceneId
		nextSceneId += 1
		local pivot = if child:IsA("Model") then fullCFrame(child:GetPivot()) else nil
		local scene = { id = id, path = path, pivot = pivot, connections = {} }
		activeScenes[child] = scene
		emit("dahlia.scene.start", nil, { id = id, path = path, pivot = pivot })
		watchSceneSpawns(child, scene)
		task.delay(config.spawnSettleSeconds, function()
			if finder and not finished and activeScenes[child] == scene then
				finder.addTree(child)
			end
		end)

		-- scenes from templates are already in the saved map. only script-built ones need collecting
		if deps.collector and not template then
			deps.collector.add(child, function(fp)
				if not finished then
					scene.fp = fp
					emit("dahlia.fingerprint", nil, { scene = id, fp = fp })
				end
			end)
		end
	end

	local function onWorldChildRemoved(child: Instance)
		local scene = activeScenes[child]
		if scene then
			emit("dahlia.scene.end", nil, { id = scene.id })
			activeScenes[child] = nil
			for _, connection in scene.connections do
				connection:Disconnect()
			end
			for instance, spawn in activeSpawns do
				if spawn.scene == scene.id then
					activeSpawns[instance] = nil
				end
			end
		end
	end

	local function reachOf(instance: Instance): number
		if instance:IsA("BasePart") then
			return instance.Size.Magnitude / 2
		elseif instance:IsA("Model") then
			local _, size = instance:GetBoundingBox()
			return size.Magnitude / 2
		end
		return 1
	end

	local function nearestPlayer(position: Vector3): number
		local nearest = math.huge
		for _, at in playerPositions do
			nearest = math.min(nearest, (at - position).Magnitude)
		end
		return nearest
	end

	local function pushPose(object, track, tick: number, cf: CFrame)
		local qx, qy, qz, qw = Format.quaternion(cf)
		track.simplifier.push(tick, cf.X, cf.Y, cf.Z, qx, qy, qz, qw)
		object.last = cf
	end

	-- when something starts moving again, its last resting moment is pushed first so it doesn't drift
	local function sampleObjects()
		local tick = currentTick() - chunkStartTick
		for _, object in objects do
			local cf = cframeOf(object.instance)
			if not cf then
				continue
			end
			local track = tracks[object.id] or newTrack(object.id, Format.TRACK.POSE, object.radius)
			if tick <= track.lastTick then
				continue
			end
			track.lastTick = tick
			object.samples += 1
			-- far from players it can be less exact. checked occasionally since it's slow
			if object.samples % 10 == 1 and #playerPositions > 0 then
				local distance = nearestPlayer(cf.Position)
				local scale = if distance < config.moverNearStuds then 1 elseif distance < config.moverFarStuds then 2.5 else 5
				if scale ~= object.scale then
					object.scale = scale
					local tolerance = config.moverTolerance * scale
					track.simplifier.setTolerance(tolerance, tolerance / math.max(object.radius, 1))
				end
			end
			if object.last and cf:FuzzyEq(object.last, 0.001) then
				object.restTick = tick
				continue
			end
			if object.restTick and object.last then
				pushPose(object, track, object.restTick, object.last)
			end
			object.restTick = nil
			pushPose(object, track, tick, cf)
		end
	end

	local function endMover(object)
		local index = table.find(objects, object)
		if not index then
			return
		end
		table.remove(objects, index)
		moverOf[object.instance] = nil
		moverCount -= 1
		emit("dahlia.mover.end", nil, { id = object.id })
		if tracks[object.id] then
			tracks[object.id].gone = true
		end
	end

	-- seenAt is the last time the part was at home, or nil when continuing an earlier move
	local function promote(part: BasePart, home: CFrame, seenAt: number?)
		local root = (part.AssemblyRootPart or part) :: BasePart
		if moverOf[root] then
			finder.claim(part)
			return
		end
		if moverCount >= config.maxMovers then
			session.stats.moversSkipped += 1
			return
		end
		local rootNow = root.CFrame
		local rootHome = home * part.CFrame:ToObjectSpace(rootNow)
		local members = root:GetConnectedParts(true)
		if not table.find(members, root) then
			table.insert(members, root)
		end
		local visible = false
		local rels = {}
		local list = {}
		local radius = 1
		for index, member in members do
			if isCharacterPart(member) then
			-- players are recorded already. keep it claimed so it isn't checked again
				finder.claim(part)
				return
			end
			if member.Transparency < 1 then
				visible = true
			end
			local rel = rootNow:ToObjectSpace(member.CFrame)
			rels[index] = rel
			radius = math.max(radius, rel.Position.Magnitude + member.Size.Magnitude / 2)
			if index <= config.maxMoverParts then
				local size = member.Size
				local qx, qy, qz, qw = Format.quaternion(rel)
				for _, value in { r2(rel.X), r2(rel.Y), r2(rel.Z), r5(qx), r5(qy), r5(qz), r5(qw), r2(size.X), r2(size.Y), r2(size.Z) } do
					table.insert(list, value)
				end
			end
		end
		for _, member in members do
			finder.claim(member)
		end
		if not visible then
			return
		end

		local id = nextSubjectId
		nextSubjectId += 1
		local object = { id = id, instance = root, radius = radius, samples = 0, members = members, rels = rels, home = rootHome, mover = true }
		table.insert(objects, object)
		moverOf[root] = object
		moverCount += 1
		session.stats.movers += 1
		emit("dahlia.mover", nil, { id = id, home = fullCFrame(rootHome), parts = list })
		local track = newTrack(id, Format.TRACK.POSE, radius)
		if seenAt then
		-- hold it at home until it was last seen there, rather than jumping when the sweep noticed
			local tick = math.min(math.round((seenAt - startedAt) * tickHz) - chunkStartTick, currentTick() - chunkStartTick - 1)
			if tick >= 0 then
				pushPose(object, track, tick, rootHome)
				track.lastTick = tick
			end
		end
	end

	-- e.g. a weld broke. its parts go back to the finder with their old homes
	local function splitMover(object)
		endMover(object)
		for index, member in object.members do
			if member.Parent ~= nil then
				finder.add(member, object.home * object.rels[index], true)
			end
		end
	end

	-- one mover per sample, so big assemblies aren't read every tick
	local function checkMovers()
		local count = #objects
		if count == 0 then
			return
		end
		if checkCursor > count then
			checkCursor = 1
		end
		local object = objects[checkCursor]
		checkCursor += 1
		if not object.mover then
			return
		end
		local root = object.instance
		if root.Parent == nil then
			endMover(object)
			return
		end
		for _, member in object.members do
			local assemblyRoot = member.AssemblyRootPart
			if member.Parent == nil or (assemblyRoot and assemblyRoot ~= root) then
				splitMover(object)
				return
			end
		end
	end

	function session.sweepMovers()
		if not finder or finished then
			return
		end
		for _, found in finder.step(config.moverSweepMs / 1000) do
			promote(found.part, found.home, found.seenAt)
		end
	end

	function session.sampleLighting()
		if not deps.lighting then
			return
		end
		-- a property that can't be read here must never stop the recording
		local ok, state = pcall(readLighting, deps.lighting)
		if not ok then
			if not warnedLighting then
				warnedLighting = true
				warn("[Dahlia] couldn't read lighting:", state)
			end
			return
		end
		local encoded = HttpService:JSONEncode(state)
		if encoded ~= lastLightingJson then
			if lastLightingJson then
				emit("dahlia.lighting", nil, state)
			else
				snapshotLighting = state
			end
			lastLightingJson = encoded
			lastLighting = state
		end
	end

	function session.sampleOnce()
		local begin = deps.clock()
		samplePlayers()
		sampleObjects()
		checkMovers()
		local elapsedMs = (deps.clock() - begin) * 1000
		session.stats.samples += 1
		session.stats.sampleMsTotal += elapsedMs
		session.stats.sampleMsMax = math.max(session.stats.sampleMsMax, elapsedMs)
		windowSampleMax = math.max(windowSampleMax, elapsedMs)
	end

	local function currentSnapshot()
		local scenes, spawns = {}, {}
		for _, scene in activeScenes do
			table.insert(scenes, { id = scene.id, path = scene.path, pivot = scene.pivot, fp = scene.fp })
		end
		for _, spawn in activeSpawns do
			table.insert(spawns, spawn)
		end
		local rounds = {}
		for _, round in activeRounds do
			local players, teams = membersOf(round)
			table.insert(rounds, { id = round.id, name = round.name, players = players, teams = teams })
		end
		table.sort(rounds, function(a, b)
			return a.id < b.id
		end)
		return scenes, spawns, rounds
	end

	local function sealChunk()
		local list = {}
		for subject, track in tracks do
			if track.simplifier then
				track.simplifier.flush()
			end
			if #track.ticks > 0 or #track.states > 0 then
				table.insert(list, if deps.keepDecoded then table.clone(track) else track)
			end
			if track.gone then
				tracks[subject] = nil
			end
		end
		if #list == 0 and #events == 0 and droppedSinceChunk == 0 then
			return
		end
		table.sort(list, function(a, b)
			return a.subject < b.subject
		end)
		local samples = session.stats.samples
		local stats = {
			sampleMsAvg = if samples > 0 then r3(session.stats.sampleMsTotal / samples) else 0,
			sampleMsMax = r3(windowSampleMax),
			players = #deps.players:GetPlayers(),
			movers = moverCount,
			moverParts = if finder then finder.stats.parts else nil,
			moverPassSeconds = if finder then r2(finder.stats.lastPassSeconds) else nil,
			frames = if deps.frameMonitor then deps.frameMonitor.take() else nil,
		}
		windowSampleMax = 0
		local geometry = deps.collector and deps.collector.stats
		if geometry then
			stats.geometryActive = geometry.batches > lastGeometryBatches
			lastGeometryBatches = geometry.batches
			stats.geometryMaxSliceMs = r2(geometry.maxSliceMs)
			stats.geometryMaxListMs = r2(geometry.maxListMs)
		end
		if deps.httpStats then
			stats.http = table.clone(deps.httpStats)
			stats.http.maxEncodeMs = r2(stats.http.maxEncodeMs)
		end
		local encodeStart = deps.clock()
		local header = {
			format = FORMAT_VERSION,
			seq = nextSeq,
			t0 = chunkStartTick / tickHz,
			tickHz = tickHz,
			-- twice the most the simplifier leaves between samples
			maxGapSeconds = config.pathWindow * 2 / tickHz,
			poseGapSeconds = 3600,
			toleranceStuds = config.toleranceStuds,
			scenes = snapshotScenes,
			spawns = snapshotSpawns,
			rounds = if #snapshotRounds > 0 then snapshotRounds else nil,
			lighting = snapshotLighting,
			events = events,
			held = if deps.collector then deps.collector.held() else nil,
			droppedRecords = droppedSinceChunk,
			stats = stats,
		}
		local bytes = buffer.tostring(Format.encodeChunk(HttpService:JSONEncode(header), list))
		if deps.httpStats then
			deps.httpStats.maxEncodeMs = math.max(deps.httpStats.maxEncodeMs, (deps.clock() - encodeStart) * 1000)
		end
		table.insert(pendingChunks, {
			seq = nextSeq,
			bytes = bytes,
			count = keptSamples + #events,
			header = header,
			tracks = if deps.keepDecoded then list else nil,
		})
		nextSeq += 1

		chunkStartTick = currentTick()
		for _, track in tracks do
			track.ticks, track.xs, track.ys, track.zs, track.yaws, track.qs, track.states = {}, {}, {}, {}, {}, {}, {}
			track.lastTick, track.lastState = -1, nil
		end
		for _, object in objects do
			object.last, object.restTick = nil, nil
		end
		events, customEvents, keptSamples, droppedSinceChunk = {}, 0, 0, 0
		snapshotScenes, snapshotSpawns, snapshotRounds = currentSnapshot()
		snapshotLighting = lastLighting

		-- if the backend is down, drop the oldest data instead of growing memory
		while #pendingChunks > config.maxPendingChunks do
			local oldest = table.remove(pendingChunks, 1)
			session.stats.dropped += oldest.count
		end
	end

	function session.flushOnce()
		sealChunk()
		if sending then
			return
		end
		sending = true
		while #pendingChunks > 0 do
			local chunk = pendingChunks[1]
			local ok, response = deps.postBinary("/v1/recordings/" .. session.recordingId .. "/chunks", chunk.bytes, chunk)
			if not ok then
				session.stats.chunksFailed += 1
				break
			end
			if type(response) == "table" then
				setFlushSeconds(config, response.flushSeconds)
				if deps.collector then
					deps.collector.assign(response.upload)
				end
				if deps.onAddons and response.addons ~= nil then
					deps.onAddons(response.addons)
				end
				if deps.onActions and response.actions ~= nil then
					deps.onActions(response.actions)
				end
			end
			-- the backend can turn recording off from any reply
			if type(response) == "table" and response.enabled == false then
				sending = false
				if deps.onDisabled then
					deps.onDisabled()
				end
				return
			end
			-- sealChunk may have dropped it while the request yielded
			local index = table.find(pendingChunks, chunk)
			if index then
				table.remove(pendingChunks, index)
			end
			session.stats.chunksSent += 1
		end
		sending = false
	end

	-- waits for any upload in flight, so the final records still get sent
	function session.drain(timeoutSeconds: number)
		local deadline = os.clock() + timeoutSeconds
		while sending and os.clock() < deadline do
			task.wait(0.1)
		end
		session.flushOnce()
	end

	function session.flushSeconds(): number
		return config.flushSeconds
	end

	function session.setFrameMonitor(monitor)
		deps.frameMonitor = monitor
	end

	session.objects = {}
	for _, instance in config.trackedObjects do
		local id = nextSubjectId
		nextSubjectId += 1
		table.insert(objects, { id = id, instance = instance, radius = reachOf(instance), samples = 0 })
		table.insert(session.objects, { id = id, name = sanitizeName(instance:GetFullName(), deps.players) })
	end

	-- where everything is when dahlia starts, which matches the saved map
	function session.snapshotHomes()
		if config.autoTrackMovers and not finder then
			finder = createMoverFinder(config, { clock = deps.clock, isExcluded = isCharacterPart })
			finder.addTreeNow(deps.world)
		end
	end

	function session.begin()
		table.insert(connections, deps.players.PlayerAdded:Connect(onPlayerAdded))
		table.insert(connections, deps.players.PlayerRemoving:Connect(onPlayerRemoving))
		for _, player in deps.players:GetPlayers() do
			onPlayerAdded(player)
		end

		table.insert(connections, deps.world.ChildAdded:Connect(onWorldChildAdded))
		table.insert(connections, deps.world.ChildRemoved:Connect(onWorldChildRemoved))

		if config.autoTrackMovers then
			if not finder then
				finder = createMoverFinder(config, { clock = deps.clock, isExcluded = isCharacterPart })
				finder.addTree(deps.world)
			end
			for _, object in objects do
				finder.claim(object.instance)
				for _, inst in object.instance:GetDescendants() do
					finder.claim(inst)
				end
			end
			table.insert(connections, deps.world.DescendantRemoving:Connect(function(inst)
				local mover = moverOf[inst]
				if mover then
					endMover(mover)
				end
				finder.remove(inst)
			end))
		end
	end

	function session.finish()
		finished = true
		for _, connection in connections do
			connection:Disconnect()
		end
		table.clear(connections)
		for _, scene in activeScenes do
			for _, connection in scene.connections do
				connection:Disconnect()
			end
		end
	end

	return session
end

-- bans from dahlia review, carried out here with Players:BanAsync. only bounded bans of a single
-- user are ever acted on
local MAX_BAN_SECONDS = 10 * 365 * 86400
local MAX_ACTIONS_PER_REPLY = 5

local function createActionHandler(deps)
	local seen = {}
	return function(actions)
		if type(actions) ~= "table" then
			return
		end
		for index, action in actions do
			if type(index) ~= "number" or index > MAX_ACTIONS_PER_REPLY then
				break
			end
			if type(action) ~= "table" or action.kind ~= "ban" or type(action.id) ~= "string" or #action.id > 64 or seen[action.id] then
				continue
			end
			local userId = action.userId
			if type(userId) ~= "number" or userId ~= userId or userId < 1 or userId % 1 ~= 0 then
				continue
			end
			local seconds = action.seconds
			if seconds ~= nil and (type(seconds) ~= "number" or seconds ~= seconds or seconds < 60 or seconds > MAX_BAN_SECONDS) then
				continue
			end
			seen[action.id] = true
			local display = if type(action.displayReason) == "string" then string.sub(action.displayReason, 1, 400) else ""
			local private = if type(action.privateReason) == "string" then string.sub(action.privateReason, 1, 1000) else "Dahlia Review"
			deps.spawn(function()
				local ok, err = pcall(function()
					deps.players:BanAsync({
						UserIds = { userId },
						Duration = if seconds then math.floor(seconds) else -1,
						DisplayReason = display,
						PrivateReason = private,
						ExcludeAltAccounts = false,
						ApplyToUniverse = true,
					})
				end)
				deps.post("/v1/actions/" .. action.id, {
					recordingId = deps.recordingId,
					ok = ok,
					error = if ok then nil else string.sub(tostring(err), 1, 300),
				})
			end)
		end
	end
end

local ADDON_NAMES = { review = "Review", reports = "Reports", rewind = "Rewind", ghosts = "Ghosts" }

-- warns when game code calls an add-on that's off or not on the team's plan
local function createAddonGuard(deps)
	local states = {} -- "on", "off" or "plan"
	local calls = {} -- first call to each add-on, named in its warning
	local warned = {}
	local warnedOnce = {}

	local function check(id)
		local state, call = states[id], calls[id]
		if state == "on" then
			warned[id] = nil
		end
		if call == nil or state == nil or state == "on" or warned[id] == state then
			return
		end
		warned[id] = state
		if state == "plan" then
			deps.warn(`[Dahlia] {call} · {ADDON_NAMES[id]} · Paid plans only · This add-on isn't on your plan, so the call does nothing. Upgrade to use it.`)
		else
			deps.warn(`[Dahlia] {call} · {ADDON_NAMES[id]} is off · Turn this add-on on in the game's Add-ons page to use it.`)
		end
	end

	local function once(key: string, message: string)
		if not warnedOnce[key] then
			warnedOnce[key] = true
			deps.warn(message)
		end
	end

	local guard = {}

	function guard.called(id: string, call: string)
		calls[id] = calls[id] or call
		check(id)
	end

	function guard.update(given)
		if type(given) ~= "table" then
			return
		end
		for id in ADDON_NAMES do
			local state = given[id]
			if state == "on" or state == "off" or state == "plan" then
				states[id] = state
				check(id)
			end
		end
	end

	-- in studio, this is usually allowStudio being off, or the command bar's own copy of the module
	function guard.idle(call: string)
		if deps.isStudio() then
			once("idle", `[Dahlia] {call} · Not recording · Dahlia isn't recording right now. Check that recording is on for the game.`)
		end
	end

	function guard.badArguments(call: string)
		once("arguments " .. call, `[Dahlia] {call} · Wrong arguments · Check what this call expects in the docs.`)
	end

	return guard
end

local addonGuard = createAddonGuard({
	warn = warn,
	isStudio = function()
		return RunService:IsStudio()
	end,
})

-- server side of the report buttons. client input is checked against the same lists and limits
local REPORT_ATTRIBUTE_BYTES = 1000

local function joinIds(ids: { any }): string
	local kept = {}
	for _, id in ids do
		if type(id) == "string" and string.match(id, "^[%w_]+$") and #id <= 64 then
			table.insert(kept, id)
		end
	end
	return string.sub(table.concat(kept, ","), 1, REPORT_ATTRIBUTE_BYTES)
end

local function createReportButtons(config, deps)
	local on = { review = false, reports = false }
	local warnedClient = false

	local folder = Instance.new("Folder")
	folder.Name = "DahliaReports"
	folder.Archivable = false
	folder:SetAttribute("playerReasons", joinIds(config.playerReportReasons))
	folder:SetAttribute("bugCategories", joinIds(config.bugCategories))
	folder:SetAttribute("review", false)
	folder:SetAttribute("reports", false)
	local remote = Instance.new("RemoteFunction")
	remote.Name = "Send"
	remote.Parent = folder

	local buttons = { folder = folder }

	-- ("player", target, reason) or ("bug", category)
	function buttons.handle(player, kind, first, second): boolean
		if kind == "player" then
			if not on.review or first == player or not table.find(deps.players:GetPlayers(), first)
			or type(second) ~= "string" or not table.find(config.playerReportReasons, second) then
				return false
			end
			return deps.report("player", player, first, second)
		elseif kind == "bug" then
			if not on.reports or type(first) ~= "string" or not table.find(config.bugCategories, first) then
				return false
			end
			return deps.report("bug", player, nil, first)
		end
		return false
	end

	function buttons.update(given)
		if type(given) ~= "table" then
			return
		end
		for id in on do
			local state = given[id]
			if state == "on" or state == "off" or state == "plan" then
				on[id] = state == "on"
				folder:SetAttribute(id, on[id])
			end
		end
		if (on.review or on.reports) and not warnedClient and not deps.hasClient() then
			warnedClient = true
			deps.warn("[Dahlia] Report buttons · DahliaClient is missing · Run the update snippet from the game's Settings page to add it, or set reportButtons = false.")
		end
	end

	function buttons.stop()
		buttons.update({ review = "off", reports = "off" })
		folder:Destroy()
	end

	remote.OnServerInvoke = buttons.handle
	folder.Parent = deps.parent
	return buttons
end

local GHOST_MAX_POINTS = 18000
local GHOST_MAX_SECONDS = 3600
local GHOST_COURSE_BYTES = 64
local GHOST_MAX_FRIENDS = 200
local GHOST_MAX_RIGS = 64
local GHOST_STATE_DEAD = 15

-- 1 to 64 bytes, no control characters
local function cleanCourse(value: any): string?
	if type(value) ~= "string" or string.find(value, "%c") or utf8.len(value) == nil then
		return nil
	end
	local collapsed = string.gsub(value, "%s+", " ")
	local course = string.match(collapsed, "^ ?(.-) ?$")
	if course == nil or course == "" or #course > GHOST_COURSE_BYTES then
		return nil
	end
	return course
end

-- radians to 1/256ths of a turn
local function ghostYaw(yaw: number): number
	local turn = math.pi * 2
	return math.round((yaw % turn) / turn * 256) % 256
end

local function createGhostRuns(config, deps)
	local tickHz = config.sampleHz
	local open: { [any]: any } = {}
	local runs = {}

	local function close(run)
		if open[run.player] == run then
			open[run.player] = nil
		end
	end

	-- ends any run the player already had open, without keeping it
	function runs.start(player, course: string)
		local run = {
			player = player,
			course = course,
			startTick = math.round(deps.elapsed() * tickHz),
			startedAt = deps.clock(),
			at = deps.elapsed(),
			t = {}, x = {}, y = {}, z = {}, yaw = {}, states = {},
			lastTick = -1,
			lastState = nil,
			full = false,
		}
		run.simplifier = Format.createSimplifier(config.toleranceStuds, config.yawTolerance, config.pathWindow, function(tick, x, y, z, yaw)
			local n = #run.t
			if n >= GHOST_MAX_POINTS then
				run.full = true
				return
			end
			if n > 0 and tick <= run.t[n] then
				return
			end
			run.t[n + 1] = tick
			run.x[n + 1] = math.round(x * 100) / 100
			run.y[n + 1] = math.round(y * 100) / 100
			run.z[n + 1] = math.round(z * 100) / 100
			run.yaw[n + 1] = ghostYaw(yaw)
		end)
		open[player] = run

		local handle = { course = course }
		function handle.finish(_, options)
			return runs.finish(run, options)
		end
		function handle.cancel()
			close(run)
		end
		return handle
	end

	-- x is nil when the player has no character
	function runs.sample(player, tick: number, x: number?, y: number?, z: number?, yaw: number?, state: number)
		local run = open[player]
		if not run then
			return
		end
		local at = math.max(0, tick - run.startTick)
		if at <= run.lastTick then
			return
		end
		run.lastTick = at
		if at > GHOST_MAX_SECONDS * tickHz then
			run.full = true
			return
		end
		if state ~= run.lastState then
			run.lastState = state
			table.insert(run.states, at)
			table.insert(run.states, state)
		end
		if x then
			run.simplifier.push(at, x, y, z, yaw)
		end
	end

	function runs.finish(run, options: any?): (any?, string?)
		if open[run.player] ~= run then
			return nil, "finished"
		end
		close(run)
		run.simplifier.flush()
		if run.full then
			return nil, "too_long"
		end
		if #run.t < 2 then
			return nil, "too_short"
		end
		local time = if type(options) == "table" and options.time ~= nil then options.time else deps.clock() - run.startedAt
		if type(time) ~= "number" or time ~= time or time <= 0 or time > GHOST_MAX_SECONDS then
			return nil, "arguments"
		end
		local ok, reply = deps.post("/v1/ghosts", {
			course = run.course,
			userId = run.player.UserId,
			name = run.player.Name,
			displayName = run.player.DisplayName,
			time = time,
			path = { v = 1, tickHz = tickHz, t = run.t, x = run.x, y = run.y, z = run.z, yaw = run.yaw, states = run.states },
			placeVersion = deps.placeVersion,
			recordingId = deps.recordingId,
			t = run.at,
		})
		if not ok or type(reply) ~= "table" or type(reply.id) ~= "string" then
			return nil, "refused"
		end
		return { id = reply.id, best = reply.best == true, time = reply.time, rank = reply.rank }, nil
	end

	function runs.drop(player)
		open[player] = nil
	end

	function runs.dropAll()
		table.clear(open)
	end

	return runs
end

-- ghosts are animated by each viewer's own client, so the server only builds each avatar once
-- and tells the client what to play
local function createGhostPlayback(deps)
	local folder = Instance.new("Folder")
	folder.Name = "DahliaGhosts"
	folder.Archivable = false
	local rigs = Instance.new("Folder")
	rigs.Name = "Rigs"
	rigs.Parent = folder
	local remote = Instance.new("RemoteEvent")
	remote.Name = "Play"
	remote.Parent = folder

	local ready: { [any]: boolean } = {}
	local playing: { [any]: { [string]: any } } = {}
	local rigCount = 0
	local nextId = 0
	local warnedClient = false
	local playback = { folder = folder, remote = remote }

	local function send(viewer, ...)
		pcall(remote.FireClient, remote, viewer, ...)
	end

	remote.OnServerEvent:Connect(function(player, message)
		if message == "ready" then
			ready[player] = true
		end
	end)

	-- falls back to a plain rig for anonymous players or once there are many
	local function rigFor(userId: number?): Model?
		local name = if userId and rigCount < GHOST_MAX_RIGS then "u" .. userId else "default"
		local rig = rigs:FindFirstChild(name)
		if rig then
			return rig
		end
		rig = deps.makeRig(if name == "default" then nil else userId)
		if not rig and name ~= "default" then
			return rigFor(nil)
		end
		if not rig then
			return nil
		end
		-- ghosts never touch checkpoints, kill bricks or anything else, and cast no shadow
		for _, item in rig:GetDescendants() do
			if item:IsA("LuaSourceContainer") then
				item:Destroy()
			elseif item:IsA("BasePart") then
				item.Anchored = item.Name == "HumanoidRootPart"
				item.CanCollide = false
				item.CanTouch = false
				item.CanQuery = false
				item.CastShadow = false
				item.Massless = true
			end
		end
		rig.Name = name
		rig.Parent = rigs
		if name ~= "default" then
			rigCount += 1
		end
		return rig
	end

	function playback.play(viewer, ghost, options): (any?, string?)
		local path = ghost.path
		if type(path) ~= "table" or type(path.t) ~= "table" or #path.t < 2 or type(path.tickHz) ~= "number" then
			return nil, "none"
		end
		local rig = rigFor(if type(ghost.userId) == "number" then ghost.userId else nil)
		if not rig then
			return nil, "rig"
		end
		if not ready[viewer] and not warnedClient and not deps.hasClient() then
			warnedClient = true
			deps.warn("[Dahlia] Dahlia.Ghosts.play · DahliaClient is missing · Run the update snippet from the game's Settings page to add it: it draws the ghosts.")
		end
		nextId += 1
		local id = tostring(nextId)
		local seconds = path.t[#path.t] / path.tickHz
		local finished = Instance.new("BindableEvent")
		local stopped = false
		local generation = 0

		local handle = {
			id = ghost.id,
			name = ghost.name,
			displayName = ghost.displayName,
			userId = ghost.userId,
			time = ghost.time,
			seconds = seconds,
			Finished = finished.Event,
		}
		-- restarts if it's already playing
		function handle.start(_, from: number?)
			if stopped then
				return
			end
			local offset = math.clamp(if type(from) == "number" then from else 0, 0, seconds)
			generation += 1
			local this = generation
			send(viewer, "start", id, deps.serverTime() - offset)
			deps.delay(seconds - offset, function()
				if this == generation and not stopped then
					finished:Fire()
				end
			end)
		end
		function handle.stop()
			if stopped then
				return
			end
			stopped = true
			if playing[viewer] then
				playing[viewer][id] = nil
			end
			send(viewer, "stop", id)
			finished:Destroy()
		end

		playing[viewer] = playing[viewer] or {}
		playing[viewer][id] = handle
		send(viewer, "load", id, {
			rig = rig,
			rigName = rig.Name,
			path = path,
			name = ghost.displayName or ghost.name,
			transparency = if type(options.transparency) == "number" then math.clamp(options.transparency, 0, 1) else 0.5,
		})
		return handle, nil
	end

	function playback.drop(player)
		ready[player] = nil
		for _, handle in playing[player] or {} do
			handle:stop()
		end
		playing[player] = nil
	end

	function playback.stop()
		for player in playing do
			playback.drop(player)
		end
		folder:Destroy()
	end

	folder.Parent = deps.parent
	return playback
end

-- the server can't add a LocalScript itself, so setup copies this one into StarterPlayerScripts.
-- BEGIN embedded packages/sdk/DahliaClient.luau
local CLIENT_SOURCE = [=====[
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
]=====]
-- END embedded packages/sdk/DahliaClient.luau

local function createTransport(config)
	local warned = false
	local httpStats = { requests = 0, failures = 0, bytes = 0, maxEncodeMs = 0 }
	local function post(path: string, body): (boolean, any)
		local encodeStart = os.clock()
		local encoded = HttpService:JSONEncode(body)
		httpStats.maxEncodeMs = math.max(httpStats.maxEncodeMs, (os.clock() - encodeStart) * 1000)
		httpStats.requests += 1
		httpStats.bytes += #encoded
		-- RequestAsync so the headers can hold a Secret
		local ok, result = pcall(function()
			return HttpService:RequestAsync({
				Url = config.endpoint .. path,
				Method = "POST",
				Headers = { ["Content-Type"] = "application/json", ["X-Dahlia-Key"] = config.key },
				Body = encoded,
				Compress = Enum.HttpCompression.Gzip,
			})
		end)
		if not ok or not result.Success then
			httpStats.failures += 1
			if not warned then
				warned = true
				warn("[Dahlia] upload failed, will keep trying quietly:", if ok then result.StatusCode else result)
			end
			return false, nil
		end
		warned = false
		local decoded, value = pcall(HttpService.JSONDecode, HttpService, result.Body)
		return true, if decoded then value else nil
	end
	-- compression happens inside the request, off the luau thread
	local function postBinary(path: string, body: string): (boolean, any)
		httpStats.requests += 1
		httpStats.bytes += #body
		local ok, result = pcall(function()
			return HttpService:RequestAsync({
				Url = config.endpoint .. path,
				Method = "POST",
				Headers = { ["Content-Type"] = "application/octet-stream", ["X-Dahlia-Key"] = config.key },
				Body = body,
				Compress = Enum.HttpCompression.Gzip,
			})
		end)
		if not ok or not result.Success then
			httpStats.failures += 1
			if not warned then
				warned = true
				warn("[Dahlia] upload failed, will keep trying quietly:", if ok then result.StatusCode else result)
			end
			return false, nil
		end
		warned = false
		local decoded, value = pcall(HttpService.JSONDecode, HttpService, result.Body)
		return true, if decoded then value else nil
	end
	return post, httpStats, postBinary
end

local Dahlia = {}
local active = nil

local function mergeConfig(userConfig)
	local config = table.clone(DEFAULTS)
	for key, value in userConfig do
		if DEFAULTS[key] == nil and key ~= "endpoint" and key ~= "key" then
			error("[Dahlia] unknown option: " .. tostring(key), 3)
		end
		config[key] = value
	end
	local hasSecret = type(config.secretName) == "string" and config.secretName ~= ""
	if type(config.endpoint) ~= "string" or (config.key == nil) == not hasSecret then
		error("[Dahlia] start() needs an endpoint, and either a key or a secretName", 3)
	end
	config.endpoint = string.gsub(config.endpoint, "/+$", "")
	return config
end

-- the first time a game records, studio playtests show a card saying so
local NOTICE_SECONDS = 6
local NOTICE_JOIN_WINDOW = 15

local function showRecordingNotice(player: Player)
	local playerGui = player:FindFirstChildOfClass("PlayerGui") or player:WaitForChild("PlayerGui", 5)
	if not playerGui then
		return
	end
	local gui = Instance.new("ScreenGui")
	gui.Name = "DahliaRecording"
	gui.Archivable = false
	gui.ResetOnSpawn = false
	gui.DisplayOrder = 1000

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

	local dot = Instance.new("Frame")
	dot.Size = UDim2.fromOffset(14, 14)
	dot.BackgroundColor3 = Color3.fromHex("e23a6e")
	dot.Parent = card
	Instance.new("UICorner", dot).CornerRadius = UDim.new(1, 0)

	local label = Instance.new("TextLabel")
	label.Size = UDim2.fromOffset(0, 24)
	label.AutomaticSize = Enum.AutomaticSize.X
	label.BackgroundTransparency = 1
	label.Font = Enum.Font.BuilderSansBold
	label.TextSize = 18
	label.TextColor3 = Color3.fromHex("ededed")
	label.Text = "Dahlia is now recording"
	label.Parent = card

	gui.Parent = playerGui
	local pulse = TweenService:Create(
		dot,
		TweenInfo.new(0.8, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut, -1, true),
		{ BackgroundTransparency = 0.6 }
	)
	pulse:Play()
	task.delay(NOTICE_SECONDS, function()
		pulse:Cancel()
		gui:Destroy()
	end)
end

local function announceRecording()
	for _, player in Players:GetPlayers() do
		task.spawn(pcall, showRecordingNotice, player)
	end
	local joined
	joined = Players.PlayerAdded:Connect(function(player)
		task.spawn(pcall, showRecordingNotice, player)
	end)
	task.delay(NOTICE_JOIN_WINDOW, function()
		joined:Disconnect()
	end)
end

local function hasClientScript(): boolean
	local scripts = game:GetService("StarterPlayer"):FindFirstChild("StarterPlayerScripts")
	return scripts ~= nil and scripts:FindFirstChild("DahliaClient") ~= nil
end

local function makeGhostRig(userId: number?): Model?
	local ok, rig = pcall(function()
		if userId then
			return Players:CreateHumanoidModelFromUserId(userId)
		end
		return Players:CreateHumanoidModelFromDescription(Instance.new("HumanoidDescription"), Enum.HumanoidRigType.R15)
	end)
	return if ok and typeof(rig) == "Instance" and rig:IsA("Model") then rig else nil
end

-- starts recording and returns immediately
function Dahlia.start(userConfig)
	assert(RunService:IsServer(), "[Dahlia] start() must be called from the server")
	if active then
		return active
	end
	local config = mergeConfig(userConfig)

	if RunService:IsStudio() and not config.allowStudio then
		print("[Dahlia] not recording in Studio. Set allowStudio = true to test.")
		return nil
	end

	if config.onlyPrivateServers and not RunService:IsStudio() then
		if game.PrivateServerId == "" or game.PrivateServerOwnerId == 0 then
			return nil
		end
	end

	if config.secretName then
		local ok, secret = pcall(HttpService.GetSecret, HttpService, config.secretName)
		if not ok then
			warn(`[Dahlia] not recording: couldn't read the secret "{config.secretName}":`, secret)
			return nil
		end
		config.key = secret
	end

	local post, httpStats, postBinary = createTransport(config)
	local recordingId = HttpService:GenerateGUID(false)
	local running = true
	local frameMonitor = nil
	local handle

	local trackedNames = {}
	for _, instance in config.trackedObjects do
		trackedNames[instance] = sanitizeName(instance:GetFullName(), Players)
	end

	local collector = nil
	if config.autoCollectGeometry then
		collector = createGeometryCollector(config, {
			clock = os.clock,
			wait = task.wait,
			yield = function()
				RunService.Heartbeat:Wait()
			end,
			post = post,
			recordingId = recordingId,
			tracked = trackedNames,
		})
	end

	local reportButtons = nil
	local function onAddons(given)
		addonGuard.update(given)
		if reportButtons then
			reportButtons.update(given)
		end
	end

	local ghostRuns = nil
	local ghostPlayback = nil

	local session = createSession(config, {
		clock = os.clock,
		onPlayerSample = function(...)
			if ghostRuns then
				ghostRuns.sample(...)
			end
		end,
		postBinary = postBinary,
		recordingId = recordingId,
		players = Players,
		world = workspace,
		lighting = game:GetService("Lighting"),
		collector = collector,
		httpStats = httpStats,
		onActions = createActionHandler({ players = Players, post = post, recordingId = recordingId, spawn = task.spawn }),
		onAddons = onAddons,
		onDisabled = function()
			warn("[Dahlia] turned off by the backend")
			handle.stop()
		end,
	})

	session.snapshotHomes()

	ghostRuns = createGhostRuns(config, {
		clock = os.clock,
		elapsed = session.elapsed,
		post = post,
		recordingId = recordingId,
		placeVersion = game.PlaceVersion,
	})
	local ghostsLeaving = Players.PlayerRemoving:Connect(function(player)
		ghostRuns.drop(player)
		if ghostPlayback then
			ghostPlayback.drop(player)
		end
	end)

	active = {
		recordingId = recordingId,
		event = session.event,
		credit = session.credit,
		round = session.round,
		report = session.report,
		elapsed = session.elapsed,
		lastDeath = session.lastDeath,
		-- brings the next upload forward so the moment reaches the backend soon
		launch = function(t: number): (boolean, any)
			session.flushSoon = true
			return post("/v1/launch", { recordingId = recordingId, t = t })
		end,
		post = post,
		ghostRuns = ghostRuns,
		-- made lazily, so games without ghosts add nothing to ReplicatedStorage
		ghostPlayback = function()
			if not ghostPlayback then
				ghostPlayback = createGhostPlayback({
					parent = game:GetService("ReplicatedStorage"),
					makeRig = makeGhostRig,
					serverTime = function()
						return workspace:GetServerTimeNow()
					end,
					delay = task.delay,
					hasClient = hasClientScript,
					warn = warn,
				})
			end
			return ghostPlayback
		end,
		stats = function()
			return {
				recorder = session.stats,
				geometry = collector and collector.stats,
			}
		end,
		stop = function(graceSeconds: number?)
			running = false
			if collector then
				collector.stop(graceSeconds)
			end
			session.finish()
			if frameMonitor then
				frameMonitor.stop()
			end
			if reportButtons then
				reportButtons.stop()
				reportButtons = nil
			end
			ghostsLeaving:Disconnect()
			ghostRuns.dropAll()
			if ghostPlayback then
				ghostPlayback.stop()
				ghostPlayback = nil
			end
		end,
	}
	handle = active

	task.spawn(function()
	-- retry, so a brief backend outage doesn't lose the whole server
		local response = nil
		for attempt = 1, 5 do
			local ok, value = post("/v1/recordings", {
				recordingId = recordingId,
				formatVersion = FORMAT_VERSION,
				sdkVersion = SDK_VERSION,
				universeId = game.GameId,
				placeId = game.PlaceId,
				placeVersion = game.PlaceVersion,
				-- empty in studio
				jobId = game.JobId,
				sampleHz = config.sampleHz,
				objects = session.objects,
			})
			if ok then
				response = value
				break
			end
			task.wait(5 * attempt)
			if not running then
				return
			end
		end
		if type(response) ~= "table" or response.enabled ~= true then
			handle.stop()
			return
		end
		if not running then
			return
		end

		setFlushSeconds(config, response.flushSeconds)
		if config.reportButtons then
			reportButtons = createReportButtons(config, {
				players = Players,
				report = session.report,
				parent = game:GetService("ReplicatedStorage"),
				hasClient = hasClientScript,
				warn = warn,
			})
		end
		onAddons(response.addons)
		-- full paths like "ServerStorage.Floors", or a bare name for a child of ServerStorage
		for _, path in response.sceneFolders or {} do
			local names = string.split(path, ".")
			local folder = if #names == 1 then game:GetService("ServerStorage"):FindFirstChild(path) else game:FindService(names[1])
			for i = 2, #names do
				folder = folder and folder:FindFirstChild(names[i])
			end
			if folder and not table.find(config.sceneFolders, folder) then
				table.insert(config.sceneFolders, folder)
			end
		end
		frameMonitor = createFrameMonitor(RunService.Heartbeat)
		session.setFrameMonitor(frameMonitor)
		session.begin()
		session.sampleLighting()
		if RunService:IsStudio() and response.firstRecording == true then
			pcall(announceRecording)
		end

		task.spawn(function()
			while running do
				task.wait(1)
				if running then
					session.sampleLighting()
				end
			end
		end)

		task.spawn(function()
			while running do
				task.wait(1 / config.sampleHz)
				if running then
					session.sampleOnce()
				end
			end
		end)

		if config.autoTrackMovers then
			task.spawn(function()
				while running do
					RunService.Heartbeat:Wait()
					if running then
						session.sweepMovers()
					end
				end
			end)
		end

		task.spawn(function()
			local first = true
			while running do
			-- short steps, so a report can bring the upload forward
				local due = os.clock() + (if first then math.min(config.firstFlushSeconds, config.flushSeconds) else config.flushSeconds)
				while running and os.clock() < due do
					task.wait(0.5)
					if session.flushSoon then
						session.flushSoon = false
						due = math.min(due, os.clock() + config.reportFlushSeconds)
					end
				end
				first = false
				if running then
					session.flushOnce()
				end
			end
		end)

		if collector then
			task.spawn(function()
				while running do
					if collector.hasWork() then
						collector.run()
					end
					task.wait(1)
				end
			end)
		end
	end)

	game:BindToClose(function()
		if running then
			handle.stop(SHUTDOWN_UPLOAD_SECONDS)
			session.drain(10)
			-- marks the recording as over, so live viewers and setup don't wait for it to go quiet
			post("/v1/recordings/" .. recordingId .. "/end", {})
			if collector then
				while collector.busy() do
					task.wait(0.1)
				end
				collector.run()
			end
		end
	end)

	return handle
end

-- records something that happened, stored as "game.<name>". text is cleaned of player names,
-- but numbers aren't, so don't pass a UserId. does nothing when not recording
function Dahlia.event(name: string, payload: any?, player: Player?)
	if active then
		active.event(name, payload, player)
	end
end

-- if `victim` dies within creditSeconds, the replay names `attacker` as the killer. not needed
-- for weapons that set a "creator" ObjectValue on the humanoid
function Dahlia.credit(victim: Player, attacker: Player)
	if active then
		active.credit(victim, attacker)
	end
end

-- a round is part of the recording with its own players, teams and result. several can run at once
--
--	local round = Dahlia.round({ name = "2v2", teams = { Red = { a, b }, Blue = { c, d } } })
--	round:add(player, "Red")
--	round:remove(player)
--	round:finish({ winner = "Red" })
local noRound = {
	add = function() end,
	remove = function() end,
	finish = function() end,
}

function Dahlia.round(options: { name: string?, players: { Player }?, teams: { [string]: { Player } }? })
	if active then
		return active.round(options)
	end
	return noRound
end

-- review (every plan)

Dahlia.Review = {}

-- leave out `reporter` when the game itself is flagging someone. reasons should come from a fixed
-- list, never from player text. returns whether it was recorded
--
--	Dahlia.Review.report(reporter, { target = reportedPlayer, reason = "harassment" })
function Dahlia.Review.report(reporter: Player?, options: { target: Player?, reason: string?, details: { [string]: any }? }): boolean
	local call = "Dahlia.Review.report"
	if type(options) ~= "table" or (reporter ~= nil and typeof(reporter) ~= "Instance") then
		addonGuard.badArguments(call)
		return false
	end
	if not active then
		addonGuard.idle(call)
		return false
	end
	addonGuard.called("review", call)
	return active.report("player", reporter, options.target, options.reason, options.details)
end

-- reports (every plan)

Dahlia.Reports = {}

-- the moments before a bug are attached to the report
--
--	Dahlia.Reports.bug(player, { category = "stuck" })
function Dahlia.Reports.bug(player: Player?, options: { category: string?, details: { [string]: any }? }?): boolean
	local call = "Dahlia.Reports.bug"
	if (options ~= nil and type(options) ~= "table") or (player ~= nil and typeof(player) ~= "Instance") then
		addonGuard.badArguments(call)
		return false
	end
	if not active then
		addonGuard.idle(call)
		return false
	end
	addonGuard.called("reports", call)
	local given = options or {}
	return active.report("bug", player, nil, given.category, given.details)
end

-- rewind (paid plans)

Dahlia.Rewind = {}

local REWIND_LEAD_SECONDS = 5

local function rewindMoment(at: any, elapsed: number, lastDeath: number?): number?
	if at == nil or at == "last_death" then
		return if lastDeath then math.max(0, lastDeath - REWIND_LEAD_SECONDS) else nil
	end
	return math.max(0, elapsed - at)
end

-- sends a player to rewatch a moment in dahlia's rewind place. `at` is "last_death" (default)
-- or seconds ago. yields. returns whether the teleport started, and if not, why
--
--	Dahlia.Rewind.watch(player, { at = 30 })
function Dahlia.Rewind.watch(player: Player, options: { at: ("last_death" | number)? }?): (boolean, string?)
	local call = "Dahlia.Rewind.watch"
	local at = options and options.at
	if typeof(player) ~= "Instance" or not player:IsA("Player") or (options ~= nil and type(options) ~= "table")
	or (at ~= nil and at ~= "last_death" and (type(at) ~= "number" or at < 0)) then
		addonGuard.badArguments(call)
		return false, "arguments"
	end
	if not active then
		addonGuard.idle(call)
		return false, "idle"
	end
	addonGuard.called("rewind", call)
	local t = rewindMoment(at, active.elapsed(), active.lastDeath(player))
	if t == nil then
		return false, "no_death"
	end
	local ok, reply = active.launch(t)
	if not ok or type(reply) ~= "table" or type(reply.ticket) ~= "string" or type(reply.placeId) ~= "number" then
		return false, "refused"
	end
	local teleported = pcall(function()
		local teleportOptions = Instance.new("TeleportOptions")
		teleportOptions:SetTeleportData({ ticket = reply.ticket })
		TeleportService:TeleportAsync(reply.placeId, { player }, teleportOptions)
	end)
	return teleported, if teleported then nil else "teleport"
end

-- ghosts (paid plans)

Dahlia.Ghosts = {}

local noRun = {
	course = nil,
	finish = function()
		return nil, "idle"
	end,
	cancel = function() end,
}

local GHOST_KINDS = { best = true, personal = true, friends = true }

local function isPlayer(value: any): boolean
	return typeof(value) == "Instance" and value:IsA("Player")
end

-- yields
local function friendIdsOf(player: Player): { number }
	local ids = {}
	pcall(function()
		local pages = Players:GetFriendsAsync(player.UserId)
		while true do
			for _, friend in pages:GetCurrentPage() do
				table.insert(ids, friend.Id)
				if #ids >= GHOST_MAX_FRIENDS then
					return
				end
			end
			if pages.IsFinished then
				return
			end
			pages:AdvanceToNextPageAsync()
		end
	end)
	return ids
end

-- starts timing a player's run of a course. starting another run drops the last one
--
--	local run = Dahlia.Ghosts.start(player, "Tower")
--	run:finish() -- or run:finish({ time = 83.4 }) with your own timer
--	run:cancel()
--
-- run:finish() yields and returns { id, best, time, rank }, or nil and a reason
function Dahlia.Ghosts.start(player: Player, course: string)
	local call = "Dahlia.Ghosts.start"
	local name = cleanCourse(course)
	if not isPlayer(player) or name == nil then
		addonGuard.badArguments(call)
		return noRun
	end
	if not active then
		addonGuard.idle(call)
		return noRun
	end
	addonGuard.called("ghosts", call)
	return active.ghostRuns.start(player, name)
end

-- shows `viewer` a see-through past run only they can see. `kind` is "best" (default), "personal"
-- or "friends", or pass a run's `id`. yields
--
--	local ghost = Dahlia.Ghosts.play(player, "Tower", { kind = "personal" })
--	if ghost then
--		ghost:start()
--		ghost.Finished:Connect(function() end)
--	end
function Dahlia.Ghosts.play(viewer: Player, course: string?, options: { kind: string?, id: string?, of: Player?, transparency: number? }?): (any?, string?)
	local call = "Dahlia.Ghosts.play"
	if options ~= nil and type(options) ~= "table" then
		addonGuard.badArguments(call)
		return nil, "arguments"
	end
	local given = options or {}
	local name = cleanCourse(course)
	local kind = given.kind or "best"
	if not isPlayer(viewer) or not GHOST_KINDS[kind]
	or (given.id ~= nil and type(given.id) ~= "string") or (given.id == nil and name == nil)
	or (given.of ~= nil and not isPlayer(given.of))
	or (given.transparency ~= nil and type(given.transparency) ~= "number") then
		addonGuard.badArguments(call)
		return nil, "arguments"
	end
	if not active then
		addonGuard.idle(call)
		return nil, "idle"
	end
	addonGuard.called("ghosts", call)
	local whose = given.of or viewer
	local body
	if given.id then
		body = { id = given.id }
	elseif kind == "personal" then
		body = { course = name, kind = kind, userId = whose.UserId }
	elseif kind == "friends" then
		body = { course = name, kind = kind, friends = friendIdsOf(whose) }
	else
		body = { course = name, kind = kind }
	end
	local ok, reply = active.post("/v1/ghosts/find", body)
	if not ok or type(reply) ~= "table" then
		return nil, "refused"
	end
	if type(reply.ghost) ~= "table" then
		return nil, "none"
	end
	return active.ghostPlayback().play(viewer, reply.ghost, given)
end

-- starts a run and a ghost together. races the player's own best unless `against` says otherwise
--
--	local run, ghost = Dahlia.Ghosts.race(player, "Tower")
function Dahlia.Ghosts.race(player: Player, course: string, options: { against: string?, transparency: number? }?)
	local given = if type(options) == "table" then options else {}
	local ghost, why = Dahlia.Ghosts.play(player, course, { kind = given.against or "personal", transparency = given.transparency })
	local run = Dahlia.Ghosts.start(player, course)
	if ghost then
		ghost:start()
	end
	return run, ghost, why
end

-- each player's best, fastest first. `limit` defaults to 10, max 100. yields
--
--	local top = Dahlia.Ghosts.leaderboard("Tower", { limit = 10 })
function Dahlia.Ghosts.leaderboard(course: string, options: { limit: number? }?): ({ any }?, string?)
	local call = "Dahlia.Ghosts.leaderboard"
	local name = cleanCourse(course)
	local limit = if type(options) == "table" then options.limit else nil
	if name == nil or (options ~= nil and type(options) ~= "table") or (limit ~= nil and (type(limit) ~= "number" or limit < 1)) then
		addonGuard.badArguments(call)
		return nil, "arguments"
	end
	if not active then
		addonGuard.idle(call)
		return nil, "idle"
	end
	addonGuard.called("ghosts", call)
	local ok, reply = active.post("/v1/ghosts/board", { course = name, limit = math.floor(limit or 10) })
	if not ok or type(reply) ~= "table" or type(reply.entries) ~= "table" then
		return nil, "refused"
	end
	return reply.entries, nil
end

-- exposed for tests
Dahlia._internal = {
	rewindMoment = rewindMoment,
	encodePart = encodePart,
	createSession = createSession,
	createActionHandler = createActionHandler,
	createAddonGuard = createAddonGuard,
	createReportButtons = createReportButtons,
	createGhostRuns = createGhostRuns,
	createGhostPlayback = createGhostPlayback,
	cleanCourse = cleanCourse,
	clientSource = CLIENT_SOURCE,
	createGeometryCollector = createGeometryCollector,
	mergeConfig = mergeConfig,
	createTransport = createTransport,
	createFrameMonitor = createFrameMonitor,
	setFlushSeconds = setFlushSeconds,
	sanitizeName = sanitizeName,
	createMoverFinder = createMoverFinder,
	DEFAULTS = DEFAULTS,
}

return Dahlia
