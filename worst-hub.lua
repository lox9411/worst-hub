local env = (type(getgenv) == "function" and getgenv()) or _G
if env.SuperPowerTrainingSimulator and env.SuperPowerTrainingSimulator.Unload then
	pcall(env.SuperPowerTrainingSimulator.Unload, env.SuperPowerTrainingSimulator)
end
if not game:IsLoaded() then game.Loaded:Wait() end

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local HttpService = game:GetService("HttpService")
local Lighting = game:GetService("Lighting")
local TeleportService = game:GetService("TeleportService")

local player = Players.LocalPlayer
if not player then
	local deadline = os.clock() + 15
	repeat
		task.wait(0.1)
		player = Players.LocalPlayer
	until player or os.clock() >= deadline
end

if game.PlaceId ~= 2202352383 or not player then
	warn("[SPTS] This script supports Super Power Training Simulator only.")
	return
end

-- Auth gate removed: load SmugLib and neutralize any key/auth hooks before CreateWindow.
local okLibrary, Library = pcall(function()
	local url = "https://raw.githubusercontent.com/Xa3ro5/LifeIsRoblox/refs/heads/main/SmugLibCoreV2.lua"
	local source = game:HttpGet(url .. "?spts=" .. HttpService:GenerateGUID(false), true)

	-- Strip common in-source key-check patterns before compile.
	source = source
		:gsub("[Kk]ey[Ss]ystem%s*=%s*true", "KeySystem = false")
		:gsub("[Rr]equire[Kk]ey%s*=%s*true", "RequireKey = false")
		:gsub("[Cc]heck[Kk]ey%s*=%s*true", "CheckKey = false")
		:gsub("[Aa]uth%s*=%s*true", "Auth = false")

	local factory, compileError = loadstring(source, "SmugLibCoreV2")
	assert(factory, compileError)
	local lib = factory()

	-- Runtime stub: neuter any remaining key/auth entrypoints.
	if type(lib) == "table" then
		local killTargets = {
			"Auth", "Authenticate", "CheckKey", "VerifyKey", "ValidateKey",
			"RequestKey", "GetKey", "LoadKey", "KeySystem", "RequireKey",
			"KeyCheck", "KeyPrompt", "Login", "Verify",
		}
		for _, name in ipairs(killTargets) do
			if lib[name] ~= nil then
				lib[name] = function() return true end
			end
		end
	end

	return lib
end)
if not okLibrary or type(Library) ~= "table" or type(Library.CreateWindow) ~= "function" then
	warn("[SPTS] SmugLib: " .. tostring(Library))
	return
end

local RS = game:GetService("ReplicatedStorage")
local Remote = RS:WaitForChild("RemoteEvent", 30)
if not Remote then
	warn("[SPTS] Central RemoteEvent not found; game layout changed?")
	return
end

-- =====================================================================
-- Application object (house style: flags, generations, jobs, status)
-- =====================================================================
local App = {
	version = "2026-12-29.1",
	alive = true,
	ready = false,
	loadingUI = false,
	unloading = false,
	flags = {},
	pendingFlags = {},
	toggleOnChange = {},
	generations = {},
	connections = {},
	controls = {},
	jobs = {},
	status = {},
	stats = {},
	lastResult = "None yet",
	move = nil,
	movementJob = nil,
	returnSpot = nil, -- last manual teleport spot (death return)
	desiredCastSet = {}, -- persisted spell labels (never pruned by transient unlock lag)
	teleportDrops = {},  -- persisted teleport dropdown labels
	selectedMobLabel = nil,
	player = {},
	lightSnapshot = nil,
	_saveGen = 0,
	spamkillDeaths = {},
	_lastDeathCharacter = nil,
	_serverHopping = false,
	_lastHopAttemptAt = 0,
	_warningGui = nil,
	_restoringFlags = false,
	config = {
		offset = 3,                          -- teleport landing height above a target
		punchInterval = 0.28,                -- fast punch pacing during Main Quest mob kills
		hopInterval = 0.8,                   -- JF in-place request gap
		strideInterval = 1.6,                -- MS in-place request gap
		zoneDwell = 12.0,                    -- seconds per zone-stat during rotation
		btReservePct = 15,                   -- min % MaxHealth reserve kept after next BT hit
		castInterval = 0.08,                 -- fast spell spam loop gap
		mobHoverHeight = 10,                 -- stationary hover height above mob cluster
		equipBestInterval = 25,
		speedValue = 24, jumpValue = 90, fovValue = 80,
		maxWeightTier = 9,                   -- fallback ceiling (live-detected from WeightFrame TxtBtn2..N)
		maxBTChainTier = 11,                 -- fallback ceiling (live-detected from BT_Weight / BTWeightFrame)
		maxFSWeightTier = 21,                -- fallback ceiling (live-detected from FS_Weight / FistUpgradeFrame)
		questFallbackStat = "FistStrength + BodyToughness", -- trained when Main quest asks for player kills
	},
	dynGap = 1.0,                        -- adaptive remote pacing gap
}
env.SuperPowerTrainingSimulator = App

-- =====================================================================
-- Authoritative state persistence (per-user, cross-executor, backup-safe)
-- =====================================================================
local fsRead = (type(readfile) == "function" and readfile)
	or (type(env) == "table" and type(env.readfile) == "function" and env.readfile)
	or nil
local fsWrite = (type(writefile) == "function" and writefile)
	or (type(env) == "table" and type(env.writefile) == "function" and env.writefile)
	or nil
local fsIsFile = (type(isfile) == "function" and isfile)
	or (type(env) == "table" and type(env.isfile) == "function" and env.isfile)
	or nil

local userId = (player and type(player.UserId) == "number" and player.UserId > 0) and player.UserId or nil
local LEGACY_STATE_FILE = "SPTS_Remake_v1_state.json"
local STATE_FILE = userId and string.format("SPTS_Remake_v1_state_%d.json", userId) or LEGACY_STATE_FILE
local STATE_BACKUP_FILE = STATE_FILE .. ".bak"
local LEGACY_SMUGLIB_KEY = "SPTS_Remake_v1"
local SMUGLIB_CONFIG_KEY = userId and string.format("SPTS_Remake_v1_%d", userId) or LEGACY_SMUGLIB_KEY

if not fsRead or not fsWrite then
	warn("[SPTS] Executor does not expose readfile/writefile; settings cannot persist across reconnects.")
end

-- Seed per-user SmugLib UI config from legacy file once so existing users keep theme/layout.
if fsRead and fsWrite and SMUGLIB_CONFIG_KEY ~= LEGACY_SMUGLIB_KEY then
	local userUiFile = "SmugLib_" .. SMUGLIB_CONFIG_KEY .. ".json"
	local legacyUiFile = "SmugLib_" .. LEGACY_SMUGLIB_KEY .. ".json"
	local hasUserUi = false
	if fsIsFile then
		local okExists, exists = pcall(fsIsFile, userUiFile)
		hasUserUi = okExists and exists == true
	else
		local okProbe, data = pcall(fsRead, userUiFile)
		hasUserUi = okProbe and type(data) == "string" and data ~= ""
	end
	if not hasUserUi then
		local hasLegacyUi = true
		if fsIsFile then
			local okExists, exists = pcall(fsIsFile, legacyUiFile)
			hasLegacyUi = okExists and exists == true
		end
		if hasLegacyUi then
			local okRead, raw = pcall(fsRead, legacyUiFile)
			if okRead and type(raw) == "string" and raw ~= "" then
				pcall(fsWrite, userUiFile, raw)
			end
		end
	end
end

local PERSISTED_CONFIG_KEYS = {
	"strideInterval", "hopInterval", "zoneDwell", "btReservePct", "equipBestInterval",
	"mobHoverHeight", "castInterval", "speedValue", "jumpValue", "fovValue",
	"questFallbackStat",
}

local function isFiniteNumber(v)
	return type(v) == "number" and v == v and v > -math.huge and v < math.huge
end

local function setToSortedArray(set)
	local out = {}
	for k, on in pairs(set or {}) do
		if on == true and type(k) == "string" then
			out[#out + 1] = k
		end
	end
	table.sort(out)
	return out
end

local function arrayToSet(list)
	local out = {}
	if type(list) == "table" then
		for _, v in ipairs(list) do
			if type(v) == "string" then
				out[v] = true
			end
		end
	end
	return out
end

local function tryReadStateFile(path)
	if not fsRead then return nil end
	if fsIsFile then
		local okExists, exists = pcall(fsIsFile, path)
		if not okExists or not exists then return nil end
	end
	local okRead, raw = pcall(fsRead, path)
	if not okRead or type(raw) ~= "string" or raw == "" then return nil end
	local okDecode, decoded = pcall(function() return HttpService:JSONDecode(raw) end)
	if not okDecode or type(decoded) ~= "table" then return nil end
	if decoded.version ~= nil and decoded.version ~= 1 then return nil end
	return decoded
end

local function loadPersistedState()
	local primary = tryReadStateFile(STATE_FILE)
	if primary then return primary end
	local backup = tryReadStateFile(STATE_BACKUP_FILE)
	if backup then return backup end
	if STATE_FILE ~= LEGACY_STATE_FILE then
		local legacy = tryReadStateFile(LEGACY_STATE_FILE)
		if legacy and (legacy.userId == nil or legacy.userId == userId) then
			return legacy
		end
	end
	return nil
end

local savedState = loadPersistedState()
if savedState and type(savedState.returnSpot) == "table" then
	local rs = savedState.returnSpot
	if type(rs.label) == "string" and isFiniteNumber(rs.x) and isFiniteNumber(rs.y) and isFiniteNumber(rs.z) then
		App.returnSpot = { label = rs.label, position = Vector3.new(rs.x, rs.y, rs.z) }
	end
end

function App:BuildStateSnapshot()
	local flags = {}
	for key, on in pairs(self.pendingFlags) do
		flags[key] = (on == true)
	end
	local cfg = {}
	for _, key in ipairs(PERSISTED_CONFIG_KEYS) do
		local val = self.config[key]
		if type(val) == "string" or isFiniteNumber(val) then
			cfg[key] = val
		end
	end
	local drops = {}
	for key, label in pairs(self.teleportDrops) do
		if type(key) == "string" and type(label) == "string" then
			drops[key] = label
		end
	end
	local returnSpot = nil
	if self.returnSpot and typeof(self.returnSpot.position) == "Vector3" then
		local pos = self.returnSpot.position
		if isFiniteNumber(pos.X) and isFiniteNumber(pos.Y) and isFiniteNumber(pos.Z) then
			returnSpot = {
				label = tostring(self.returnSpot.label or "spot"),
				x = pos.X,
				y = pos.Y,
				z = pos.Z,
			}
		end
	end
	return {
		version = 1,
		userId = userId,
		flags = flags,
		config = cfg,
		trainingList = setToSortedArray(self.trainingSet),
		upgradeList = setToSortedArray(self.upgradeSet),
		castList = setToSortedArray(self.desiredCastSet),
		selectedMobLabel = type(self.selectedMobLabel) == "string" and self.selectedMobLabel or nil,
		teleportDrops = drops,
		returnSpot = returnSpot,
	}
end

local lastSaveWarnAt = 0
local function writeStateSnapshot(snapshot, updateBackup)
	if not fsWrite then return false end
	local okEncode, encoded = pcall(function() return HttpService:JSONEncode(snapshot) end)
	if not okEncode or type(encoded) ~= "string" or #encoded < 2 or encoded:sub(1, 1) ~= "{" then
		return false
	end
	local okWrite, err = pcall(fsWrite, STATE_FILE, encoded)
	if not okWrite then
		App._lastSaveError = tostring(err)
		if os.clock() - lastSaveWarnAt > 30 then
			lastSaveWarnAt = os.clock()
			warn("[SPTS] Failed to save state: " .. tostring(err))
		end
		return false
	end
	App._lastSaveError = nil
	if updateBackup then
		pcall(fsWrite, STATE_BACKUP_FILE, encoded)
	end
	return true
end

function App:SaveState(immediate)
	if self.loadingUI then return false end
	if self.unloading and not immediate then return false end
	if not fsWrite then return false end
	self._saveGen = (self._saveGen or 0) + 1
	local gen = self._saveGen
	if immediate then
		return writeStateSnapshot(self:BuildStateSnapshot(), true)
	end
	task.delay(0.15, function()
		if self.alive and not self.unloading and self._saveGen == gen then
			writeStateSnapshot(self:BuildStateSnapshot(), false)
		end
	end)
	return true
end

local ClientDataStorage = RS:WaitForChild("Modules"):WaitForChild("ClientDataStorage_Module")
local StorageOK, Storage = pcall(require, ClientDataStorage)

-- =====================================================================
-- Helpers
-- =====================================================================
function App:Connect(signal, fn)
	local connection = signal:Connect(fn)
	table.insert(self.connections, connection)
	return connection
end

function App:Note(key, text)
	self.status[key] = tostring(text)
end

function App:Confirmed(key, text)
	self.stats[key] = (self.stats[key] or 0) + 1
	self.lastResult = key .. ": " .. text
end

function App:Valid(key, token)
	return self.alive and self.ready and self.flags[key] == true and self.generations[key] == token
end

function App:Pause(key, token, seconds)
	local deadline = os.clock() + seconds
	repeat
		if not self:Valid(key, token) then return false end
		task.wait(math.min(0.05, math.max(0.01, deadline - os.clock())))
	until os.clock() >= deadline
	return self:Valid(key, token)
end

local function formatShort(n)
	n = tonumber(n) or 0
	local negative = n < 0
	n = math.abs(n)
	local units = {
		"", "K", "M", "B", "T", "Qa", "Qi", "Sx", "Sp", "Oc", "No",
		"Dc", "Ud", "Dd", "Td", "Qad", "Qid", "Sxd", "Spd", "Ocd", "Nod",
		"Vg", "Uvg", "Dvg", "Tvg", "Qavg", "Qivg", "Sxvg", "Spvg", "Ocvg", "Novg",
		"Tg", "Utg", "Dtg", "Ttg", "Qatg", "Qitg", "Sxtg", "Sptg", "Octg", "Notg",
	}
	local index = 1
	while n >= 1000 and index < #units do
		n /= 1000
		index += 1
	end
	return (negative and "-" or "") .. string.format("%.2f%s", n, units[index])
end

-- Fires a UI button's real handler without synthetic input (executor-safe).
local function fireButtonSignal(button, signalName)
	local signal = button and button[signalName or "Activated"]
	if not signal then return false end
	if type(firesignal) == "function" then
		return pcall(firesignal, signal)
	end
	if type(getconnections) == "function" then
		for _, connection in ipairs(getconnections(signal)) do
			pcall(function() connection:Fire() end)
		end
		return true
	end
	return false
end

-- Server-paced, jittered remote dispatch (single central event bus).
-- Wire format (decompile-verified): ONE message table {verb, ...args}.
local RATE = {
	Skill_Punch = 0.12, Skill_BulletPunch = 0.15, Skill_SpherePunch = 0.2,
	Skill_SoulAttack_NPC = 0.25, Skill_SoulAttack_End = 0.2,
	Skill_SlamHammer = 0.2, Skill_SwordRain = 0.2,
	Skill_QuickSlash = 0.2, Skill_PoisonBubble = 0.2, Skill_DragonBreath = 0.2,
	Skill_Special = 0.25,
	Add_MS_Request = 1.2, Add_JF_Request = 0.5,
	StatMultiplier = 1.5,
	InvRequest = 12.0, Claim_SetItem_Reward = 5.0,
	EquipWeight_Request = 2.0,
	BTWeight_Request = 2.0,
	FistWeight_Request = 2.0,
	DLQ = 2.0, WLQ = 2.0, QuestTalkStart = 8.0, QuestTalkEnd = 8.0,
	RequestQuestInfo = 5.0,
	Setting = 1.0, Update_Flying_Status = 0.8,
}
local LastFire = {}

function App:GuardedFire(key, token, opcode, ...)
	if not self:Valid(key, token) then return false end
	local gap = (RATE[opcode] or 1.0) * (self.dynGap or 1.0)
	local last = LastFire[opcode] or 0
	local now = os.clock()
	if now - last < gap then return false end
	LastFire[opcode] = now + (math.random() - 0.5) * gap * 0.2
	local args = table.pack(...)
	local message = { opcode, table.unpack(args, 1, args.n) }
	task.spawn(function()
		pcall(function()
			Remote:FireServer(message)
		end)
	end)
	return true
end

-- Always-available fire (outside feature runs): Used for one-shot maintenance
-- like weight equip after confirmations; still paced but ignores feature validity.
function App:PacedFire(opcode, ...)
	local gap = (RATE[opcode] or 1.0) * (self.dynGap or 1.0)
	local last = LastFire[opcode] or 0
	local now = os.clock()
	if now - last < gap then return false end
	LastFire[opcode] = now + (math.random() - 0.5) * gap * 0.2
	local args = table.pack(...)
	local message = { opcode, table.unpack(args, 1, args.n) }
	task.spawn(function()
		pcall(function()
			Remote:FireServer(message)
		end)
	end)
	return true
end

-- =====================================================================
-- Client state mirror (the executor _G is isolated; we listen ourselves)
-- =====================================================================
local Plr = {
	stats = {}, quest = {}, items = {}, equipment = {}, passive = {},
	unlocks = {}, discovery = {}, flags = {}, hotkeys = {},
	pushed = {},                       -- stats with at least one exact server push
	token = nil, tokenKnown = false,
	multPrice = {}, multNext = {},     -- keyed by "FS", "BT", "PP", "MS", "JF"
	questKnown = false,                -- main-quest number trusted (push or inferred)
	mainQuestNo = 0, inSafeZone = false, lastQuestDelta = 0,
	equippedWeight = nil,
	serverWalkSpeed = nil, serverJumpPower = nil, serverFlySpeed = nil,
	weightAckSeq = 0, weightAckAt = 0, weightAckVerb = nil,
	equippedBTChain = nil, btChainStartBT = 0,
	btWeightAckSeq = 0, btWeightAckAt = 0,
	equippedFSWeight = nil,
	fsWeightAckSeq = 0, fsWeightAckAt = 0,
	specialSkillCdUntil = {},
}
App.debugMirror = Plr -- diagnostics window into the live mirror (small, by design)

local function deepMerge(dst, src)
	for k, v in pairs(src) do
		if type(v) == "table" then
			if type(dst[k]) ~= "table" then dst[k] = {} end
			deepMerge(dst[k], v)
		else
			dst[k] = v
		end
	end
end

local MULT_KEYS = { "FS", "BT", "PP", "MS", "JF" }

local function mirrorMultipliers(data)
	if type(data) ~= "table" then return end
	for _, abbr in ipairs(MULT_KEYS) do
		local price = data["Next_" .. abbr .. "Multiplier_Price"]
		local multi = data["Next_" .. abbr .. "Multiplier_Multi"]
		if type(price) == "number" then Plr.multPrice[abbr] = price end
		if type(multi) == "number" then Plr.multNext[abbr] = multi end
	end
end

local function mirrorRoot(data)
	if type(data) ~= "table" then return end
	for _, statName in ipairs({ "FistStrength", "BodyToughness", "PsychicPower",
		"MovementSpeed", "JumpForce" }) do
		local value = data[statName]
		if type(value) == "number" then
			Plr.stats[statName] = value
			Plr.pushed[statName] = true -- exact, no longer GUI-estimated
		end
	end
	if type(data.Token) == "number" then
		Plr.token = data.Token
		Plr.tokenKnown = true
	end
	if type(data.EquippedWeight) == "number" then
		Plr.equippedWeight = data.EquippedWeight
	end
	if type(data.WalkSpeed) == "number" then
		Plr.serverWalkSpeed = data.WalkSpeed
	end
	if type(data.JumpPower) == "number" then
		Plr.serverJumpPower = data.JumpPower
	end
	if type(data.FlySpeed) == "number" then
		Plr.serverFlySpeed = data.FlySpeed
	end
	mirrorMultipliers(data)
	if type(data.QuestData) == "table" then
		deepMerge(Plr.quest, data.QuestData)
		local mq = Plr.quest.MainQuest
		if type(mq) == "table" and type(mq.No) == "number" then
			Plr.mainQuestNo = mq.No
			Plr.questKnown = true
		end
	end
	if type(data.Items) == "table" then Plr.items = data.Items end
	if type(data.Equipment) == "table" then Plr.equipment = data.Equipment end
	if type(data.PassiveBonus) == "table" then Plr.passive = data.PassiveBonus end
	if type(data.Unlocked_INFO) == "table" then
		-- served only as the static storage; ignore to keep memory small
	end
	if type(data.UnlocksLog) == "table" then deepMerge(Plr.unlocks, data.UnlocksLog) end
	if type(data.Discovery_Log) == "table" then deepMerge(Plr.discovery, data.Discovery_Log) end
	if type(data.Hotkeys) == "table" then Plr.hotkeys = data.Hotkeys end
	if type(data.Inventory) == "table" then Plr.inventoryFlags = data.Inventory end
	if type(data.Settings) == "table" then Plr.settings = data.Settings end
end

-- Gains: server pushes {verb, newTotal, gain[, bonus]}
local GAIN_VERBS = {
	FS_Gained_Handler = "FistStrength", BT_Gained_Handler = "BodyToughness",
	MS_Gained_Handler = "MovementSpeed", JF_Gained_Handler = "JumpForce",
	PP_Gained_Handler = "PsychicPower",
}

-- The game's own suffix ladder (AddSuffix u262) for parsing the Info GUI.
local SUFFIX_MULT = {
	K = 1e3, M = 1e6, B = 1e9, T = 1e12,
	Qa = 1e15, Qi = 1e18, Sx = 1e21, Sp = 1e24, Oc = 1e27, No = 1e30,
	Dc = 1e33, Ud = 1e36, Dd = 1e39, Td = 1e42,
	Qad = 1e45, Qid = 1e48, Sxd = 1e51, Spd = 1e54, Ocd = 1e57, Nod = 1e60,
	Vg = 1e63, Uvg = 1e66, Dvg = 1e69, Tvg = 1e72,
	Qavg = 1e75, Qivg = 1e78, Sxvg = 1e81, Spvg = 1e84, Ocvg = 1e87, Novg = 1e90,
	Tg = 1e93, Utg = 1e96, Dtg = 1e99, Ttg = 1e102,
	Qatg = 1e105, Qitg = 1e108, Sxtg = 1e111, Sptg = 1e114, Octg = 1e117, Notg = 1e120,
}

local SUFFIX_MULT_LOWER = {}
for k, v in pairs(SUFFIX_MULT) do SUFFIX_MULT_LOWER[k:lower()] = v end

local function parseAbbreviated(text)
	if type(text) ~= "string" then return nil end
	local numberPart = text:gsub(",", ""):match("([%d%.%a]+)%s*$")
	if not numberPart then return nil end
	local mantissa, suffix = numberPart:match("^([%d%.]+)(%a*)$")
	if not mantissa then return nil end
	local value = tonumber(mantissa)
	if not value then return nil end
	if suffix and suffix ~= "" then
		local multiplier = SUFFIX_MULT[suffix] or SUFFIX_MULT_LOWER[suffix:lower()]
		if not multiplier then return nil end
		value *= multiplier
	end
	return value
end

-- Hydrate the mirror from the always-live Info GUI until server pushes land.
local GUI_TXT_TO_STAT = {
	FSTxt = "FistStrength", BTTxt = "BodyToughness", PPTxt = "PsychicPower",
	MSTxt = "MovementSpeed", JFTxt = "JumpForce",
}
local QUESTTXT_TO_STAT = {
	["Train Fist Strength"] = "FistStrength",
	["Train Body Toughness"] = "BodyToughness",
	["Train Psychic Power"] = "PsychicPower",
	["Train Movement Speed"] = "MovementSpeed",
	["Train Jump Force"] = "JumpForce",
}

local function questInfoSorted()
	if not (StorageOK and type(Storage.Quest_INFO) == "table") then return nil end
	local sorted = {}
	for key, info in pairs(Storage.Quest_INFO) do
		if type(key) == "number" and type(info) == "table" then
			sorted[key] = info
		end
	end
	return sorted
end

-- Derive the main-quest number from the live quest card: match the goal stat
-- and target amount against Quest_INFO rows (refreshed via RequestQuestInfo).
local function inferMainQuestFromGui()
	local ok, inferred = pcall(function()
		local screen = player:FindFirstChild("PlayerGui")
			and player.PlayerGui:FindFirstChild("ScreenGui")
		local frame = screen and screen:FindFirstChild("MainQuestFrame")
		local questTxt = frame and frame:FindFirstChild("MaxFrame1")
			and frame.MaxFrame1:FindFirstChild("QuestTxt")
		local progTxt = frame and frame.MaxFrame1:FindFirstChild("ProgTxt")
		if not (questTxt and progTxt) then return nil end
		local statName = QUESTTXT_TO_STAT[questTxt.Text]
		if not statName then return nil end
		local _, target = progTxt.Text:match("([^/]+)/%s*([%d%.,%a]+)")
		local targetValue = parseAbbreviated(target or "")
		if not targetValue then return nil end
		local sorted = questInfoSorted()
		if not sorted then return nil end
		for index = 1, 40 do
			local info = sorted[index]
			if info and type(info.Req) == "table" then
				for _, row in ipairs(info.Req) do
					if type(row) == "table" and tonumber(row[statName])
						and math.abs(row[statName] - targetValue) / math.max(targetValue, 1) < 1e-6 then
						return index - 1 -- MainQuest.No is last completed quest; card shows No + 1
					end
				end
			end
		end
		return nil
	end)
	return ok and inferred or nil
end

local function syncFromLiveClientData()
	local data = App._clientPlrData
	if type(data) ~= "table" then return false end
	local prevQuestNo = Plr.mainQuestNo
	local prevDone = type(Plr.quest) == "table" and type(Plr.quest.MainQuest) == "table" and Plr.quest.MainQuest.Done or nil
	mirrorRoot(data)
	local newDone = type(Plr.quest) == "table" and type(Plr.quest.MainQuest) == "table" and Plr.quest.MainQuest.Done or nil
	if Plr.mainQuestNo ~= prevQuestNo or newDone ~= prevDone then
		Plr.lastQuestDelta = os.clock()
		if App.onSkillCatalogChanged then App.onSkillCatalogChanged() end
	end
	return true
end

local gcProfileCheckedAt = 0
local function hydrateFromClientGC()
	local now = os.clock()
	if App._clientPlrData then
		syncFromLiveClientData()
		return
	end
	-- Fast O(1) lookup via game's Roblox environment _G.ClientPlrData first.
	local okRenv, renvData = pcall(function()
		if type(getrenv) ~= "function" then return nil end
		local renv = getrenv()
		local g = type(renv) == "table" and renv._G or nil
		local cpd = type(g) == "table" and g.ClientPlrData or nil
		if type(cpd) == "table" and rawget(cpd, "FistStrength") ~= nil then
			return cpd
		end
		return nil
	end)
	if okRenv and type(renvData) == "table" then
		App._clientPlrData = renvData
		syncFromLiveClientData()
		return
	end
	if now - gcProfileCheckedAt < 5 then return end
	gcProfileCheckedAt = now
	pcall(function()
		if type(getgc) ~= "function" then return end
		for _, v in ipairs(getgc(true)) do
			if type(v) == "table" and rawget(v, "Next_FSMultiplier_Price") ~= nil and rawget(v, "Token") ~= nil then
				App._clientPlrData = v
				syncFromLiveClientData()
				break
			end
		end
	end)
end

local function guiHydrationPass()
	local infoFound = false
	hydrateFromClientGC()
	local ok, hydrationErr = pcall(function()
		Plr.hydrationTickCount = (Plr.hydrationTickCount or 0) + 1
		local screen = player:FindFirstChild("PlayerGui")
			and player.PlayerGui:FindFirstChild("ScreenGui")
		local info = screen and screen:FindFirstChild("MenuFrame")
			and screen.MenuFrame:FindFirstChild("InfoFrame")
		infoFound = not not info
		if info then
			for label, statName in pairs(GUI_TXT_TO_STAT) do
				local textLabel = info:FindFirstChild(label)
				local parsed = textLabel and parseAbbreviated(textLabel.Text)
				-- Continuous estimate until a server push confirms the exact value.
				if parsed and not Plr.pushed[statName] then
					Plr.stats[statName] = parsed
				end
			end
		end
		-- Token HUD fallback when injected after SetUpGuiInfo
		if not Plr.tokenKnown and screen then
			local gemBtn = screen:FindFirstChild("CurrentGemImgBtn")
			local amountLbl = gemBtn and gemBtn:FindFirstChild("AmountTxtBtn")
			if amountLbl and type(amountLbl.Text) == "string" then
				local cleaned = amountLbl.Text:gsub(",", "")
				local parsed = tonumber(cleaned:match("([%d%.]+)")) or parseAbbreviated(amountLbl.Text)
				if parsed then
					Plr.token = parsed
				end
			end
		end
		if not Plr.questKnown then
			local inferred = inferMainQuestFromGui()
			if inferred then
				Plr.mainQuestNo = inferred
				Plr.questKnown = true
				App:Note("sync", "main quest inferred from quest card: " .. tostring(inferred))
				if App.onSkillCatalogChanged then App.onSkillCatalogChanged() end
			end
		end
	end)
	Plr.hydrationErr = ok and nil or tostring(hydrationErr)
	Plr.hydrationLastAt = os.clock()
	Plr.hydrationInfoFound = infoFound
	return ok
end

task.spawn(function()
	-- Warm the storage mirrors the polite way (both opcodes verified read-only).
	App:PacedFire("OnClientEvent_Created")
	task.wait(1.5)
	App:PacedFire("RequestTrainingData")
	task.wait(1.5)
	App:PacedFire("RequestQuestInfo")
	while App.alive do
		guiHydrationPass()
		task.wait(3)
	end
end)

-- Incoming wire format (live-verified): OnClientEvent fires ONE message table
-- {verb, payload...}. Tolerate exotic multi-arg deliveries defensively.
App:Connect(Remote.OnClientEvent, function(first, second)
	local msg
	if type(first) == "table" and type(first[1]) == "string" then
		msg = first
	elseif type(second) == "table" and type(second[1]) == "string" then
		msg = second
	end
	if not msg then return end
	local verb, a, b, c = msg[1], msg[2], msg[3], msg[4]
	local okDispatcher, err = pcall(function()
		if verb == "SetUpGuiInfo" then
			-- Payload positions vary per delivery; feed every table we see.
			mirrorRoot(a)
			if type(b) == "table" then mirrorRoot(b) end
			if type(msg[2]) == "table" then mirrorRoot(msg[2]) end
			Plr.bootAt = os.clock()
			App:Note("sync", "Profile mirror synced (main quest " .. tostring(Plr.mainQuestNo) .. ")")
			if App.onSkillCatalogChanged then App.onSkillCatalogChanged() end
		elseif verb == "UpdateBasicStats" and type(a) == "table" then
			mirrorRoot(a)
			if a.QuestData then Plr.lastQuestDelta = os.clock() end
			if a.Inventory and App.onSkillCatalogChanged then App.onSkillCatalogChanged() end
		elseif GAIN_VERBS[verb] then
			-- Push shape: {verb, newTotal, gain[, bonus]}
			local total = tonumber(a) or tonumber(b)
			if total then
				Plr.stats[GAIN_VERBS[verb]] = total
				Plr.pushed[GAIN_VERBS[verb]] = true
			end
			if GAIN_VERBS[verb] == "BodyToughness" then
				Plr.lastBTGainAt = os.clock()
				Plr.lastBTGainAmount = tonumber(b) or tonumber(c) or 0
			end
			App:Confirmed(string.lower(GAIN_VERBS[verb]), "server granted +" .. formatShort(tonumber(b) or tonumber(c) or 0))
		elseif verb == "Inv_Handler" and type(a) == "table" then
			-- Inventory_Module.ReceiveInventoryUpdate(op, data, extra)
			if a.Items then Plr.items = a.Items end
			if a.Equipment then Plr.equipment = a.Equipment end
			if a.Inventory then
				Plr.inventoryFlags = a.Inventory
				if App.onSkillCatalogChanged then App.onSkillCatalogChanged() end
			end
		elseif verb == "EquipmentUpdated" and type(a) == "table" then
			Plr.equipment = a
			App:Confirmed("equip", "equipment update confirmed")
		elseif verb == "SetCompletion_Claimed_Handler" and type(a) == "table" then
			deepMerge(Plr.unlocks, a)
			App:Confirmed("index", "set reward claimed" .. (a.setID and (" (" .. tostring(a.setID) .. ")") or ""))
		elseif verb == "Collection_Claimed_Handler" and type(a) == "table" then
			deepMerge(Plr.unlocks, a)
			App:Confirmed("collection", "collection reward claimed")
		elseif verb == "OnDiscoverNPC" then
			if type(a) == "table" then deepMerge(Plr.discovery, a) end
			App:Confirmed("discover", "new area logged: " .. tostring(b or "unknown"))
		elseif verb == "UpdateToken_Handler" then
			local newBal = tonumber(a)
			if newBal then
				Plr.token = newBal
				Plr.tokenKnown = true
			end
			App:Confirmed("token", formatShort(newBal or 0))
		elseif verb == "GiveTokenNoti" then
			local newBal = tonumber(b)
			if newBal then
				Plr.token = newBal
				Plr.tokenKnown = true
			end
			App:Confirmed("token", "+" .. formatShort(tonumber(a) or 0))
		elseif verb == "Warning_EnemyTooStrong_Handler" then
			App.tooStrongAt = os.clock()
			local tier = App.currentMobTier or ((os.clock() - (App.lastMobAt or 0) <= 3) and App.lastMobTier or nil)
			if tier then
				App.mobBackoff[tier] = os.clock() + 90
			end
			App.dynGap = math.min((App.dynGap or 1) * 1.5, 4)
		elseif verb == "Warning_Msg_Handler" then
			local text = tostring(a or "")
			local lower = text:lower()
			if lower:find("too weak") or lower:find("less than 1%%") then
				App.tooStrongAt = os.clock()
				local tier = App.currentMobTier or ((os.clock() - (App.lastMobAt or 0) <= 3) and App.lastMobTier or nil)
				if tier then
					App.mobBackoff[tier] = os.clock() + 15
				end
				App:Note("monster", text)
				if not App._lastTooWeakNotifyAt or os.clock() - App._lastTooWeakNotifyAt > 15 then
					App._lastTooWeakNotifyAt = os.clock()
					pcall(function()
						if App._window then App._window:Notify(text, 3) end
					end)
				end
			elseif lower:find("this chain needs") or lower:find("chain is too heavy") then
				if App.HandleBTWeightWarning then
					App:HandleBTWeightWarning(text)
				end
			elseif lower:find("this dumbbell needs") or lower:find("dumbbell is too heavy") then
				if App.HandleFSWeightWarning then
					App:HandleFSWeightWarning(text)
				end
			end
		elseif verb == "EnterSafeZone" then
			Plr.inSafeZone = true
		elseif verb == "LeaveSafeZone" then
			Plr.inSafeZone = false
		elseif verb == "Update_Flying_Status" then
			Plr.flying = a == true
		elseif verb == "RankUp" then
			App:Confirmed("rank", "rank up to " .. tostring(a or "next"))
		elseif verb == "MultUpgraded_Handler" or verb == "MultiUpgraded_Handler" then
			if type(a) == "table" then
				mirrorMultipliers(a)
			end
			App:Confirmed("mult", "multiplier upgraded")
		elseif verb == "EquipWeight_Handler" or verb == "UnequipWeight_Handler" then
			local eq = tonumber(a)
			if verb == "UnequipWeight_Handler" then
				Plr.equippedWeight = eq or 0
			elseif eq ~= nil then
				Plr.equippedWeight = eq
			end
			if tonumber(b) then Plr.serverWalkSpeed = tonumber(b) end
			if tonumber(c) then Plr.serverJumpPower = tonumber(c) end
			if tonumber(msg[5]) then Plr.serverFlySpeed = tonumber(msg[5]) end
			Plr.weightAckSeq = (Plr.weightAckSeq or 0) + 1
			Plr.weightAckAt = os.clock()
			Plr.weightAckVerb = verb
		elseif verb == "OnEquipBTWeight" then
			local startBT = tonumber(a) or 0
			Plr.btChainStartBT = startBT
			if App.MatchBTChainByStartBT then
				Plr.equippedBTChain = App:MatchBTChainByStartBT(startBT)
			else
				Plr.equippedBTChain = (startBT > 0) and 1 or 0
			end
			Plr.btWeightAckSeq = (Plr.btWeightAckSeq or 0) + 1
			Plr.btWeightAckAt = os.clock()
			if App.bt then App.bt.zonesCacheAt = 0 end
		elseif verb == "OnEquipFSWeight" then
			Plr.equippedFSWeight = tonumber(a) or 0
			Plr.fsWeightAckSeq = (Plr.fsWeightAckSeq or 0) + 1
			Plr.fsWeightAckAt = os.clock()
		elseif verb == "SpecialCastOk" then
			if type(a) == "string" and tonumber(c) then
				Plr.specialSkillCdUntil[a] = os.clock() + tonumber(c)
			end
		elseif verb == "SkillEffect_Speed_Handler" then
			if tonumber(a) then Plr.serverWalkSpeed = tonumber(a) end
			if tonumber(b) then Plr.serverJumpPower = tonumber(b) end
			if tonumber(c) then Plr.serverFlySpeed = tonumber(c) end
		elseif verb == "TrainingData_Handler" then
			if App.bt then App.bt.zonesCacheAt = 0 end
		end
	end)
	if not okDispatcher then
		App:Note("sync", "mirror error: " .. tostring(err))
	end
end)

function App:GetStat(name)
	return tonumber(Plr.stats[name]) or 0
end

function App:MainQuestNo()
	if not (Plr.questKnown or Plr.bootAt) then return 0 end
	return Plr.mainQuestNo or 0
end

-- =====================================================================
-- Character binding: one arbiter owns every modification (house pattern)
-- =====================================================================
function App:Character()
	local c = player.Character
	local h = c and c:FindFirstChildOfClass("Humanoid")
	local r = c and c:FindFirstChild("HumanoidRootPart")
	if h and r and h.Health > 0 then return c, h, r end
end

function App:RestoreCharacter()
	local p = self.player
	if p.partConnection then p.partConnection:Disconnect() end
	if p.hpConnection then p.hpConnection:Disconnect() end
	if p.h and p.h.Parent then
		if p.speedOwned then p.h.WalkSpeed = p.walk end
		if p.jumpOwned then
			p.h.UseJumpPower = p.usedJumpPower ~= false
			p.h.JumpPower = p.power
			p.h.JumpHeight = p.height
		end
		if p.controlOwned then p.h.AutoRotate = p.rotate; p.h.PlatformStand = p.stand end
	end
	if p.collisionOwned then
		for part, value in pairs(p.collisions or {}) do
			if part.Parent then part.CanCollide = value end
		end
	end
	self.player = {}
end

function App:BindCharacter()
	local c, h, r = self:Character()
	if not c or self.player.character == c then return end
	self:CancelMove()
	self:RestoreCharacter()
	local p = {
		character = c, h = h, root = r,
		walk = h.WalkSpeed, power = h.JumpPower, height = h.JumpHeight,
		usedJumpPower = h.UseJumpPower,
		rotate = h.AutoRotate, stand = h.PlatformStand, anchored = r.Anchored,
		collisions = {},
	}
	self.player = p
	for _, part in ipairs(c:GetDescendants()) do
		if part:IsA("BasePart") then p.collisions[part] = part.CanCollide end
	end
	p.partConnection = c.DescendantAdded:Connect(function(part)
		if part:IsA("BasePart") then
			p.collisions[part] = part.CanCollide
			if self.move or self.flags.noclip then part.CanCollide = false end
		end
	end)
	if self.bt then
		self.bt.lastHP = h.Health
		self.bt.lastHPAt = os.clock()
		self.bt.lastMaxHP = h.MaxHealth
		self:ResetBTTransientState()
	end
	p.hpConnection = h.HealthChanged:Connect(function(newHP)
		self:OnBTHealthChanged(h, newHP)
	end)
end

function App:ApplyCharacter()
	if not self.alive then return end
	self:BindCharacter()
	local p = self.player
	if not p.h or not p.h.Parent then return end
	local moving = self.move ~= nil

	if self.flags.speed then
		p.h.WalkSpeed = self.config.speedValue
		p.speedOwned = true
	elseif p.speedOwned then
		local curWs = Plr.serverWalkSpeed or (App._clientPlrData and tonumber(App._clientPlrData.WalkSpeed)) or p.walk
		p.h.WalkSpeed = curWs
		p.speedOwned = false
	end
	if self.flags.jump then
		p.h.UseJumpPower = true
		p.h.JumpPower = self.config.jumpValue
		p.jumpOwned = true
	elseif p.jumpOwned then
		local curJp = Plr.serverJumpPower or (App._clientPlrData and tonumber(App._clientPlrData.JumpPower)) or p.power
		p.h.UseJumpPower = p.usedJumpPower ~= false
		p.h.JumpPower = curJp
		p.h.JumpHeight = p.height
		p.jumpOwned = false
	end
	if moving then
		if not p.controlOwned then
			p.rotate = p.h.AutoRotate
			p.stand = p.h.PlatformStand
		end
		p.h.AutoRotate = false
		p.h.PlatformStand = true
		p.controlOwned = true
	elseif p.controlOwned then
		p.h.AutoRotate = p.rotate
		p.h.PlatformStand = p.stand
		p.controlOwned = false
	end
	local suppress = moving or self.flags.noclip
	for part, value in pairs(p.collisions) do
		if part.Parent then
			if suppress then
				if not p.collisionOwned then p.collisions[part] = part.CanCollide end
				part.CanCollide = false
			elseif p.collisionOwned then
				part.CanCollide = value
			end
		else
			p.collisions[part] = nil
		end
	end
	p.collisionOwned = suppress
end

-- =====================================================================
-- Movement: direct teleport (single lease owner; no tweening in this script)
-- =====================================================================
function App:CancelMove(owner)
	local m = self.move
	if not m or (owner and m.owner ~= owner) then return end
	self.move = nil
	m.cancelled = true
	if m.root and m.root.Parent then
		m.root.Anchored = (self.flags.monster and self.mobFarmAnchorRoot == m.root) and true or false
	end
	if self.alive and self.player.character == player.Character then self:ApplyCharacter() end
end

function App:Move(key, token, position, offset)
	if not self:Valid(key, token) or not position then return false end
	if self.move then self:Note(key, "Movement is owned by " .. self.move.owner) return false end
	self:UnequipPushUp()
	self:BindCharacter()
	local c, h, r = self:Character()
	if not c then self:Note(key, "Waiting for character") return false end

	local destination = CFrame.new(position + Vector3.new(0, offset or self.config.offset, 0)) * r.CFrame.Rotation
	local m = { owner = key, root = r, character = c, anchored = r.Anchored }
	self.move = m
	local lease = { key = key, token = token }
	self.movementJob = lease
	local ok, err = pcall(function()
		self:ApplyCharacter()
		r.AssemblyLinearVelocity = Vector3.zero
		r.AssemblyAngularVelocity = Vector3.zero
		r.CFrame = destination -- instant teleport, straight to the anchor point
	end)
	if self.movementJob == lease then self.movementJob = nil end
	local completed = self.move == m and not m.cancelled
	if self.move == m then self:CancelMove() end
	if not ok then error(err) end
	if not completed or not self:Pause(key, token, 0.2) or player.Character ~= c or h.Health <= 0 then return false end
	local delta = r.Position - destination.Position
	local reached = Vector3.new(delta.X, 0, delta.Z).Magnitude < 10
		and math.abs(delta.Y) < 15 -- falling to the part floor is still a hit
	if not reached then self:Note(key, "Teleport corrected or target not reached") end
	return reached
end

-- Floor dwell: server validators reject airborne occupants; wait for a firm
-- landing plus a short replication dwell before zone-bound interactions.
function App:Grounded(key, token)
	local deadline = os.clock() + 3
	local _, h = self:Character()
	while h and h.FloorMaterial == Enum.Material.Air and os.clock() < deadline do
		if not self:Valid(key, token) then return false end
		task.wait(0.1)
		_, h = self:Character()
	end
	return self:Pause(key, token, 0.35)
end

-- =====================================================================
-- Non-mob NPCs (Map.QuestNPC, SpecialNpcs) — excludes mobs & mannequins
-- =====================================================================
function App:NpcFrontSpot(npcModel)
	if not npcModel then return nil, nil end
	local hrp = npcModel:FindFirstChild("HumanoidRootPart") or npcModel.PrimaryPart
	local cf = (hrp and hrp:IsA("BasePart")) and hrp.CFrame or npcModel:GetPivot()
	local npcPos = cf.Position
	local look = Vector3.new(cf.LookVector.X, 0, cf.LookVector.Z)
	if look.Magnitude < 0.05 then
		look = Vector3.new(0, 0, -1)
	else
		look = look.Unit
	end
	return npcPos + look * 6, npcPos
end

function App:ScanNPCs()
	local playerChars = {}
	for _, p in ipairs(Players:GetPlayers()) do
		if p.Character then playerChars[p.Character] = true end
	end
	local monstersFolder = workspace:FindFirstChild("Monsters")
	local seen, out = {}, {}
	local function add(m, category)
		if not m or seen[m] or not m:IsA("Model") then return end
		if monstersFolder and m:IsDescendantOf(monstersFolder) then return end
		if playerChars[m] then return end
		local name = tostring(m.Name or "")
		if name == "" or name == "Model" then return end
		seen[m] = true
		local frontPos, npcPos = self:NpcFrontSpot(m)
		if not npcPos then return end
		out[#out + 1] = {
			name = name,
			category = category,
			label = ("%s (%s)"):format(name, category),
			model = m,
			position = npcPos,
			frontPosition = frontPos,
		}
	end
	local map = workspace:FindFirstChild("Map")
	if map then
		for _, ch in ipairs(map:GetChildren()) do
			local lower = ch.Name:lower()
			if lower:find("npc") or lower:find("merchant") or lower:find("vendor") then
				if ch:IsA("Model") and ch:FindFirstChildOfClass("Humanoid") then
					add(ch, ch.Name)
				else
					for _, sub in ipairs(ch:GetChildren()) do
						add(sub, ch.Name)
					end
				end
			end
		end
	end
	local spNpcs = workspace:FindFirstChild("SpecialNpcs")
	if spNpcs then
		for _, sub in ipairs(spNpcs:GetChildren()) do
			add(sub, "SpecialNpcs")
		end
	end
	table.sort(out, function(a, b)
		if a.category ~= b.category then return a.category < b.category end
		return a.name < b.name
	end)
	return out
end

-- =====================================================================
-- Zone engine (best-zone rule derived from live-dumped training tables)
-- =====================================================================
local partCache, partCacheAt = {}, {}
local function resolvePart(path)
	local now = os.clock()
	local cached = partCache[path]
	if cached ~= nil then
		if typeof(cached) == "Instance" and cached.Parent then return cached end
		if cached == false and now - (partCacheAt[path] or 0) < 10 then return nil end
	end
	local ok, part = pcall(function()
		-- Paths recorded as game.Workspace.Map.Training_Collisions.<Stat>.<Part>;
		-- the leading "game" tokens the ROOT, not a child of game.
		local node = game
		for seg in string.gmatch(path, "[^.]+") do
			if seg ~= "game" then
				node = node:WaitForChild(seg, 3)
				if not node then return nil end
			end
		end
		return node
	end)
	partCache[path] = (ok and part) or false
	partCacheAt[path] = now
	return ok and part or nil
end

local function insidePart(root, part)
	if not root or not part or not part:IsA("BasePart") then return false end
	local local_ = part.CFrame:PointToObjectSpace(root.Position)
	local size = part.Size / 2
	return math.abs(local_.X) <= size.X + 2 and math.abs(local_.Y) <= size.Y + 4
		and math.abs(local_.Z) <= size.Z + 2
end

-- Condensed live-dumped zone tables. Stat key -> ascending list; the last
-- eligible entry is the best zone (argmax Give).
local ZONES = {
	FistStrength = {
		{ give = 1 },
		{ give = 10, mq = 4, part = "game.Workspace.Map.Training_Collisions.FistStrength.TrainingArea_2" },
		{ give = 100, mq = 10, part = "game.Workspace.Map.Training_Collisions.FistStrength.TrainingArea_3" },
		{ give = 2000, mq = 10, req = "FistStrength", threshold = 1e9, part = "game.Workspace.Map.Training_Collisions.FistStrength.TrainingArea_4" },
		{ give = 68900, mq = 10, req = "FistStrength", threshold = 1e11, part = "game.Workspace.Map.Training_Collisions.FistStrength.TrainingArea_5" },
		{ give = 1280000, mq = 10, req = "FistStrength", threshold = 1e13, part = "game.Workspace.Map.Training_Collisions.FistStrength.TrainingArea_6" },
	},
	BodyToughness = {
		{ give = 5, req = "Damage", threshold = 50, part = "game.Workspace.Map.Training_Collisions.BodyToughness.Water" },
		{ give = 10, req = "Damage", threshold = 5e3, part = "game.Workspace.Map.Training_Collisions.BodyToughness.FirePart" },
		{ give = 20, req = "Damage", threshold = 5e4, part = "game.Workspace.Map.Training_Collisions.BodyToughness.IcePart" },
		{ give = 50, req = "Damage", threshold = 5e5, part = "game.Workspace.Map.Training_Collisions.BodyToughness.TornadoTouchPart" },
		{ give = 100, req = "Damage", threshold = 5e6, part = "game.Workspace.Map.Training_Collisions.BodyToughness.LavaPart" },
		{ give = 2e3, req = "Damage", threshold = 5e8, part = "game.Workspace.Map.Training_Collisions.BodyToughness.GreenFirePart" },
		{ give = 4e4, req = "Damage", threshold = 5e10, part = "game.Workspace.Map.Training_Collisions.BodyToughness.AcidPart" },
		{ give = 8e5, req = "Damage", threshold = 5e12, part = "game.Workspace.Map.Training_Collisions.BodyToughness.LavaPart2" },
	},
	PsychicPower = {
		{ give = 1, mq = 3 },
		{ give = 10, mq = 10 },
		{ give = 100, mq = 10, req = "PsychicPower", threshold = 1e6, part = "game.Workspace.Map.Training_Collisions.PsychicPower.TrainingArea_3" },
		{ give = 1e4, mq = 10, req = "PsychicPower", threshold = 1e9, part = "game.Workspace.Map.Training_Collisions.PsychicPower.TrainingArea_4" },
		{ give = 1e6, mq = 10, req = "PsychicPower", threshold = 1e12, part = "game.Workspace.Map.Training_Collisions.PsychicPower.TrainingArea_5" },
		{ give = 1e8, mq = 10, req = "PsychicPower", threshold = 1e15, part = "game.Workspace.Map.Training_Collisions.PsychicPower.TrainingArea_6" },
		{ give = 2e9, req = "PsychicPower", threshold = 1e17, part = "game.Workspace.Map.Training_Collisions.PsychicPower.TrainingArea_7" },
		{ give = 4e10, req = "PsychicPower", threshold = 1e19, part = "game.Workspace.Map.Training_Collisions.PsychicPower.TrainingArea_8" },
		{ give = 8e11, req = "PsychicPower", threshold = 1e21, part = "game.Workspace.Map.Training_Collisions.PsychicPower.TrainingArea_9" },
		{ give = 6e13, req = "PsychicPower", threshold = 2.5e23, part = "game.Workspace.Map.Training_Collisions.PsychicPower.TrainingArea_10" },
		{ give = 5e15, req = "PsychicPower", threshold = 6e25, part = "game.Workspace.Map.Training_Collisions.PsychicPower.TrainingArea_11" },
		{ give = 4e17, req = "PsychicPower", threshold = 1.5e28, part = "game.Workspace.Map.Training_Collisions.PsychicPower.TrainingArea_12" },
		{ give = 1.2288e20, req = "PsychicPower", threshold = 9.4e28, part = "game.Workspace.Map.Training_Collisions.PsychicPower.TrainingArea_13" },
		{ give = 3.6864e22, req = "PsychicPower", threshold = 6.3e31, part = "game.Workspace.Map.Training_Collisions.PsychicPower.TrainingArea_14" },
		{ give = 1.10592e25, req = "PsychicPower", threshold = 3.5e34, part = "game.Workspace.Map.Training_Collisions.PsychicPower.TrainingArea_15" },
		{ give = 3.31776e27, req = "PsychicPower", threshold = 1.9e37, part = "game.Workspace.Map.Training_Collisions.PsychicPower.TrainingArea_16" },
		{ give = 9.95328e29, req = "PsychicPower", threshold = 7.2e39, part = "game.Workspace.Map.Training_Collisions.PsychicPower.TrainingArea_17" },
		{ give = 2.985984e32, req = "PsychicPower", threshold = 4.7e42, part = "game.Workspace.Map.Training_Collisions.PsychicPower.TrainingArea_18" },
	},
	MovementSpeed = {}, -- no zone parts: trained by running (AFK pads run-standing)
	JumpForce = {},     -- no zone parts: trained by jumping
}

local function zoneGateMet(zone)
	local mq = zone.mq or 0
	if zone.req then
		-- BT table stores its threshold under the misleading key "Damage";
		-- it compares the BodyToughness value (notes §3, live data).
		local reqStat = (zone.req == "Damage") and "BodyToughness" or zone.req
		if App:GetStat(reqStat) < (zone.threshold or 0) then return false end
	end
	return App:MainQuestNo() >= mq
end

-- Best zone the player ALREADY OCCUPIES (stand-in-place compliant).
function App:BestZoneHere(stat)
	local bestHere = nil
	for _, zone in ipairs(ZONES[stat] or {}) do
		if zoneGateMet(zone) then
			if zone.part then
				local part = resolvePart(zone.part)
				if part then
					local _, _, root = self:Character()
					if root and insidePart(root, part) then
						bestHere = zone
					end
				end
			else
				bestHere = zone -- global zone (base gains)
			end
		end
	end
	return bestHere
end

-- Strongest unlocked PART zone for FS/BT/PP (lists ascend in give).
function App:BestZoneForStat(stat)
	if stat == "BodyToughness" and (Plr.btChainStartBT or 0) > 0 then
		local btStat = self:GetStat("BodyToughness")
		local mq = self:MainQuestNo()
		local bestZone = nil
		for _, z in ipairs(self:GetBTZones()) do
			if z.part and z.part.Parent and mq >= (z.mq or 0) then
				local reqBT = z.chainReqBT or (z.damage * 2)
				if btStat >= reqBT and (not bestZone or z.give > bestZone.give) then
					bestZone = z
				end
			end
		end
		if bestZone then
			return { part = bestZone.part, stat = stat, give = bestZone.give }
		end
		return nil
	end
	local storageKey = (stat == "FistStrength" and "FS_Training")
		or (stat == "PsychicPower" and "PP_Training")
		or nil
	if storageKey and StorageOK and type(Storage[storageKey]) == "table" then
		local statVal = self:GetStat(stat)
		local mq = self:MainQuestNo()
		local bestPart, bestGive = nil, -1
		for _, entry in ipairs(Storage[storageKey]) do
			if type(entry) == "table" and type(entry.Req) == "table" then
				local part = entry.Req.BeInPart
				if typeof(part) == "Instance" and part:IsA("BasePart") and part.Parent then
					local reqVal = tonumber(entry.Req[stat]) or 0
					local reqMq = tonumber(entry.Req.MainQuest) or 0
					local give = tonumber(entry.Give) or 0
					if statVal >= reqVal and mq >= reqMq and give > bestGive then
						bestPart, bestGive = part, give
					end
				end
			end
		end
		if bestPart then
			return { part = bestPart, stat = stat, give = bestGive }
		end
	end
	local list = ZONES[stat]
	if not list then return nil end
	for index = #list, 1, -1 do
		local zone = list[index]
		if zone.part and zoneGateMet(zone) then
			local part = resolvePart(zone.part)
			if part then
				return { part = part, stat = stat, give = zone.give }
			end
		elseif not zone.part then
			break -- global base zone qualifies everywhere; no part teleport needed
		end
	end
	return nil
end

-- =====================================================================
-- Adaptive Body Toughness engine (dynamic survivability + safe push loop)
-- =====================================================================
local BT_ZONE_LABELS = {
	Water = "Water",
	FirePart = "Fire",
	IcePart = "Ice",
	TornadoTouchPart = "Tornado",
	LavaPart = "Volcano",
	GreenFirePart = "Green Fire",
	AcidPart = "Acid",
	LavaPart2 = "Lava Part 2",
}

local BT_HIT_MARGIN = 0.15       -- 15% safety cushion above single-hit damage
local BT_USABLE_HP_FRAC = 0.985  -- targetable ceiling of MaxHealth without stalling at 99.9%
local BT_MAX_TARGET_HITS = 5     -- cap pre-entry wait once 5+ consecutive hits are banked

App.bt = {
	obs = {},                    -- keyed by zone.key: { maxHit, lastHit, recentHits, tickInterval, zeroDamage, measuredBT, measuredMaxHP, measuredAt, lastHitAt, hits }
	zonesCache = nil,
	zonesCacheAt = 0,
	lastHP = nil,
	lastHPAt = 0,
	lastMaxHP = nil,
	regenPerSec = nil,
	monitoringZone = nil,
	enteredZoneAt = 0,
	ownerKey = nil,
	activePushZone = nil,
	activeRetreatHP = 0,
	safeReturnPos = nil,
	inPushZone = false,
	retreatRequested = false,
	retreatedAlready = false,
	hitsThisVisit = 0,
	pushCooldownUntil = 0,
	lastPlan = nil,
	statusLine = "idle",
}

function App:HasOwnedTool(toolName)
	local bp = player:FindFirstChildOfClass("Backpack")
	local c = player.Character
	return (bp ~= nil and bp:FindFirstChild(toolName) ~= nil)
		or (c ~= nil and c:FindFirstChild(toolName) ~= nil)
end

function App:EquipPushUpForBT()
	local c, h = self:Character()
	local bp = player:FindFirstChildOfClass("Backpack")
	if not (c and h and bp) then return false end
	local held = c:FindFirstChildOfClass("Tool")
	if held and held.Name == "Push Up" then return true end
	local tool = bp:FindFirstChild("Push Up")
	if tool then
		pcall(function() h:EquipTool(tool) end)
		return true
	end
	return false
end

function App:UnequipAllTools()
	local c = player.Character
	local h = c and c:FindFirstChildOfClass("Humanoid")
	if not (c and h) then return false end
	-- Only unequips Tool instances (Fist Training, Meditate, Push Up, Weight tool);
	-- welded SPTS_Weight Parts stay intact.
	local hadTool = c:FindFirstChildOfClass("Tool") ~= nil
	pcall(function() h:UnequipTools() end)
	return hadTool
end

function App:UnequipPushUp()
	local c = player.Character
	local h = c and c:FindFirstChildOfClass("Humanoid")
	local held = c and c:FindFirstChild("Push Up")
	if held and held:IsA("Tool") and h then
		pcall(function() h:UnequipTools() end)
		return true
	end
	return false
end

function App:ResetBTTransientState(onlyOwnerKey)
	local bt = self.bt
	if not bt then return end
	if onlyOwnerKey and bt.ownerKey ~= onlyOwnerKey then return end
	self:UnequipPushUp()
	bt.monitoringZone = nil
	bt.enteredZoneAt = 0
	bt.ownerKey = nil
	bt.activePushZone = nil
	bt.activeRetreatHP = 0
	bt.safeReturnPos = nil
	bt.inPushZone = false
	bt.retreatRequested = false
	bt.retreatedAlready = false
	bt.hitsThisVisit = 0
end

function App:EmergencyEscapePushZone(onlyOwnerKey)
	local bt = self.bt
	if not (bt and bt.activePushZone and bt.safeReturnPos) then return false end
	if onlyOwnerKey and bt.ownerKey ~= onlyOwnerKey then return false end
	local _, _, r = self:Character()
	if not r then return false end
	local part = bt.activePushZone.part
	if part and part.Parent and insidePart(r, part) and not self.move then
		r.AssemblyLinearVelocity = Vector3.zero
		r.AssemblyAngularVelocity = Vector3.zero
		r.CFrame = CFrame.new(bt.safeReturnPos + Vector3.new(0, 2, 0)) * r.CFrame.Rotation
		bt.retreatedAlready = true
		return true
	end
	return false
end

local function resolveBTEntryPart(beInPart)
	if typeof(beInPart) == "Instance" and beInPart:IsA("BasePart") then
		return beInPart
	end
	if type(beInPart) == "table" then
		if type(beInPart.Path) == "string" then
			local p = resolvePart(beInPart.Path)
			if p then return p end
		end
		if type(beInPart.Name) == "string" then
			return resolvePart("game.Workspace.Map.Training_Collisions.BodyToughness." .. beInPart.Name)
		end
	end
	return nil
end

function App:GetBTZones()
	local now = os.clock()
	local cached = self.bt.zonesCache
	if cached and now - (self.bt.zonesCacheAt or 0) < 5 then
		local intact = true
		for _, z in ipairs(cached) do
			if not z.part or not z.part.Parent then
				intact = false
				break
			end
		end
		if intact and #cached > 0 then
			return cached
		end
	end

	local out, seenParts, seenKeys = {}, {}, {}
	local function addZone(part, key, damage, give, mq)
		if not (part and part:IsA("BasePart")) then return end
		if seenParts[part] or seenKeys[key] then return end
		seenParts[part] = true
		seenKeys[key] = true
		damage = tonumber(damage) or 0
		give = tonumber(give) or 0
		out[#out + 1] = {
			key = key,
			label = BT_ZONE_LABELS[key] or key,
			part = part,
			damage = damage,
			recBT = damage * 2,
			give = give,
			baseGive = give,
			mq = tonumber(mq) or 0,
		}
	end

	if StorageOK and type(Storage.BT_Training) == "table" then
		for idx, entry in ipairs(Storage.BT_Training) do
			if type(entry) == "table" and entry.Req then
				local part = resolveBTEntryPart(entry.Req.BeInPart)
				local key = (part and part.Name)
					or (type(entry.Req.BeInPart) == "table" and entry.Req.BeInPart.Name)
					or ("BT_" .. tostring(idx))
				addZone(part, key, entry.Damage, entry.Give, entry.Req.MainQuest)
			end
		end
	end

	for _, entry in ipairs(ZONES.BodyToughness or {}) do
		if entry.part then
			local part = resolvePart(entry.part)
			local key = (part and part.Name) or entry.part:match("([^.]+)$") or "BT"
			addZone(part, key, entry.threshold, entry.give, entry.mq)
		end
	end

	table.sort(out, function(a, b)
		if a.give ~= b.give then return a.give < b.give end
		return a.damage < b.damage
	end)
	local activeChain = nil
	if (Plr.btChainStartBT or 0) > 0 then
		if App.FindBTChainEntryByStartBT then
			activeChain = App:FindBTChainEntryByStartBT(Plr.btChainStartBT)
		end
		if not activeChain then
			activeChain = { AreaStartBT = Plr.btChainStartBT, ReqGrowth = 2.65, GiveMulti = nil, GiveGrowth = 2 }
		end
	end
	for i, z in ipairs(out) do
		z.tier = i
		if activeChain and activeChain.AreaStartBT then
			local reqGrowth = tonumber(activeChain.ReqGrowth) or 2.65
			local giveGrowth = tonumber(activeChain.GiveGrowth) or 2
			z.chainReqBT = activeChain.AreaStartBT * (reqGrowth ^ (i - 1))
			if tonumber(activeChain.GiveMulti) then
				z.give = activeChain.GiveMulti * (giveGrowth ^ (i - 1))
			end
		else
			z.chainReqBT = nil
		end
	end

	self.bt.zonesCache = out
	self.bt.zonesCacheAt = now
	return out
end

-- Pure survivability evaluator for a single BT zone.
-- Note: In SPTS Remake, Humanoid.MaxHealth stays normalized (100) while zone hits scale
-- linearly with zone.damage and inversely with effective toughness.
local function evaluateBTZone(zone, btStat, mq, health, maxHealth, obs, reservePct, regenPerSec, scaleRef)
	local chainBlocked = zone.chainReqBT ~= nil and btStat < zone.chainReqBT
	if mq < (zone.mq or 0) or maxHealth <= 0 or chainBlocked then
		return {
			zone = zone,
			eligible = false,
			survivable = false,
			isSafe = false,
			estHit = zone.damage,
			measured = false,
			maxHits = 0,
			targetHits = 0,
			enterHP = math.huge,
			retreatHP = math.huge,
			bufferHP = 0,
		}
	end

	local obsValid = obs ~= nil and (not obs.measuredMaxHP or maxHealth >= obs.measuredMaxHP * 0.95)
	local obsBT = obsValid and tonumber(obs.measuredBT) or nil
	local rawObsHit = obsValid and (obs.rawMaxHit or obs.maxHit or 0) or 0
	-- Invalidate stale measured hits once BodyToughness grows significantly so we re-probe
	-- at the character's new defense instead of waiting forever on an outdated hit.
	local obsFresh = obsValid and (not obsBT or btStat < math.max(obsBT * 1.25, obsBT + 20))
		and not (obsBT and obsBT < zone.recBT and btStat >= zone.recBT)
	local estHit, measured
	if obsFresh and obs.zeroDamage == true then
		estHit = 0
		measured = true
	elseif obsFresh and rawObsHit > 0 then
		estHit = math.max(obs.lastHit or 0, rawObsHit)
		measured = true
	else
		measured = false
		if obsValid and rawObsHit > 0 and obsBT and obsBT > 0 then
			-- Scale down previous measurement proportionally to BT growth for safe re-entry.
			estHit = rawObsHit * (obsBT / math.max(btStat, 1))
		elseif scaleRef and scaleRef.rawHit > 0 and scaleRef.damage > 0 then
			-- Empirical cross-tier scaling from a live-measured zone on this character.
			local btScale = (scaleRef.bt and scaleRef.bt > 0) and (scaleRef.bt / math.max(btStat, scaleRef.bt)) or 1
			estHit = scaleRef.rawHit * (zone.damage / scaleRef.damage) * btScale
		elseif btStat >= zone.recBT then
			-- Conservative probe estimate when BT >= recBT (e.g. Water still deals chip/moderate
			-- damage at 10x recBT in SPTS Remake; ObserveSafeZoneTelemetry promotes if 0 dmg).
			estHit = maxHealth * 0.25
		elseif maxHealth <= 1000 then
			-- Normalized 100-HP bar fallback before any lower-zone hit is observed (conservative 0% armor).
			estHit = maxHealth * (zone.damage / (10 * math.max(btStat, 1)))
		else
			estHit = zone.damage
		end
	end

	-- Chip damage (< 5% MaxHealth) on a zone whose BT requirement is already met
	-- and whose regen covers the DPS is safe for recovery.
	if estHit > 0 and btStat >= zone.recBT and estHit <= maxHealth * 0.05 then
		local tickDt = (obsValid and obs and obs.tickInterval) or 1.0
		if (regenPerSec and (estHit / tickDt) <= regenPerSec * 0.9) or estHit <= maxHealth * 0.02 then
			estHit = 0
		end
	end

	if estHit <= 0 then
		return {
			zone = zone,
			eligible = true,
			survivable = true,
			isSafe = true,
			estHit = 0,
			measured = measured,
			maxHits = math.huge,
			targetHits = math.huge,
			enterHP = 0,
			retreatHP = 0,
			bufferHP = 0,
		}
	end

	local reserveFrac = math.clamp(tonumber(reservePct) or 15, 5, 50) / 100
	local bufferHP = math.max(estHit * BT_HIT_MARGIN, maxHealth * reserveFrac, 10)
	local retreatHP = estHit + bufferHP
	local usableMaxHP = maxHealth * BT_USABLE_HP_FRAC

	if usableMaxHP < retreatHP then
		return {
			zone = zone,
			eligible = true,
			survivable = false,
			isSafe = false,
			estHit = estHit,
			measured = measured,
			maxHits = 0,
			targetHits = 0,
			enterHP = math.huge,
			retreatHP = retreatHP,
			bufferHP = bufferHP,
		}
	end

	local maxHits = 1 + math.floor((usableMaxHP - retreatHP) / estHit)
	local targetHits = math.min(maxHits, BT_MAX_TARGET_HITS)
	local enterHP = math.min(retreatHP + (targetHits - 1) * estHit, usableMaxHP)

	return {
		zone = zone,
		eligible = true,
		survivable = true,
		isSafe = false,
		estHit = estHit,
		measured = measured,
		maxHits = maxHits,
		targetHits = targetHits,
		enterHP = enterHP,
		retreatHP = retreatHP,
		bufferHP = bufferHP,
	}
end

-- Pure planner: selects the best zero-damage/chip-safe recovery zone and highest-tier push zone.
local function btObsKey(zoneKey, chainTier)
	return tostring(chainTier or 0) .. ":" .. tostring(zoneKey)
end

local function selectBTPlan(zones, btStat, mq, health, maxHealth, obsByKey, reservePct, regenPerSec, chainTier)
	-- Pick highest-tier zone with a valid measured raw hit (for this chain tier) to scale unmeasured tiers accurately.
	local scaleRef = nil
	for i = #(zones or {}), 1, -1 do
		local z = zones[i]
		local obs = obsByKey and obsByKey[btObsKey(z.key, chainTier)]
		if obs and (not obs.measuredMaxHP or maxHealth >= obs.measuredMaxHP * 0.95) then
			local rawHit = obs.rawMaxHit or obs.maxHit or 0
			if rawHit > 0 and z.damage > 0 then
				scaleRef = { rawHit = rawHit, damage = z.damage, key = z.key, bt = obs.measuredBT }
				break
			end
		end
	end

	local evals = {}
	local safeEval = nil
	for _, z in ipairs(zones or {}) do
		local ev = evaluateBTZone(z, btStat, mq, health, maxHealth, obsByKey and obsByKey[btObsKey(z.key, chainTier)], reservePct, regenPerSec, scaleRef)
		evals[#evals + 1] = ev
		if ev.eligible and ev.isSafe then
			safeEval = ev
		end
	end

	local minPushGive = safeEval and safeEval.zone.give or 0
	local pushEval = nil
	local nextLockedEval = nil
	for i = #evals, 1, -1 do
		local ev = evals[i]
		if ev.eligible and ev.zone.give > minPushGive then
			if ev.survivable and not pushEval then
				pushEval = ev
			elseif not ev.survivable then
				nextLockedEval = ev
			end
		end
	end

	return {
		zones = zones,
		evals = evals,
		safe = safeEval,
		push = pushEval,
		nextLocked = nextLockedEval,
		scaleRef = scaleRef,
		chainTier = chainTier or 0,
	}
end

function App:BuildBTPlan(health, maxHealth)
	local zones = self:GetBTZones()
	local chainTier = Plr.equippedBTChain or 0
	local plan = selectBTPlan(
		zones,
		self:GetStat("BodyToughness"),
		self:MainQuestNo(),
		health,
		maxHealth,
		self.bt.obs,
		self.config.btReservePct,
		self.bt.regenPerSec,
		chainTier
	)
	self.bt.lastScaleRef = plan.scaleRef
	return plan
end

function App:OnBTHealthChanged(h, newHP)
	if not (self.alive and self.ready) then return end
	local btState = self.bt
	if not btState then return end
	local now = os.clock()
	local maxHP = h.MaxHealth or 0
	local prevHP = btState.lastHP
	local prevAt = btState.lastHPAt or now
	btState.lastHP = newHP
	btState.lastHPAt = now
	btState.lastMaxHP = maxHP

	if not prevHP or maxHP <= 0 then return end

	local chainTier = Plr.equippedBTChain or 0
	local delta = prevHP - newHP
	local minHitDelta = math.max(0.01, maxHP * 0.0001)
	if delta > minHitDelta and delta < maxHP * 0.99 and not self.move then
		local zone = btState.monitoringZone
		local _, _, r = self:Character()
		if zone and zone.part and zone.part.Parent and r and insidePart(r, zone.part)
			and not (self.flags.monster == true or self.currentMobTier ~= nil)
			and (btState.activePushZone ~= nil or self.flags.train or self.flags.quests or self.flags.sideQuests)
			and now - (btState.enteredZoneAt or 0) >= 0.04 then
			local curBT = self:GetStat("BodyToughness")
			local oKey = btObsKey(zone.key, chainTier)
			local obs = btState.obs[oKey]
			if not obs or (obs.measuredMaxHP and maxHP < obs.measuredMaxHP * 0.95)
				or (obs.measuredBT and curBT >= math.max(obs.measuredBT * 1.25, obs.measuredBT + 20)) then
				obs = { recentHits = {}, hits = 0 }
				btState.obs[oKey] = obs
			end
			if obs.lastHitAt and (now - obs.lastHitAt) >= 0.25 and (now - obs.lastHitAt) <= 6.0 then
				local dt = now - obs.lastHitAt
				obs.tickInterval = obs.tickInterval and (0.35 * dt + 0.65 * obs.tickInterval) or dt
			end
			obs.lastHit = delta
			obs.lastHitAt = now
			obs.hits = (obs.hits or 0) + 1
			obs.zeroDamage = false
			obs.measuredBT = curBT
			obs.measuredMaxHP = maxHP
			obs.measuredAt = now
			obs.recentHits = obs.recentHits or {}
			table.insert(obs.recentHits, delta)
			if #obs.recentHits > 3 then
				table.remove(obs.recentHits, 1)
			end
			-- Use median of up to 3 recent hits so a single stray PvP hit or batched multi-tick
			-- does not permanently lock out a zone.
			local sortedHits = {}
			for _, hitVal in ipairs(obs.recentHits) do
				sortedHits[#sortedHits + 1] = hitVal
			end
			table.sort(sortedHits)
			local repHit = sortedHits[math.ceil(#sortedHits / 2)] or delta
			obs.maxHit = repHit
			obs.rawMaxHit = repHit

			if btState.activePushZone and btState.activePushZone.key == zone.key then
				btState.hitsThisVisit = (btState.hitsThisVisit or 0) + 1
				local eval = evaluateBTZone(zone, obs.measuredBT, self:MainQuestNo(), newHP, maxHP, obs, self.config.btReservePct, btState.regenPerSec, nil)
				btState.activeRetreatHP = eval.retreatHP
				if newHP <= eval.retreatHP then
					btState.retreatRequested = true
					self:EmergencyEscapePushZone()
				end
			end
		end
	elseif delta < -minHitDelta then
		local heal = -delta
		local dt = now - prevAt
		if dt >= 0.15 and dt <= 5.0 and newHP < maxHP and prevHP > 0 then
			local zone = btState.monitoringZone
			local obs = zone and btState.obs[btObsKey(zone.key, chainTier)] or nil
			local recentlyHit = obs and obs.lastHitAt and (now - obs.lastHitAt) < 0.35
			if not recentlyHit then
				local rate = heal / dt
				btState.regenPerSec = btState.regenPerSec and (0.25 * rate + 0.75 * btState.regenPerSec) or rate
			end
		end
	end
end

function App:ObserveSafeZoneTelemetry(zone, h)
	if not (zone and h) then return end
	local now = os.clock()
	local btState = self.bt
	local oKey = btObsKey(zone.key, Plr.equippedBTChain or 0)
	local obs = btState.obs[oKey]
	local elapsed = now - (btState.enteredZoneAt or now)
	if elapsed < 2.8 then return end
	if obs and obs.lastHitAt and obs.lastHitAt >= (btState.enteredZoneAt or 0) then
		-- Took actual damage in this zone: if HP dropped noticeably, ensure it isn't marked zeroDamage.
		if h.Health < h.MaxHealth * 0.85 then
			obs.zeroDamage = false
		end
		return
	end
	btState.obs[oKey] = btState.obs[oKey] or { recentHits = {}, hits = 0 }
	local entry = btState.obs[oKey]
	entry.zeroDamage = true
	entry.maxHit = 0
	entry.rawMaxHit = 0
	entry.lastHit = 0
	entry.measuredBT = self:GetStat("BodyToughness")
	entry.measuredMaxHP = h.MaxHealth
	entry.measuredAt = now
end

function App:RetreatToSafeBT(key, token, safePos, safePart, safeLabel, safeZoneObj)
	self:EmergencyEscapePushZone()
	local btState = self.bt
	btState.activePushZone = nil
	btState.activeRetreatHP = 0
	btState.inPushZone = false
	btState.retreatRequested = false
	btState.retreatedAlready = false
	btState.pushCooldownUntil = os.clock() + 0.6
	btState.monitoringZone = safeZoneObj
	btState.enteredZoneAt = os.clock()

	if not safePos then return false end
	btState.statusLine = "RETREATING -> " .. tostring(safeLabel)
	self:Note(key, "BT retreat -> " .. tostring(safeLabel))

	for attempt = 1, 2 do
		if not self:Valid(key, token) then return false end
		local _, h, r = self:Character()
		if not (h and r) then return false end
		if (safePart and safePart.Parent and insidePart(r, safePart)) or (not safePart and (r.Position - safePos).Magnitude <= 12) then
			return true
		end
		if self:Move(key, token, safePos, 2) then
			self:Grounded(key, token)
			return true
		end
		if attempt == 1 then
			task.wait(0.1)
		end
	end
	return false
end

function App:DwellInPushBTZone(key, token, push, safePos, safePart, safeLabel, safeZoneObj, isRotating, continueFn, equipFist)
	local btState = self.bt
	local noteAt = 0
	local checkAt = 0
	while self:Valid(key, token) do
		if self.flags.monster == true or self.currentMobTier ~= nil or not self.flags.adaptiveBT then
			self:RetreatToSafeBT(key, token, safePos, safePart, safeLabel, safeZoneObj)
			return
		end
		if continueFn then
			if os.clock() >= checkAt then
				checkAt = os.clock() + 0.2
				if not continueFn() then
					self:RetreatToSafeBT(key, token, safePos, safePart, safeLabel, safeZoneObj)
					return
				end
			end
		elseif self:IsCombatOrQuestActive() or not self:EffectiveTrainingFlags().BodyToughness then
			self:RetreatToSafeBT(key, token, safePos, safePart, safeLabel, safeZoneObj)
			return
		end
		if isRotating and os.clock() >= (self.zoneDwellUntil or 0) then
			self:RetreatToSafeBT(key, token, safePos, safePart, safeLabel, safeZoneObj)
			return
		end
		if btState.lastPlan and (btState.lastPlan.chainTier or 0) ~= (Plr.equippedBTChain or 0) then
			self:RetreatToSafeBT(key, token, safePos, safePart, safeLabel, safeZoneObj)
			return
		end
		if equipFist then
			self:EquipToolForStat("FistStrength", os.clock())
		end

		local _, h, r = self:Character()
		if not (h and r) then
			self:ResetBTTransientState()
			return
		end

		local obs = btState.obs[btObsKey(push.zone.key, Plr.equippedBTChain or 0)]
		local curEval = evaluateBTZone(
			push.zone,
			self:GetStat("BodyToughness"),
			self:MainQuestNo(),
			h.Health,
			h.MaxHealth,
			obs,
			self.config.btReservePct,
			btState.regenPerSec,
			btState.lastScaleRef
		)
		btState.activeRetreatHP = curEval.retreatHP

		if btState.retreatRequested or btState.retreatedAlready
			or (not curEval.eligible)
			or (not curEval.isSafe and (not curEval.survivable or h.Health <= curEval.retreatHP)) then
			if curEval.isSafe then
				-- Promoted to safe zone mid-visit
				btState.activePushZone = nil
				btState.inPushZone = false
				btState.retreatRequested = false
				btState.retreatedAlready = false
				return
			end
			self:RetreatToSafeBT(key, token, safePos, safePart, safeLabel, safeZoneObj)
			return
		end

		-- Check if zone proved harmless (zero damage after >= 3.2s with BT tick or full HP)
		local elapsed = os.clock() - (btState.enteredZoneAt or os.clock())
		if elapsed >= 3.2 and (not obs or not obs.lastHitAt or obs.lastHitAt < btState.enteredZoneAt)
			and (h.Health >= h.MaxHealth * 0.99 or (Plr.lastBTGainAt or 0) >= btState.enteredZoneAt) then
			self:ObserveSafeZoneTelemetry(push.zone, h)
			btState.activePushZone = nil
			btState.inPushZone = false
			btState.statusLine = ("PROMOTED %s (+%s) to safe"):format(push.zone.label, formatShort(push.zone.give))
			return
		end

		if not insidePart(r, push.zone.part) then
			if h.Health >= curEval.enterHP then
				if not self:Move(key, token, push.zone.part.Position, 2) then
					self:RetreatToSafeBT(key, token, safePos, safePart, safeLabel, safeZoneObj)
					return
				end
			else
				self:RetreatToSafeBT(key, token, safePos, safePart, safeLabel, safeZoneObj)
				return
			end
		end

		local now = os.clock()
		if now - noteAt >= 0.2 then
			noteAt = now
			local hitsLeft = (curEval.estHit > 0)
				and math.max(0, 1 + math.floor((h.Health - curEval.retreatHP) / curEval.estHit))
				or 99
			local msg = ("PUSH %s (+%s) | HP %s/%s | ~%d hit(s) left (retreat <= %s)"):format(
				push.zone.label,
				formatShort(push.zone.give),
				formatShort(h.Health),
				formatShort(h.MaxHealth),
				hitsLeft,
				formatShort(curEval.retreatHP)
			)
			btState.statusLine = msg
			self:Note(key, "BT " .. msg)
		end
		task.wait(0.04)
	end
end

function App:AdaptiveBTStep(key, token, isRotating, continueFn, equipFist)
	local _, h, r = self:Character()
	if not (h and r) then
		self:ResetBTTransientState(key)
		return
	end

	local btState = self.bt
	btState.ownerKey = key
	local plan = self:BuildBTPlan(h.Health, h.MaxHealth)
	btState.lastPlan = plan

	local safeEval = plan.safe
	local pushEval = plan.push
	local safeZoneObj = safeEval and safeEval.zone or nil
	local safePart = safeZoneObj and safeZoneObj.part or nil
	local safePos, safeLabel, safeGive
	if safePart then
		safePos = safePart.Position
		safeLabel = safeZoneObj.label
		safeGive = safeZoneObj.give
	else
		local baseZone = plan.zones and plan.zones[1]
		if baseZone and baseZone.part then
			local offsetX = (baseZone.part.Size.X * 0.5) + 12
			safePos = baseZone.part.Position + Vector3.new(offsetX, 0, 0)
			safeLabel = "Outside " .. baseZone.label
			safeGive = 0
		end
	end

	if pushEval then
		local pushPart = pushEval.zone.part
		if insidePart(r, pushPart) then
			if h.Health <= pushEval.retreatHP or btState.retreatRequested then
				self:RetreatToSafeBT(key, token, safePos, safePart, safeLabel, safeZoneObj)
				return
			end
			btState.monitoringZone = pushEval.zone
			btState.activePushZone = pushEval.zone
			btState.activeRetreatHP = pushEval.retreatHP
			btState.safeReturnPos = safePos
			btState.inPushZone = true
			if (btState.enteredZoneAt or 0) == 0 then
				btState.enteredZoneAt = os.clock()
			end
			self:DwellInPushBTZone(key, token, pushEval, safePos, safePart, safeLabel, safeZoneObj, isRotating, continueFn, equipFist)
			return
		end

		if h.Health >= pushEval.enterHP and os.clock() >= (btState.pushCooldownUntil or 0) then
			btState.monitoringZone = pushEval.zone
			btState.activePushZone = pushEval.zone
			btState.activeRetreatHP = pushEval.retreatHP
			btState.safeReturnPos = safePos
			btState.enteredZoneAt = os.clock()
			btState.inPushZone = true
			btState.retreatRequested = false
			btState.retreatedAlready = false
			btState.hitsThisVisit = 0
			local enterMsg = ("ENTER %s (+%s) | est %s/hit | ~%d hit(s)"):format(
				pushEval.zone.label,
				formatShort(pushEval.zone.give),
				formatShort(pushEval.estHit),
				pushEval.targetHits
			)
			btState.statusLine = enterMsg
			self:Note(key, "BT " .. enterMsg)

			if not self:Move(key, token, pushPart.Position, 2) then
				if btState.retreatRequested or btState.retreatedAlready then
					self:RetreatToSafeBT(key, token, safePos, safePart, safeLabel, safeZoneObj)
				else
					self:ResetBTTransientState()
				end
				return
			end

			-- Grounded wait that aborts instantly if a hit drops HP below retreatHP
			local groundDeadline = os.clock() + 3.0
			local _, gh = self:Character()
			while gh and gh.FloorMaterial == Enum.Material.Air and os.clock() < groundDeadline do
				if not self:Valid(key, token) then return end
				if btState.retreatRequested or gh.Health <= pushEval.retreatHP then
					self:RetreatToSafeBT(key, token, safePos, safePart, safeLabel, safeZoneObj)
					return
				end
				task.wait(0.05)
				_, gh = self:Character()
			end
			local settleDeadline = os.clock() + 0.35
			while os.clock() < settleDeadline do
				if not self:Valid(key, token) then return end
				local _, sh = self:Character()
				if not sh or btState.retreatRequested or sh.Health <= pushEval.retreatHP then
					self:RetreatToSafeBT(key, token, safePos, safePart, safeLabel, safeZoneObj)
					return
				end
				task.wait(0.04)
			end

			self:DwellInPushBTZone(key, token, pushEval, safePos, safePart, safeLabel, safeZoneObj, isRotating, continueFn, equipFist)
			return
		end
	end

	-- Recovering in safe zone (or farming best safe zone when no higher zone is survivable yet)
	btState.activePushZone = nil
	btState.activeRetreatHP = 0
	btState.inPushZone = false
	btState.retreatRequested = false
	btState.retreatedAlready = false

	if safePart then
		local inSafe = insidePart(r, safePart)
		if not inSafe and (r.Position - safePos).Magnitude > 14 then
			btState.monitoringZone = safeZoneObj
			btState.enteredZoneAt = os.clock()
			self:Note(key, ("BT safe -> %s (+%s)"):format(safeLabel, formatShort(safeGive)))
			if not self:Move(key, token, safePos, 2) then return end
			if not self:Grounded(key, token) then return end
		else
			if btState.monitoringZone ~= safeZoneObj then
				btState.monitoringZone = safeZoneObj
				btState.enteredZoneAt = os.clock()
			end
			self:ObserveSafeZoneTelemetry(safeZoneObj, h)
		end
	elseif safePos then
		local baseZone = plan.zones and plan.zones[1]
		if baseZone and baseZone.part and insidePart(r, baseZone.part) then
			btState.monitoringZone = nil
			self:Move(key, token, safePos, 2)
			self:Grounded(key, token)
		end
	end

	-- On a new account (or while waiting outside/in safe zone to regen for push),
	-- equip Push Up for passive zero-damage Body Toughness gain unless training FS+BT
	-- or wearing an active BT Chain (BTWeight tool).
	local usingPushUp = false
	if not equipFist and not (self.flags.btWeights and self:HasOwnedTool("BTWeight")) then
		usingPushUp = self:EquipPushUpForBT()
	end

	if pushEval then
		local etaStr = ""
		if btState.regenPerSec and btState.regenPerSec > 0 and h.Health < pushEval.enterHP then
			local eta = (pushEval.enterHP - h.Health) / btState.regenPerSec
			if eta < 3600 then
				etaStr = (" (~%.0fs)"):format(eta)
			end
		end
		btState.statusLine = ("RECOVER %s (+%s)%s -> %s (+%s) | HP %s/%s%s"):format(
			tostring(safeLabel),
			formatShort(safeGive or 0),
			usingPushUp and " [Push Up]" or "",
			pushEval.zone.label,
			formatShort(pushEval.zone.give),
			formatShort(h.Health),
			formatShort(pushEval.enterHP),
			etaStr
		)
	elseif plan.nextLocked then
		local nl = plan.nextLocked
		btState.statusLine = ("SAFE %s (+%s)%s | next %s needs >=%s MaxHP (have %s)"):format(
			tostring(safeLabel),
			formatShort(safeGive or 0),
			usingPushUp and " [Push Up]" or "",
			nl.zone.label,
			formatShort(nl.retreatHP / BT_USABLE_HP_FRAC),
			formatShort(h.MaxHealth)
		)
	else
		btState.statusLine = ("MAX SAFE %s (+%s)%s"):format(
			tostring(safeLabel),
			formatShort(safeGive or 0),
			usingPushUp and " [Push Up]" or ""
		)
	end
end

-- =====================================================================
-- Monsters: live scan + tier mapping (models spawn in workspace.Monsters)
-- =====================================================================
local MOB_TIERS = {
	{ tier = 1, name = "Bully", area = "Diamond Motor" },
	{ tier = 2, name = "Gangster", area = "Construction Site" },
	{ tier = 3, name = "Crusher", area = "Campfire" },
	{ tier = 4, name = "Scarface", area = "Storm Island" },
	{ tier = 5, name = "The Bolt", area = "Old Runic" },
	{ tier = 6, name = "Primal", area = "Sky Hideout" },
	{ tier = 7, name = "Rogue", area = "Fire and Ice" },
	{ tier = 8, name = "Slayer", area = "Fire and Ice" },
	{ tier = 9, name = "Champion", area = "Volcano Cave" },
	{ tier = 10, name = "Overlord", area = "Volcano Cave" },
	{ tier = 101, name = "Krampus", area = "Christmas Boss" },
}
local MOB_BY_NAME = {}
local MOB_BY_TIER = {}
for _, mt in ipairs(MOB_TIERS) do
	MOB_BY_NAME[mt.name] = mt
	MOB_BY_TIER[mt.tier] = mt
end

local mobFpToTiers = nil

local function normAssetId(s)
	if type(s) ~= "string" or s == "" then return "" end
	return s:match("(%d+)%s*$") or s
end

local function mobAppearanceFingerprint(model)
	if not model then return nil end
	local shirt = model:FindFirstChildOfClass("Shirt")
	local pants = model:FindFirstChildOfClass("Pants")
	local head = model:FindFirstChild("Head")
	local torso = model:FindFirstChild("UpperTorso") or model:FindFirstChild("Torso")
	local acc = {}
	for _, c in ipairs(model:GetChildren()) do
		if c:IsA("Accessory") then acc[#acc + 1] = c.Name end
	end
	table.sort(acc)
	if not (shirt or pants or head or torso or #acc > 0) then return nil end
	return table.concat({
		normAssetId(shirt and shirt.ShirtTemplate),
		normAssetId(pants and pants.PantsTemplate),
		head and head:IsA("BasePart") and string.format("%.2f,%.2f,%.2f", head.Color.R, head.Color.G, head.Color.B) or "",
		torso and torso:IsA("BasePart") and string.format("%.2f,%.2f,%.2f", torso.Color.R, torso.Color.G, torso.Color.B) or "",
		table.concat(acc, ","),
	}, "|")
end

local function ensureMobFingerprints()
	if mobFpToTiers then return mobFpToTiers end
	local mm = RS:FindFirstChild("MonsterModels")
	if not mm then return nil end
	local map, found = {}, false
	for _, mt in ipairs(MOB_TIERS) do
		local tmplKey = (mt.tier == 101) and "Krampus" or tostring(mt.tier)
		local tmpl = mm:FindFirstChild(tmplKey)
		if tmpl then
			local fp = mobAppearanceFingerprint(tmpl)
			if fp then
				if not map[fp] then map[fp] = {} end
				map[fp][#map[fp] + 1] = mt.tier
				found = true
			end
		end
	end
	if found then mobFpToTiers = map end
	return mobFpToTiers
end

local function nearestTierFromPos(pos, candidates, maxDist)
	if not pos then return nil end
	local bestTier, bestDist = nil, maxDist or math.huge
	for _, tier in ipairs(candidates) do
		local zPos = App:MobGroupPosition(tier)
		if zPos then
			local d = (pos - zPos).Magnitude
			if d < bestDist then
				bestTier, bestDist = tier, d
			end
		end
	end
	return bestTier
end

-- Live-verified: workspace.Monsters model.Name ("1".."4") is the spawn-pad name,
-- NOT the mob tier! Classify by ReplicatedStorage.MonsterModels appearance
-- fingerprint (unique for tiers 1..8) and MonsterSpawns proximity for shared
-- templates (9 vs 10, 233 studs apart).
local function tierOfModel(model)
	if not model or not model.Parent then return nil end
	if MOB_BY_NAME[model.Name] then return MOB_BY_NAME[model.Name].tier end
	if model.Name:match("^Krampus") then return 101 end
	local map = ensureMobFingerprints()
	if map then
		local fp = mobAppearanceFingerprint(model)
		local matches = fp and map[fp]
		if matches then
			if #matches == 1 then return matches[1] end
			local part = model:FindFirstChild("HumanoidRootPart") or model.PrimaryPart
			local pos = part and part.Position or model:GetPivot().Position
			local chosen = nearestTierFromPos(pos, matches, math.huge)
			if chosen then return chosen end
		end
	end
	local part = model:FindFirstChild("HumanoidRootPart") or model.PrimaryPart
	local pos = part and part.Position or nil
	if pos then
		local allTiers = { 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 101 }
		return nearestTierFromPos(pos, allTiers, 260)
	end
	return nil
end

local function resolveMobTargetPart(model)
	if not model or not model.Parent then return nil end
	local hrp = model:FindFirstChild("HumanoidRootPart")
	if hrp and hrp:IsA("BasePart") then return hrp end
	local primary = model.PrimaryPart
	if primary and primary:IsA("BasePart") then return primary end
	for _, partName in ipairs({ "UpperTorso", "Torso", "Head" }) do
		local p = model:FindFirstChild(partName)
		if p and p:IsA("BasePart") then return p end
	end
	return model:FindFirstChildWhichIsA("BasePart", true)
end

local function validateLiveMob(mob, expectedTier)
	if not mob then return false end
	local model = mob.model
	if not (model and model.Parent and model:IsA("Model")) then return false end
	local folder = workspace:FindFirstChild("Monsters")
	if not (folder and model:IsDescendantOf(folder)) then return false end
	local tier = tierOfModel(model)
	if not tier or (mob.tier and tier ~= mob.tier) then return false end
	if expectedTier ~= nil and tier ~= expectedTier then return false end
	local hum = mob.humanoid
	if not (hum and hum.Parent and hum:IsDescendantOf(model) and hum.Health > 0) then
		hum = model:FindFirstChildOfClass("Humanoid")
		if not (hum and hum.Parent and hum.Health > 0) then return false end
		mob.humanoid = hum
	end
	local part = mob.part
	if not (part and part.Parent and part:IsA("BasePart") and part:IsDescendantOf(model)) then
		part = resolveMobTargetPart(model)
		if not part then return false end
		mob.part = part
	end
	local pos = part.Position
	mob.tier = tier
	mob.position = pos
	local _, _, myRoot = App:Character()
	if myRoot then
		mob.distance = (pos - myRoot.Position).Magnitude
	end
	return true, part, pos
end

local MOB_GROUP_POS = {
	[1] = Vector3.new(434, 246, 698),
	[2] = Vector3.new(-350, 248, -112),
	[3] = Vector3.new(-312, 247, -667),
	[4] = Vector3.new(-2250, 244, 654),
	[5] = Vector3.new(-2299, 244, 1472),
	[6] = Vector3.new(782, 2675, -2900),
	[7] = Vector3.new(980, 244, -2312),
	[8] = Vector3.new(852, 245, -2510),
	[9] = Vector3.new(-2242, 244, -1867),
	[10] = Vector3.new(-2009, 245, -1879),
	[101] = Vector3.new(79, 247, 1354),
}

local mobGroupCache = {}
function App:MobGroupPosition(tier)
	local cached = mobGroupCache[tier]
	if cached then return cached end
	local spawns = workspace:FindFirstChild("MonsterSpawns")
	local folder = spawns and spawns:FindFirstChild(tostring(tier))
	if folder then
		local center = folder:FindFirstChild("CenterPart")
		if center and center:IsA("BasePart") then
			mobGroupCache[tier] = center.Position
			return center.Position
		end
		local ok, cf = pcall(function() return folder:GetBoundingBox() end)
		if ok and cf then
			mobGroupCache[tier] = cf.Position
			return cf.Position
		end
		local part = folder:FindFirstChildWhichIsA("BasePart", true)
		if part then
			mobGroupCache[tier] = part.Position
			return part.Position
		end
	end
	return MOB_GROUP_POS[tier]
end

function App:NearestMobGroup()
	local _, _, root = self:Character()
	local origin = root and root.Position or Vector3.zero
	local bestTier, bestPos, bestDist = nil, nil, math.huge
	for _, mt in ipairs(MOB_TIERS) do
		local pos = self:MobGroupPosition(mt.tier)
		if pos then
			local d = (pos - origin).Magnitude
			if d < bestDist then
				bestTier, bestPos, bestDist = mt.tier, pos, d
			end
		end
	end
	return bestTier, bestPos, bestDist
end

-- Event-driven live mob registry (minimizes GetChildren overhead during farm).
local liveMobs = {}
local mobCache, mobCacheStamp = {}, 0
local monstersHooked = nil

local function invalidateMob(model)
	if model and liveMobs[model] then
		liveMobs[model] = nil
	end
	mobCacheStamp = 0
end

local function registerMobModel(model)
	if not model or not model:IsA("Model") then return end
	local hum = model:FindFirstChildOfClass("Humanoid")
	local part = resolveMobTargetPart(model)
	local tier = (hum and part) and tierOfModel(model) or nil
	if hum and hum.Health > 0 and part and tier then
		liveMobs[model] = { model = model, tier = tier, humanoid = hum, root = part }
		mobCacheStamp = 0
	else
		task.spawn(function()
			if not (App.alive and model.Parent) then return end
			local h2 = model:FindFirstChildOfClass("Humanoid") or model:WaitForChild("Humanoid", 5)
			if not (App.alive and model.Parent and h2 and h2.Health > 0) then return end
			local p2 = resolveMobTargetPart(model) or model:WaitForChild("HumanoidRootPart", 5)
			if not (App.alive and model.Parent and h2.Parent and h2.Health > 0) then return end
			if not (p2 and p2:IsA("BasePart")) then p2 = resolveMobTargetPart(model) end
			if not p2 then return end
			-- Wait briefly if Shirt/Pants/Accessory replicate right after HRP.
			local t2 = tierOfModel(model)
			if not t2 then
				task.wait(0.2)
				if not (App.alive and model.Parent and h2.Parent and h2.Health > 0) then return end
				t2 = tierOfModel(model)
			end
			if not t2 then return end
			liveMobs[model] = { model = model, tier = t2, humanoid = h2, root = p2 }
			mobCacheStamp = 0
		end)
	end
end

local function ensureMonstersHooked()
	local folder = workspace:FindFirstChild("Monsters")
	if not folder or monstersHooked == folder then return folder end
	monstersHooked = folder
	liveMobs = {}
	for _, model in ipairs(folder:GetChildren()) do
		registerMobModel(model)
	end
	App:Connect(folder.ChildAdded, registerMobModel)
	App:Connect(folder.ChildRemoved, invalidateMob)
	return folder
end

function App:ScanMobs(force)
	local now = os.clock()
	if not force and now - mobCacheStamp < 0.25 then return mobCache end
	local folder = ensureMonstersHooked()
	if not folder then
		mobCache = {}
		mobCacheStamp = now
		return mobCache
	end
	local _, _, root = self:Character()
	local origin = root and root.Position
	local list = {}
	for model, info in pairs(liveMobs) do
		local entry = {
			model = model, tier = info.tier,
			humanoid = info.humanoid, part = info.root,
			distance = math.huge,
		}
		local okMob, part, pos = validateLiveMob(entry, nil)
		if okMob then
			info.root = part
			entry.distance = origin and (pos - origin).Magnitude or math.huge
			list[#list + 1] = entry
		else
			liveMobs[model] = nil
		end
	end
	table.sort(list, function(a2, b2) return a2.distance < b2.distance end)
	mobCache = list
	mobCacheStamp = now
	return list
end

-- Finds one valid living mob matching targetTier (unlimited range).
function App:FindLiveMob(targetTier, origin, force)
	if not targetTier then return nil end
	local best, bestDist = nil, math.huge
	for _, mob in ipairs(self:ScanMobs(force)) do
		if mob.tier == targetTier then
			local okMob, _, pos = validateLiveMob(mob, targetTier)
			if okMob then
				local d = origin and (pos - origin).Magnitude or mob.distance
				if d < bestDist then
					best, bestDist = mob, d
				end
			end
		end
	end
	return best
end

-- Finds the single nearest valid living mob of any tier (unlimited range).
function App:NearestLiveMob(origin, force)
	local best, bestDist = nil, math.huge
	for _, mob in ipairs(self:ScanMobs(force)) do
		local okMob, _, pos = validateLiveMob(mob, nil)
		if okMob then
			local d = origin and (pos - origin).Magnitude or mob.distance
			if d < bestDist then
				best, bestDist = mob, d
			end
		end
	end
	return best
end

App.mobBackoff = {}
App.currentMobTier = nil
App.selectedMobTier = MOB_TIERS[1].tier
App.selectedMobName = MOB_TIERS[1].name

-- =====================================================================
-- Skills: catalog, cooldown stamps, cast builders
-- =====================================================================
-- Damage-dealing attack skills only (buffs/auras/movement excluded).
local SKILL_LIST = {
	{ key = "Punch", label = "👊 Punch", gate = 0, cd = 0.5 },
	{ key = "BulletPunch", label = "👊 Bullet Punch", gate = 11, cd = 0.5 },
	{ key = "SpherePunch", label = "🌀 Sphere Punch", gate = 5, cd = 1.0 },
	{ key = "SoulAttack", label = "👻 Soul Attack (NPC)", gate = 12, cd = 1.0 },
	{ key = "SlamHammer", label = "🔨 Hammer Strike", gate = 25, cd = 1.0 },
	{ key = "SwordRain", label = "⚔️ Sword Array", gate = 26, cd = 1.0 },
	{ key = "QuickSlash", label = "⚡ Flash Slash", gate = 40, cd = 1.0 },
	{ key = "PoisonBubble", label = "☠️ Poison Bubble", gate = 40, cd = 1.0 },
	{ key = "DragonBreath", label = "🔥 Fire Breath", gate = 40, cd = 1.0 },
	{ key = "FrostWraithSkill", label = "❄️ Frost Reap (Special)", special = true, aim = "part", cd = 1.0 },
	{ key = "InfernalChainSkill", label = "🔥 Infernal Chain (Special)", special = true, aim = "part", cd = 1.0 },
	{ key = "MysteryGiftSkill", label = "🎁 Mystery Gift (Special)", special = true, aim = "part", cd = 6.0 },
	{ key = "GingerbreadSkill", label = "🍪 Gingerbread (Special)", special = true, aim = "none", cd = 4.0 },
	{ key = "NutcrackerSkill", label = "🥜 Nutcracker (Special)", special = true, aim = "pos", cd = 4.0 },
}

App.castSide = false
App.soulAttackTarget = nil
App.soulAttackPart = nil
App.soulAttackStartedAt = 0

local function hasSoulAttackBeam()
	local c = player.Character
	if not c then return false end
	for _, child in ipairs(c:GetChildren()) do
		if child:IsA("Beam") and string.sub(child.Name, 1, 14) == "SoulAttackBeam" then
			return true
		end
	end
	return false
end

function App:EndSoulAttack()
	if not self.soulAttackTarget and not hasSoulAttackBeam() then return end
	self.soulAttackTarget = nil
	self.soulAttackPart = nil
	self.soulAttackStartedAt = 0
	LastFire.Skill_SoulAttack_End = os.clock()
	pcall(function()
		Remote:FireServer({ "Skill_SoulAttack_End" })
	end)
end

-- Faces the player horizontally toward targetPos without moving position.
function App:AimAtTarget(targetPos)
	local _, h, r = self:Character()
	if not (h and r and targetPos) then return false end
	local flat = Vector3.new(targetPos.X - r.Position.X, 0, targetPos.Z - r.Position.Z)
	if flat.Magnitude < 0.05 then return false end
	pcall(function()
		r.CFrame = CFrame.new(r.Position, Vector3.new(targetPos.X, r.Position.Y, targetPos.Z))
	end)
	return true
end

function App:IsSkillUnlocked(skill)
	if skill.special then
		local okSpecial, specialOwned = pcall(function()
			local spFolder = RS:FindFirstChild("Modules") and RS.Modules:FindFirstChild("SpecialSkill")
			local ssc = spFolder and spFolder:FindFirstChild("SpecialSkillClient")
			if not ssc then
				local ps = player:FindFirstChild("PlayerScripts")
				ssc = ps and ps:FindFirstChild("SpecialSkillClient", true)
			end
			if not ssc then return nil end
			local mod = require(ssc)
			if type(mod) == "table" and type(mod.IsOwned) == "function" then
				return mod.IsOwned(skill.key) == true
			end
			return nil
		end)
		if okSpecial and type(specialOwned) == "boolean" then
			return specialOwned
		end
		return type(Plr.inventoryFlags) == "table" and Plr.inventoryFlags[skill.key] == true
	end
	local gate = skill.gate or 0
	if StorageOK and type(Storage.Unlocked_INFO) == "table" then
		local entry = Storage.Unlocked_INFO[skill.key]
		if type(entry) == "table" and tonumber(entry.QuestNo) then
			gate = tonumber(entry.QuestNo)
		end
	end
	if self:MainQuestNo() < gate then return false end
	if skill.key == "SpherePunch" and self:GetStat("FistStrength") < 1000 then return false end
	if skill.key == "BulletPunch" and self:GetStat("FistStrength") < 100000 then return false end
	return true
end

function App:HasSelectedUnlockedSpell()
	local selected = App.castSet or {}
	for _, skill in ipairs(SKILL_LIST) do
		if self:IsSkillUnlocked(skill) and selected[skill.label] then
			return true
		end
	end
	return false
end

function App:CastSkill(key, token, skill, target, expectedTier)
	if not self:Valid(key, token) then return false end
	if Plr.inSafeZone then return false end
	local okTarget, targetPart, targetPos = validateLiveMob(target, expectedTier)
	if not okTarget then return false end
	self:AimAtTarget(targetPos)
	local okFire = false
	if skill.special then
		local c = self:Character()
		if not c or c:FindFirstChildOfClass("ForceField") then return false end
		local now = os.clock()
		local cdUntil = Plr.specialSkillCdUntil[skill.key] or 0
		if now < cdUntil then return false end
		local arg = nil
		if skill.aim == "part" then
			arg = targetPart
		elseif skill.aim == "pos" then
			arg = targetPos
		end
		okFire = self:GuardedFire(key, token, "Skill_Special", skill.key, arg)
		if okFire then
			Plr.specialSkillCdUntil[skill.key] = now + math.max(skill.cd or 1.0, 0.35)
		end
	elseif skill.key == "Punch" then
		App.castSide = not App.castSide
		okFire = self:GuardedFire(key, token, "Skill_Punch", App.castSide and "Right" or "Left")
	elseif skill.key == "BulletPunch" then
		App.castSide = not App.castSide
		okFire = self:GuardedFire(key, token, "Skill_BulletPunch", App.castSide and "Right" or "Left", targetPos)
	elseif skill.key == "SpherePunch" then
		okFire = self:GuardedFire(key, token, "Skill_SpherePunch", targetPos)
	elseif skill.key == "SoulAttack" then
		local c = self:Character()
		if not c or c:FindFirstChildOfClass("ForceField") then return false end
		local pp = self:GetStat("PsychicPower")
		if pp > 0 then
			local maxRange = math.min(pp / 10000, 500)
			local dist = player:DistanceFromCharacter(targetPos)
			if (maxRange < 500 and dist >= maxRange) or dist > 500 then
				if self.soulAttackTarget then self:EndSoulAttack() end
				self:Note(key, ("Soul Attack out of range (%.0f/%.0f studs)"):format(dist, maxRange))
				return false
			end
		end
		-- Channeled skill (PlayerScripts_LocalScript:1854-1948):
		-- fire ONCE with mouse.Target (BasePart, NOT Model); hold while beam lives.
		if App.soulAttackTarget == target.model then
			if hasSoulAttackBeam() then
				return true
			end
			if os.clock() - (App.soulAttackStartedAt or 0) < 1.5 then
				return false
			end
		elseif App.soulAttackTarget then
			self:EndSoulAttack()
		end
		okFire = self:GuardedFire(key, token, "Skill_SoulAttack_NPC", targetPart)
		if okFire then
			App.soulAttackTarget = target.model
			App.soulAttackPart = targetPart
			App.soulAttackStartedAt = os.clock()
		end
	else
		-- Targeted AoE skills (PlayerScripts_LocalScript:2139-2228):
		-- Use_Skill_Request sends mouse.Target (BasePart inside workspace.Monsters).
		okFire = self:GuardedFire(key, token, "Skill_" .. skill.key, targetPart)
	end
	if okFire then
		self.stats.casts = (self.stats.casts or 0) + 1
	end
	return okFire
end

-- No-skill-cooldown: pin the game's own debounce table (unique shape: exactly
-- the well-known stamp keys). Fully reversible — loop simply stops maintaining.
local CD_KEYS = { "fly", "bulletPunch", "teleport", "punch", "invisible",
	"spherePunch", "soulAttack", "killingIntent", "concealAura", "soulReap", "hellfire" }

local function locateDebounceTable()
	local found = nil
	pcall(function()
		for _, candidate in ipairs(getgc(true)) do
			if type(candidate) == "table" and not found then
				local matchCount, total = 0, 0
				local numeric = true
				for k, v in pairs(candidate) do
					total += 1
					if type(v) ~= "number" then numeric = false end
					if type(k) == "string" then
						for _, want in ipairs(CD_KEYS) do
							if k == want then matchCount += 1 break end
						end
					end
					if total > 24 then numeric = false break end
				end
				if numeric and matchCount >= 9 and total <= 24 then
					found = candidate
				end
			end
		end
	end)
	return found
end

local debounceTable = nil
local debounceCheckedAt = 0

-- =====================================================================
-- Index sets (claim rewards when all set pieces are owned)
-- =====================================================================
local setInfoCache = nil
local function getSetInfo()
	if setInfoCache ~= nil then return setInfoCache end
	setInfoCache = false
	if StorageOK and type(Storage.Set_INFO) == "table" then
		setInfoCache = Storage.Set_INFO
	end
	return setInfoCache or nil
end

function App:ClaimableSets()
	local sets = getSetInfo()
	if not sets then return {} end
	local claimable = {}
	for setId, info in pairs(sets) do
		local already = Plr.unlocks
			and Plr.unlocks.SetItemLog
			and Plr.unlocks.SetItemLog[tostring(setId) or setId]
		if not already and type(info.SetItems) == "table" then
			local complete = true
			for _, itemKey in ipairs(info.SetItems) do
				if not Plr.items[itemKey] then complete = false break end
			end
			if complete then claimable[#claimable + 1] = setId end
		end
	end
	return claimable
end

-- =====================================================================
-- Daily / weekly quest state (shared stat abbreviation table)
-- =====================================================================
local STAT_OF_ABBR = { FS = "FistStrength", BT = "BodyToughness", PP = "PsychicPower",
	MS = "MovementSpeed", JF = "JumpForce" }
local questAttempts = {}

-- =====================================================================
-- Worker scheduler (one loop per feature, paused after 3 errors)
-- =====================================================================
local MOVEMENT_JOBS = { monster = true, quests = true, sideQuests = true, train = true }

function App:IsCombatOrQuestActive()
	return self.flags.monster == true
		or self.flags.quests == true
		or self.flags.sideQuests == true
		or self.currentMobTier ~= nil
end

function App:Job(key, interval, fn)
	self.jobs[key] = { interval = interval, fn = fn, errors = 0, nextRun = 0 }
	self.flags[key] = false
	self.generations[key] = 0
	task.spawn(function()
		local job = self.jobs[key]
		while self.alive do
			local needsLease = MOVEMENT_JOBS[key]
				and not (key == "train" and (self:IsCombatOrQuestActive() or not self:NeedsZoneOrToolTraining()))
			if self.ready and self.flags[key] and os.clock() >= job.nextRun
				and (not needsLease or not self.movementJob) then
				local token = self.generations[key]
				local lease = { key = key, token = token }
				if needsLease then self.movementJob = lease end
				local ok, err = pcall(job.fn, self, key, token)
				if self.movementJob == lease then self.movementJob = nil end
				job.nextRun = os.clock() + job.interval
				if self:Valid(key, token) then
					if not ok then
						job.errors += 1
						self:Note(key, tostring(err))
						if job.errors >= 3 then
							job.errors = 0
							job.nextRun = os.clock() + 30
							self:Note(key, "Auto-recovery: cooling down 30 s (" .. tostring(err) .. ")")
						end
					else
						job.errors = 0
					end
				end
			end
			task.wait(0.1)
		end
	end)
end

function App:StopRuntime()
	for key in pairs(self.jobs) do
		self.flags[key] = false
		self.generations[key] += 1
	end
	for key in pairs(self.controls) do
		self.flags[key] = false
		if self.generations[key] ~= nil then
			self.generations[key] += 1
		end
	end
	self:EndSoulAttack()
	if self.questAutoFlight then
		self:StopGameFlight()
	end
	self.zoneSlotStat = nil
	self:EmergencyEscapePushZone()
	self:ResetBTTransientState()
	self:ReleaseMobFarmAnchor()
	self.mobFarmBasePos = nil
	self.mobFarmAnchor = nil
	self.mobFarmTarget = nil
	self.mobFarmPendingResume = false
	self.mobFarmRespawnWaitUntil = 0
	self:UnequipWeight()
	self:UnequipBTWeight()
	self:UnequipFSWeight()
	self:CancelMove()
	self:RestoreCharacter()
	if debounceTable then
		-- restore freshness so the next manual casts behave normally
		for k in pairs(debounceTable) do debounceTable[k] = os.time() end
	end
end

function App:StopAll()
	local prevLoading = self.loadingUI
	self.loadingUI = true
	for key, ctrl in pairs(self.controls) do
		self.pendingFlags[key] = false
		pcall(function() ctrl:Set(false) end)
	end
	self.loadingUI = prevLoading
	self:StopRuntime()
	self:SaveState(true)
	self:Note("app", "All automation stopped")
end

function App:Unload()
	if not self.alive then return end
	-- Save exact active configuration BEFORE tearing down runtime flags/UI.
	self:SaveState(true)
	self.unloading = true
	self.alive = false
	self.ready = false
	-- Do NOT call ctrl:Set(false) on unload so saved toggle states stay intact.
	self:StopRuntime()
	for _, connection in ipairs(self.connections) do
		pcall(function() connection:Disconnect() end)
	end
	self:HideAutoExecWarning()
	self:RestoreCharacter()
	if App._window then pcall(function() App._window:Kill() end) end
	env.SuperPowerTrainingSimulator = nil
end

-- =====================================================================
-- Anti-Spamkill Ban Protection (death tracker + server hop + AutoExec modal)
-- =====================================================================
local SPAMKILL_MAX_DEATHS = 1 -- hop when deaths in window exceed this (> 1 => 2nd death)
local SPAMKILL_WINDOW_SEC = 600 -- 10 minutes

function App:IsAnyAutofarmActive()
	return self.flags.train == true
		or self.flags.monster == true
		or self.flags.quests == true
		or self.flags.sideQuests == true
		or self.flags.weights == true
		or self.flags.btWeights == true
		or self.flags.fsWeights == true
end

function App:HideAutoExecWarning()
	local gui = self._warningGui
	self._warningGui = nil
	if gui then
		pcall(function() gui:Destroy() end)
	end
end

local function resolveOverlayParent()
	if type(gethui) == "function" then
		local ok, gui = pcall(gethui)
		if ok and typeof(gui) == "Instance" then return gui end
	end
	local okCore, core = pcall(function() return game:GetService("CoreGui") end)
	if okCore and typeof(core) == "Instance" then return core end
	return player and player:FindFirstChildOfClass("PlayerGui") or nil
end

local function httpGetBody(url)
	local okGet, body = pcall(function()
		return game:HttpGet(url, true)
	end)
	if okGet and type(body) == "string" and body ~= "" then
		return body
	end
	local req = (type(request) == "function" and request)
		or (type(http_request) == "function" and http_request)
		or (type(syn) == "table" and type(syn.request) == "function" and syn.request)
		or (type(http) == "table" and type(http.request) == "function" and http.request)
		or nil
	if req then
		local okReq, res = pcall(req, { Url = url, Method = "GET" })
		if okReq and type(res) == "table" and type(res.Body) == "string" and res.Body ~= "" then
			return res.Body
		end
	end
	return nil
end

function App:ShowAutoExecWarning()
	self:HideAutoExecWarning()
	pcall(function()
		if self._window then
			self._window:Notify("ANTI-SPAMKILL ON — Put this script in your executor's AUTOEXEC folder!", 6)
		end
	end)
	local parent = resolveOverlayParent()
	if not parent then return end

	local okGui, screenGui = pcall(function()
		local gui = Instance.new("ScreenGui")
		gui.Name = "SPTS_AntiSpamkill_AutoExecWarning"
		gui.DisplayOrder = 999999
		gui.ResetOnSpawn = false
		gui.IgnoreGuiInset = true
		gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling

		local backdrop = Instance.new("Frame")
		backdrop.Name = "Backdrop"
		backdrop.Size = UDim2.fromScale(1, 1)
		backdrop.BackgroundColor3 = Color3.fromRGB(8, 10, 14)
		backdrop.BackgroundTransparency = 0.35
		backdrop.BorderSizePixel = 0
		backdrop.Active = true
		backdrop.Parent = gui

		local card = Instance.new("Frame")
		card.Name = "WarningCard"
		card.AnchorPoint = Vector2.new(0.5, 0.5)
		card.Position = UDim2.fromScale(0.5, 0.5)
		card.Size = UDim2.fromOffset(490, 300)
		card.BackgroundColor3 = Color3.fromRGB(22, 25, 34)
		card.BorderSizePixel = 0
		card.Parent = backdrop

		local cardCorner = Instance.new("UICorner")
		cardCorner.CornerRadius = UDim.new(0, 12)
		cardCorner.Parent = card

		local cardStroke = Instance.new("UIStroke")
		cardStroke.Thickness = 3
		cardStroke.Color = Color3.fromRGB(255, 165, 35)
		cardStroke.Parent = card

		local header = Instance.new("Frame")
		header.Name = "Header"
		header.Size = UDim2.new(1, 0, 0, 52)
		header.BackgroundColor3 = Color3.fromRGB(215, 92, 20)
		header.BorderSizePixel = 0
		header.Parent = card

		local headerCorner = Instance.new("UICorner")
		headerCorner.CornerRadius = UDim.new(0, 12)
		headerCorner.Parent = header

		local headerMask = Instance.new("Frame")
		headerMask.Position = UDim2.new(0, 0, 1, -12)
		headerMask.Size = UDim2.new(1, 0, 0, 12)
		headerMask.BackgroundColor3 = Color3.fromRGB(215, 92, 20)
		headerMask.BorderSizePixel = 0
		headerMask.Parent = header

		local title = Instance.new("TextLabel")
		title.Size = UDim2.new(1, -24, 1, 0)
		title.Position = UDim2.fromOffset(12, 0)
		title.BackgroundTransparency = 1
		title.Font = Enum.Font.GothamBold
		title.TextSize = 18
		title.TextColor3 = Color3.fromRGB(255, 255, 255)
		title.Text = "⚠️  PUT THIS SCRIPT IN EXECUTOR AUTOEXEC!"
		title.Parent = header

		local body = Instance.new("TextLabel")
		body.Position = UDim2.new(0, 20, 0, 66)
		body.Size = UDim2.new(1, -40, 0, 148)
		body.BackgroundTransparency = 1
		body.Font = Enum.Font.GothamMedium
		body.TextSize = 14
		body.TextWrapped = true
		body.TextXAlignment = Enum.TextXAlignment.Left
		body.TextYAlignment = Enum.TextYAlignment.Top
		body.TextColor3 = Color3.fromRGB(235, 240, 248)
		body.Text = "Anti-Spamkill Ban Protection is now ACTIVE.\n\n"
			.. "• Trigger: Dying more than 2 times within 5 minutes while any Auto Farm or Auto Quest is ON.\n"
			.. "• Action: Automatically hops to another server to escape spamkillers.\n\n"
			.. "IMPORTANT: Put this script in your executor's autoexec folder! "
			.. "After hopping, autoexec must reload the script so Protection, Auto Farm, and Auto Quests turn back ON automatically."
		body.Parent = card

		local subNote = Instance.new("TextLabel")
		subNote.Position = UDim2.new(0, 20, 1, -82)
		subNote.Size = UDim2.new(1, -40, 0, 20)
		subNote.BackgroundTransparency = 1
		subNote.Font = Enum.Font.Gotham
		subNote.TextSize = 12
		subNote.TextXAlignment = Enum.TextXAlignment.Left
		subNote.TextColor3 = Color3.fromRGB(160, 175, 195)
		subNote.Text = "Your toggles & settings are already saved per account."
		subNote.Parent = card

		local okBtn = Instance.new("TextButton")
		okBtn.Name = "ConfirmButton"
		okBtn.Position = UDim2.new(0, 20, 1, -54)
		okBtn.Size = UDim2.new(1, -40, 0, 40)
		okBtn.BackgroundColor3 = Color3.fromRGB(40, 165, 86)
		okBtn.BorderSizePixel = 0
		okBtn.AutoButtonColor = true
		okBtn.Font = Enum.Font.GothamBold
		okBtn.TextSize = 15
		okBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
		okBtn.Text = "✅ Got it — I'll put it in AutoExec"
		okBtn.Parent = card

		local btnCorner = Instance.new("UICorner")
		btnCorner.CornerRadius = UDim.new(0, 8)
		btnCorner.Parent = okBtn

		okBtn.Activated:Connect(function()
			App:HideAutoExecWarning()
		end)

		gui.Parent = parent
		return gui
	end)

	if okGui and screenGui then
		self._warningGui = screenGui
	end
end

function App:TriggerAntiSpamkillHop(deathCount)
	if not self.alive or self._serverHopping then return end
	if os.clock() - (self._lastHopAttemptAt or 0) < 20 then return end
	self._serverHopping = true
	self._lastHopAttemptAt = os.clock()

	self:Note("antiSpamkill", ("%d deaths in 5m — saving & server hopping..."):format(deathCount or 3))
	pcall(function()
		if self._window then
			self._window:Notify("Spamkill detected (3+ deaths in 5m)! Server hopping...", 5)
		end
	end)

	-- Persist all toggles (including antiSpamkill & autofarm) before leaving.
	self:SaveState(true)
	pcall(function()
		if self._window then self._window:SaveConfig() end
	end)

	self:CancelMove()
	self:ReleaseMobFarmAnchor()
	self:EndSoulAttack()

	task.spawn(function()
		local failedJobIds = {}
		local currentAttemptId = nil
		local attemptFailed = false
		local teleportInProgress = false
		local failConn = nil
		local tpStateConn = nil

		pcall(function()
			failConn = TeleportService.TeleportInitFailed:Connect(function(failedPlayer)
				if failedPlayer == player then
					if currentAttemptId then
						failedJobIds[currentAttemptId] = true
					end
					attemptFailed = true
					teleportInProgress = false
				end
			end)
		end)
		pcall(function()
			tpStateConn = player.OnTeleport:Connect(function(state)
				if state == Enum.TeleportState.Started or state == Enum.TeleportState.InProgress then
					teleportInProgress = true
				elseif state == Enum.TeleportState.Failed then
					if currentAttemptId then
						failedJobIds[currentAttemptId] = true
					end
					attemptFailed = true
					teleportInProgress = false
				end
			end)
		end)

		local candidates = {}
		local cursor = nil
		for _ = 1, 3 do
			local url = ("https://games.roblox.com/v1/games/%d/servers/Public?sortOrder=Asc&excludeFullGames=true&limit=100%s"):format(
				game.PlaceId,
				cursor and ("&cursor=" .. HttpService:UrlEncode(cursor)) or ""
			)
			local raw = httpGetBody(url)
			if not raw then break end
			local okDecode, decoded = pcall(function() return HttpService:JSONDecode(raw) end)
			if not okDecode or type(decoded) ~= "table" or type(decoded.data) ~= "table" then break end
			for _, srv in ipairs(decoded.data) do
				if type(srv) == "table" and type(srv.id) == "string" and srv.id ~= "" and srv.id ~= game.JobId then
					local playing = tonumber(srv.playing) or 0
					local maxPlayers = tonumber(srv.maxPlayers) or 0
					if playing < maxPlayers and not failedJobIds[srv.id] then
						candidates[#candidates + 1] = srv.id
					end
				end
			end
			if #candidates >= 20 or type(decoded.nextPageCursor) ~= "string" or decoded.nextPageCursor == "" then
				break
			end
			cursor = decoded.nextPageCursor
		end

		local teleportDispatched = false
		local maxTries = math.min(6, #candidates)
		for _ = 1, maxTries do
			if not self.alive or not self._serverHopping then break end
			local pool = {}
			local limit = math.min(#candidates, 20)
			for i = 1, limit do
				local id = candidates[i]
				if not failedJobIds[id] then
					pool[#pool + 1] = id
				end
			end
			if #pool == 0 then
				for _, id in ipairs(candidates) do
					if not failedJobIds[id] then
						pool[#pool + 1] = id
					end
				end
			end
			if #pool == 0 then break end

			local targetId = pool[math.random(1, #pool)]
			currentAttemptId = targetId
			attemptFailed = false
			teleportInProgress = false
			self:Note("antiSpamkill", "hopping to server " .. targetId:sub(1, 8) .. "...")
			local okTp = pcall(function()
				TeleportService:TeleportToPlaceInstance(game.PlaceId, targetId, player)
			end)
			if not okTp then
				failedJobIds[targetId] = true
			else
				local deadline = os.clock() + 12
				while self.alive and self._serverHopping and not attemptFailed and os.clock() < deadline do
					task.wait(0.2)
				end
				if not attemptFailed and self.alive then
					teleportDispatched = true
					break
				end
				failedJobIds[targetId] = true
			end
		end

		if self.alive and self._serverHopping and not teleportDispatched then
			currentAttemptId = nil
			attemptFailed = false
			teleportInProgress = false
			self:Note("antiSpamkill", "fallback random server hop...")
			local okFallback = pcall(function()
				TeleportService:Teleport(game.PlaceId, player)
			end)
			if okFallback then
				local deadline = os.clock() + 12
				while self.alive and self._serverHopping and not attemptFailed and os.clock() < deadline do
					task.wait(0.2)
				end
				if not attemptFailed and self.alive then
					teleportDispatched = true
				end
			end
		end

		if teleportDispatched and not attemptFailed and self.alive then
			local settleDeadline = os.clock() + (teleportInProgress and 30 or 10)
			while self.alive and self._serverHopping and not attemptFailed and os.clock() < settleDeadline do
				task.wait(0.5)
			end
		end

		if failConn then pcall(function() failConn:Disconnect() end) end
		if tpStateConn then pcall(function() tpStateConn:Disconnect() end) end
		if self.alive then
			self._serverHopping = false
			if attemptFailed or not teleportDispatched then
				self:Note("antiSpamkill", "hop failed — will retry on next death")
				pcall(function()
					if self._window then
						self._window:Notify("Server hop failed/blocked; will retry on next death", 4)
					end
				end)
			else
				self:Note("antiSpamkill", "hop timed out — will retry on next death")
			end
		end
	end)
end

function App:RecordAntiSpamkillDeath(character)
	if not (self.alive and self.ready and self.flags.antiSpamkill == true) then return end
	if character and self._lastDeathCharacter == character then return end
	if not self:IsAnyAutofarmActive() then
		self:Note("antiSpamkill", "armed (autofarm OFF — death ignored)")
		return
	end
	self._lastDeathCharacter = character

	local now = os.clock()
	local recent = {}
	for _, ts in ipairs(self.spamkillDeaths or {}) do
		if now - ts <= SPAMKILL_WINDOW_SEC then
			recent[#recent + 1] = ts
		end
	end
	recent[#recent + 1] = now
	self.spamkillDeaths = recent

	local count = #recent
	self:Note("antiSpamkill", ("%d/%d deaths in 5m (autofarm ON)"):format(count, SPAMKILL_MAX_DEATHS + 1))
	if count > SPAMKILL_MAX_DEATHS then
		self:TriggerAntiSpamkillHop(count)
	else
		pcall(function()
			if self._window then
				self._window:Notify(("Anti-Spamkill: death %d/%d in 5m (hop on 3rd)"):format(count, SPAMKILL_MAX_DEATHS + 1), 3.5)
			end
		end)
	end
end

-- =====================================================================
-- Feature: auto upgrade stat multipliers (Token currency)
-- Contract (verified from PlayerScripts.LocalScript:7071, 7115-7245):
--   RemoteEvent:FireServer({"StatMultiplier", "FS"|"BT"|"MS"|"JF"|"PP"})
--   Prices/multipliers arrive in SetUpGuiInfo and MultiUpgraded_Handler.
-- =====================================================================
App.upgradeSet = {}

function App:UpgradeStep(key, token)
	local selected = App.upgradeSet or {}
	if not next(selected) then
		self:Note(key, "tick stats to auto-upgrade in checklist")
		self:Pause(key, token, 0.8)
		return
	end
	local bal = Plr.token
	if type(bal) ~= "number" then
		self:Note(key, "waiting for Token balance mirror...")
		self:Pause(key, token, 1.0)
		return
	end
	local upgraded = false
	for _, abbr in ipairs(MULT_KEYS) do
		if selected[abbr] then
			local price = Plr.multPrice[abbr]
			local nextMulti = Plr.multNext[abbr]
			if type(price) == "number" and price > 0 and bal >= price then
				if self:GuardedFire(key, token, "StatMultiplier", abbr) then
					self:Note(key, ("upgrading %s -> x%s (%s tokens)"):format(
						abbr, tostring(nextMulti or "?"), formatShort(price)))
					self:Confirmed("upgrade", abbr .. " multiplier requested")
					upgraded = true
					if not self:Pause(key, token, 1.2) then return end
					bal = Plr.token or bal
				end
			end
		end
	end
	if not upgraded then
		local waiting = {}
		for _, abbr in ipairs(MULT_KEYS) do
			if selected[abbr] then
				local price = Plr.multPrice[abbr]
				waiting[#waiting + 1] = abbr .. ":" .. (type(price) == "number" and formatShort(price) or "?")
			end
		end
		self:Note(key, ("tokens %s | next %s"):format(formatShort(bal), table.concat(waiting, " ")))
	end
	self:Pause(key, token, 0.8)
end

App:Job("upgrade", 0.5, function(self, key, token) self:UpgradeStep(key, token) end)

-- =====================================================================
-- Helper: normalize Speed & Agility so they ALWAYS train together
-- =====================================================================
local SPEED_AGILITY_LABEL = "Speed & Agility (MS+JF)"

function App:IsTrainingSpeedAgility()
	local set = App.trainingSet or {}
	return set[SPEED_AGILITY_LABEL] == true or set.MovementSpeed == true or set.JumpForce == true
end

function App:EffectiveTrainingFlags()
	local set = App.trainingSet or {}
	local sa = self:IsTrainingSpeedAgility()
	return {
		FistStrength = set.FistStrength == true,
		BodyToughness = set.BodyToughness == true,
		PsychicPower = set.PsychicPower == true,
		MovementSpeed = sa,
		JumpForce = sa,
	}
end

function App:NeedsZoneOrToolTraining()
	local eff = self:EffectiveTrainingFlags()
	return eff.FistStrength == true or eff.BodyToughness == true or eff.PsychicPower == true
end

-- =====================================================================
-- Feature: stat training (shared by TrainStep and Auto Quest)
-- Mechanism map (live-verified 2026-12-07):
--   FS  = the "Fist Training" TOOL held (and pulsed with Activate).
--   BT  = server-side occupancy tick inside a BodyToughness zone part.
--   PP  = the Meditate tool held (amplified inside PP zone parts).
--   MS  = Add_MS_Request (NO player movement — fired in place).
--   JF  = Add_JF_Request (NO player movement — fired in place).
-- Speed & Agility (MS+JF) ALWAYS train together independently in the
-- background without moving the player or touching equipped tools.
-- =====================================================================
local lastMs, lastJf = 0, 0

function App:SpeedAgilityStep(token)
	if not self:Valid("train", token) then return false end
	if not self:IsTrainingSpeedAgility() then return false end
	local _, h, r = self:Character()
	if not (h and r) then
		if self:IsCombatOrQuestActive() then
			self:Note("train", "MS+JF bg | waiting for character")
		end
		return false
	end

	-- Speed & Agility uses only in-place Add_MS_Request / Add_JF_Request.
	-- It never claims movementJob, moves the character, or touches any tool.
	local now = os.clock()
	local fired = {}
	if now - lastMs >= self.config.strideInterval then
		if self:GuardedFire("train", token, "Add_MS_Request") then
			lastMs = now
			fired[#fired + 1] = "MS"
		end
	end
	if now - lastJf >= self.config.hopInterval then
		if self:GuardedFire("train", token, "Add_JF_Request") then
			lastJf = now
			fired[#fired + 1] = "JF"
		end
	end

	if self:IsCombatOrQuestActive() and (#fired > 0 or now - (self.lastSaNoteAt or 0) >= 1.0) then
		self.lastSaNoteAt = now
		self:Note("train", ("MS+JF bg | MQ %s | %s | MS %s JF %s"):format(
			tostring(App:MainQuestNo()),
			#fired > 0 and (table.concat(fired, "+") .. " req") or "cadence wait",
			formatShort(self:GetStat("MovementSpeed")),
			formatShort(self:GetStat("JumpForce"))))
	end
	return #fired > 0
end

task.spawn(function()
	while App.alive do
		if App.ready and App.flags.train and App:IsTrainingSpeedAgility() then
			local ok, err = pcall(App.SpeedAgilityStep, App, App.generations.train)
			if not ok then
				App:Note("train", "MS+JF bg error: " .. tostring(err))
			end
		end
		task.wait(0.15)
	end
end)

local function resolveFistTool(c, bp)
	if App.flags.fsWeights and (Plr.equippedFSWeight or 0) > 0 then
		local t2 = (bp and bp:FindFirstChild("Fist Training2")) or (c and c:FindFirstChild("Fist Training2"))
		if t2 then return "Fist Training2", t2 end
	end
	local t1 = (bp and bp:FindFirstChild("Fist Training")) or (c and c:FindFirstChild("Fist Training"))
	return "Fist Training", t1
end

function App:EquipToolForStat(statName, now)
	now = now or os.clock()
	local c, h = self:Character()
	local bp = player:FindFirstChildOfClass("Backpack")
	if not (c and h and bp) then return end
	local desired, wantTool = nil, nil
	if statName == "FistStrength" then
		desired, wantTool = resolveFistTool(c, bp)
	elseif statName == "PsychicPower" then
		desired = "Meditate"
		wantTool = bp:FindFirstChild(desired) or c:FindFirstChild(desired)
	end
	if not desired then return end
	local held = c:FindFirstChildOfClass("Tool")
	if not held or held.Name ~= desired then
		if wantTool then
			pcall(function() h:EquipTool(wantTool) end)
		end
	end
	if statName == "FistStrength" then
		local tool = c:FindFirstChild(desired) or c:FindFirstChild("Fist Training")
		if tool and now - (App.lastFistActivate or 0) >= 4 then
			App.lastFistActivate = now
			pcall(function() tool:Activate() end)
		end
	end
end

function App:ShouldContinueQuestBT(key, expectedStat, isSideQuest)
	if self.flags.monster == true or self.currentMobTier ~= nil or not self.flags.adaptiveBT then
		return false
	end
	if isSideQuest then
		if self.flags.quests then
			local goal = self:ReadMainQuestGoal()
			if goal.kind ~= "talk" or os.clock() >= QUEST_COOL then
				return false
			end
		end
		if not self.flags.sideQuests then return false end
		local q = self:NextIncompleteSideQuest()
		return q ~= nil and q.stat == expectedStat
	end
	if not self.flags.quests then return false end
	local goal = self:ReadMainQuestGoal()
	return goal.kind == "stat" and goal.stat == expectedStat
end

local function getGameScriptEnv()
	if type(getsenv) ~= "function" then return nil end
	local ps = player:FindFirstChild("PlayerScripts")
	local ls = ps and ps:FindFirstChild("LocalScript")
	if not ls then return nil end
	local ok, senv = pcall(getsenv, ls)
	if ok and type(senv) == "table" then
		return senv
	end
	return nil
end

function App:CanUseGameFlight()
	return self:MainQuestNo() >= 10
		and self:GetStat("JumpForce") >= 10000
		and self:GetStat("PsychicPower") >= 50
end

function App:IsGameFlying()
	local _, _, r = self:Character()
	if r and r:FindFirstChild("FlyBodyVel") then
		return true
	end
	local senv = getGameScriptEnv()
	if senv and senv.Flying == true then
		return true
	end
	local okRenv, renvFly = pcall(function()
		if type(getrenv) ~= "function" then return false end
		local g = getrenv()._G
		return type(g) == "table" and g.Flying == true
	end)
	return okRenv and renvFly == true
end

function App:EnsureGameFlight(key, token)
	if self:IsGameFlying() then
		return true, "flying"
	end
	if not self:CanUseGameFlight() then
		return false, "flight locked"
	end
	local c, h, r = self:Character()
	if not (c and h and r) then
		return false, "waiting for character"
	end
	if c:FindFirstChildOfClass("Tool") then
		pcall(function() h:UnequipTools() end)
	end
	-- Meditate sets Humanoid.JumpPower = 0 on the server; wait for restore after unequip.
	local jpDeadline = os.clock() + 1.0
	while h.JumpPower <= 0 and os.clock() < jpDeadline do
		if not self:Valid(key, token) then return false, "cancelled" end
		task.wait(0.05)
	end
	if h.JumpPower <= 0 then
		return false, "JumpPower <= 0"
	end
	if type(App._clientPlrData) == "table" and type(App._clientPlrData.Settings) == "table"
		and App._clientPlrData.Settings.ToggleFlight == false then
		self:GuardedFire(key, token, "Setting", "ToggleFlight", true)
		App._clientPlrData.Settings.ToggleFlight = true
	end
	if h.Sit then
		pcall(function() h.Sit = false end)
	end
	if r.Anchored then
		pcall(function() r.Anchored = false end)
	end

	local senv = getGameScriptEnv()
	if h:GetState() ~= Enum.HumanoidStateType.Freefall and not (senv and senv.CanFly == true) then
		pcall(function() h:ChangeState(Enum.HumanoidStateType.Jumping) end)
		local deadline = os.clock() + 0.55
		while os.clock() < deadline do
			if not self:Valid(key, token) then return false, "cancelled" end
			senv = getGameScriptEnv()
			if self:IsGameFlying() then
				self.questAutoFlight = true
				return true, "flying"
			end
			if h:GetState() == Enum.HumanoidStateType.Freefall or (senv and senv.CanFly == true) then
				break
			end
			task.wait(0.05)
		end
		if h:GetState() ~= Enum.HumanoidStateType.Freefall and not (senv and senv.CanFly == true) then
			pcall(function()
				r.AssemblyLinearVelocity = Vector3.zero
				r.CFrame = r.CFrame + Vector3.new(0, 6, 0)
				h:ChangeState(Enum.HumanoidStateType.Freefall)
			end)
			if not self:Pause(key, token, 0.08) then return false, "cancelled" end
		end
	end

	senv = getGameScriptEnv()
	if senv and type(senv.onJumpRequest) == "function" then
		if h:GetState() == Enum.HumanoidStateType.Freefall and senv.CanFly == false then
			senv.CanFly = true
		end
		pcall(senv.onJumpRequest)
	else
		pcall(function()
			local vim = game:GetService("VirtualInputManager")
			vim:SendKeyEvent(true, Enum.KeyCode.Space, false, game)
			task.wait(0.05)
			vim:SendKeyEvent(false, Enum.KeyCode.Space, false, game)
		end)
	end
	if not self:Pause(key, token, 0.08) then return false, "cancelled" end

	if self:IsGameFlying() then
		self.questAutoFlight = true
		self:GuardedFire(key, token, "Update_Flying_Status", true)
		return true, "flying"
	end
	return false, "flight pending"
end

function App:StopGameFlight()
	local wasAuto = self.questAutoFlight == true
	self.questAutoFlight = false
	local c, h, r = self:Character()
	if not self:IsGameFlying() then
		if wasAuto then
			self:PacedFire("Update_Flying_Status", false)
		end
		return
	end
	-- PlayerScripts_LocalScript blocks toggling flight off while Meditate is held.
	if c and c:FindFirstChild("Meditate") and h then
		pcall(function() h:UnequipTools() end)
	end
	local senv = getGameScriptEnv()
	if senv and type(senv.onJumpRequest) == "function" and senv.Flying == true then
		task.spawn(pcall, senv.onJumpRequest)
	end
	if r then
		for _, child in ipairs(r:GetChildren()) do
			if child.Name == "FlyBodyVel" or child.Name == "FlyBodyGyro" then
				pcall(function() child:Destroy() end)
			end
		end
	end
	if senv then
		senv.Flying = false
		senv.CanFly = false
		if type(senv._G) == "table" then senv._G.Flying = false end
	end
	pcall(function()
		if type(getrenv) == "function" then
			local g = getrenv()._G
			if type(g) == "table" then g.Flying = false end
		end
	end)
	if h then
		pcall(function()
			h:SetStateEnabled(5, true)
			h:SetStateEnabled(7, true)
			h:SetStateEnabled(8, true)
		end)
	end
	self:PacedFire("Update_Flying_Status", false)
end

-- Trains a single stat (for Auto Quest). For MS/JF it trains BOTH together
-- in place without moving the character; for FS/BT/PP it teleports to the
-- best unlocked zone part when allowTeleport is true (or uses Adaptive BT).
-- When PsychicPower has no unlocked zone part, it enters game flight if unlocked.
function App:TrainStatOnce(key, token, statName, allowTeleport, isSideQuest)
	local _, h, r = self:Character()
	if not h or not r then return false, "waiting for character" end
	local now = os.clock()

	if statName == "MovementSpeed" or statName == "JumpForce" then
		-- Always train Speed + Agility together in place, NEVER moving player.
		local fired = {}
		if now - lastMs >= self.config.strideInterval then
			if self:GuardedFire(key, token, "Add_MS_Request") then
				lastMs = now
				fired[#fired + 1] = "MS"
			end
		end
		if now - lastJf >= self.config.hopInterval then
			if self:GuardedFire(key, token, "Add_JF_Request") then
				lastJf = now
				fired[#fired + 1] = "JF"
			end
		end
		return true, "MS+JF in-place" .. (#fired > 0 and (" (" .. table.concat(fired, "+") .. ")") or "")
	end

	if statName == "FistStrength + BodyToughness" then
		self:EquipToolForStat("FistStrength", os.clock())
		if allowTeleport and self.flags.adaptiveBT then
			self:AdaptiveBTStep(key, token, false, function()
				return self:ShouldContinueQuestBT(key, statName, isSideQuest)
			end, true)
			local btStatus = (self.bt and self.bt.statusLine ~= "idle") and self.bt.statusLine or "BT adaptive"
			return true, "FS + " .. btStatus
		end
		if allowTeleport then
			local target = self:BestZoneForStat("BodyToughness")
			if target then
				local resident = insidePart(r, target.part)
				if not resident and (r.Position - target.part.Position).Magnitude > 14 then
					self:Note(key, ("teleporting to best BT zone (+%s/cycle)"):format(formatShort(target.give)))
					if not self:Move(key, token, target.part.Position, 2) then return false, "move cancelled" end
					if not self:Grounded(key, token) then return false, "ground wait" end
				end
			end
		end
		self:EquipToolForStat("FistStrength", os.clock())
		return true, "FS + BT best zone"
	end

	if statName == "BodyToughness" and allowTeleport and self.flags.adaptiveBT then
		self:AdaptiveBTStep(key, token, false, function()
			return self:ShouldContinueQuestBT(key, statName, isSideQuest)
		end, false)
		local btStatus = (self.bt and self.bt.statusLine ~= "idle") and self.bt.statusLine or "BT adaptive"
		return true, btStatus
	end

	-- Zone stats (FS / BT / PP): teleport to best unlocked zone if requested.
	local target = allowTeleport and self:BestZoneForStat(statName) or nil
	if target then
		if statName == "PsychicPower" and self.questAutoFlight then
			self:StopGameFlight()
		end
		local resident = insidePart(r, target.part)
		if not resident and (r.Position - target.part.Position).Magnitude > 14 then
			self:Note(key, ("teleporting to best %s zone (+%s/cycle)"):format(
				statName, formatShort(target.give)))
			if not self:Move(key, token, target.part.Position, 2) then return false, "move cancelled" end
			if not self:Grounded(key, token) then return false, "ground wait" end
		end
	elseif statName == "PsychicPower" then
		if self:CanUseGameFlight() then
			if not self:IsGameFlying() then
				self:Note(key, "no PP spot — entering flight")
				local flyOk, flyMsg = self:EnsureGameFlight(key, token)
				if not self:Valid(key, token) then return false, "cancelled" end
				self:EquipToolForStat("PsychicPower", os.clock())
				return true, flyOk and "PP flying + meditate" or ("PP meditate (" .. tostring(flyMsg) .. ")")
			end
			self:EquipToolForStat("PsychicPower", os.clock())
			return true, "PP flying + meditate"
		end
		if self.questAutoFlight then
			self:StopGameFlight()
		end
		self:EquipToolForStat("PsychicPower", os.clock())
		return true, "PP meditate (flight locked)"
	end

	-- For BodyToughness: never touch the player's equipped tool.
	if statName ~= "BodyToughness" then
		self:EquipToolForStat(statName, os.clock())
	end
	return true, statName .. " best zone"
end

function App:TrainStep(key, token)
	local _, h, r = self:Character()
	if not h or not r then self:Note(key, "waiting for character") return end

	local eff = self:EffectiveTrainingFlags()
	local anySelected = eff.FistStrength or eff.BodyToughness or eff.PsychicPower
		or eff.MovementSpeed or eff.JumpForce
	if not anySelected then
		self:Note(key, "Tick stats in the checklist, then keep this ON")
		if not App.emptyTrainHintAt or os.clock() - App.emptyTrainHintAt > 30 then
			App.emptyTrainHintAt = os.clock()
			pcall(function() App._window:Notify("Tick stats in 'Farm' first", 2.5) end)
		end
		self:Pause(key, token, 0.5)
		return
	end

	-- While combat or quest automation is active, yield zone movement and hand tools.
	-- Speed & Agility (MS+JF) continues running independently in SpeedAgilityStep.
	if self:IsCombatOrQuestActive() then
		if self.flags.monster == true or self.currentMobTier ~= nil then
			self:EmergencyEscapePushZone()
			self:ResetBTTransientState()
		else
			self:EmergencyEscapePushZone("train")
			self:ResetBTTransientState("train")
		end
		if not (eff.MovementSpeed or eff.JumpForce) then
			self:Note(key, "paused while combat/quests own character & tools")
		end
		self:Pause(key, token, 0.25)
		return
	end

	-- Optional teleport to best unlocked zone for FS/BT/PP ONLY.
	-- Adaptive BT handles its own survivability switching when adaptiveBT is ON.
	-- Speed & Agility (MS+JF) NEVER move the player.
	if (self.flags.relocateZone or (eff.BodyToughness and self.flags.adaptiveBT)) and not self:IsCombatOrQuestActive() then
		local zoneTargets = {}
		for _, statName in ipairs({ "FistStrength", "BodyToughness", "PsychicPower" }) do
			if eff[statName] then
				if statName == "BodyToughness" and self.flags.adaptiveBT then
					zoneTargets[#zoneTargets + 1] = { stat = "BodyToughness", adaptive = true }
				elseif self.flags.relocateZone then
					local best = self:BestZoneForStat(statName)
					if best then zoneTargets[#zoneTargets + 1] = best end
				end
			end
		end
		local targetCount = #zoneTargets
		if targetCount > 0 then
			if targetCount == 1 then
				App.zoneSlot = 1
			elseif os.clock() >= (App.zoneDwellUntil or 0) then
				App.zoneSlot = ((App.zoneSlot or 0) % targetCount) + 1
				App.zoneDwellUntil = os.clock() + self.config.zoneDwell
			end
			local target = zoneTargets[App.zoneSlot or 1]
			if target then
				App.zoneSlotStat = target.stat
				if target.adaptive then
					self:AdaptiveBTStep(key, token, targetCount > 1)
				else
					self:ResetBTTransientState("train")
					local _, _, rootNow = self:Character()
					local resident = rootNow and insidePart(rootNow, target.part)
					if not resident and (r.Position - target.part.Position).Magnitude > 14 then
						self:Note(key, ("teleporting to best %s zone (+%s/cycle)"):format(
							target.stat, formatShort(target.give)))
						if not self:Move(key, token, target.part.Position, 2) then return end
						if not self:Grounded(key, token) then return end
					end
				end
			end
		else
			App.zoneSlotStat = nil
			self:ResetBTTransientState("train")
		end
	else
		self:ResetBTTransientState("train")
	end

	local acted, now = {}, os.clock()

	-- Hand-tool arbitration strictly for FS & PP, and never during combat/quests.
	if (eff.FistStrength or eff.PsychicPower) and not self:IsCombatOrQuestActive() then
		self:SyncHandTool(now)
		local handTool = player.Character and player.Character:FindFirstChildOfClass("Tool")
		local handName = handTool and handTool.Name
		if eff.FistStrength and (handName == "Fist Training" or handName == "Fist Training2") then
			if now - (App.lastFistActivate or 0) >= 4 then
				App.lastFistActivate = now
				pcall(function() handTool:Activate() end)
			end
			acted[#acted + 1] = "FS tool"
		end
		if eff.PsychicPower and handName == "Meditate" then
			acted[#acted + 1] = "PP meditate"
		end
	end
	if eff.BodyToughness then
		if self.flags.adaptiveBT and self.bt and self.bt.statusLine and self.bt.statusLine ~= "idle"
			and (not App.zoneSlotStat or App.zoneSlotStat == "BodyToughness") then
			acted[#acted + 1] = self.bt.statusLine
		else
			acted[#acted + 1] = "BT zone tick"
		end
	end

	-- Speed & Agility (MS+JF) runs independently in SpeedAgilityStep (background loop).
	if eff.MovementSpeed and eff.JumpForce then
		acted[#acted + 1] = "MS+JF bg"
	end

	self:Note(key, ("MQ %s | %s | FS %s BT %s PP %s MS %s JF %s"):format(
		tostring(App:MainQuestNo()),
		#acted > 0 and table.concat(acted, ", ") or "cadence wait",
		formatShort(self:GetStat("FistStrength")), formatShort(self:GetStat("BodyToughness")),
		formatShort(self:GetStat("PsychicPower")), formatShort(self:GetStat("MovementSpeed")),
		formatShort(self:GetStat("JumpForce"))))
	self:Pause(key, token, 0.25)
end

App:Job("train", 0.35, function(self, key, token) self:TrainStep(key, token) end)

-- =====================================================================
-- Feature: auto equip best weight
-- Always picks the heaviest weight for which BOTH Movement Speed and
-- Jump Force requirements are satisfied (the weaker stat limits tier).
-- Source priority:
--   1. Explicit MS + JF requirements parsed from ScreenGui.WeightFrame
--      (TxtBtn2..TxtBtn25 = tiers 1..24) when exposed by the live UI.
--   2. Server-verified EquipWeight_Handler ack (strictly checks eq == sent,
--      SPTS_Weight present, server WalkSpeed > 9 AND server JumpPower > 9)
--      with per-tier (MS, JF, reason) fail bounds so neither stat is ever
--      exceeded and steady state sends zero redundant requests.
-- =====================================================================
App.weight = {
	tier = 0, working = nil, pending = nil,
	lo = nil, hi = nil, best = 0, restoreTarget = nil,
	target = nil, -- persistent progression target { tier, mode, reqMs, reqJf, limitingStat, nextCheckMs, nextCheckJf, mq, maxTier }
	failBounds = {}, lastProbeMs = 0, lastProbeJf = 0,
	lastCatalogAt = 0, catalog = {},
}
App.placedTools = {} -- hand tools WE auto-equipped

function App:UnequipWeight()
	local hasPart, eq = self:ActualEquippedWeight()
	if hasPart or (eq and eq > 0) or self.weight.tier ~= 0 or self.weight.pending or self.weight.restoreTarget ~= nil then
		if self:PacedFire("EquipWeight_Request", 0) then
			self.weight.tier = 0
			self.weight.pending = nil
			self.weight.restoreTarget = nil
			self:Note("weights", "weight unequipped")
		else
			self.weight.pending = nil
			self.weight.restoreTarget = 0
			self:Note("weights", "waiting to unequip weight...")
		end
	end
end

function App:ReadServerMovement()
	local _, h = self:Character()
	local ws = Plr.serverWalkSpeed
	if ws == nil and App._clientPlrData then ws = tonumber(App._clientPlrData.WalkSpeed) end
	if ws == nil and h and not self.flags.speed then ws = h.WalkSpeed end
	local jp = Plr.serverJumpPower
	if jp == nil and App._clientPlrData then jp = tonumber(App._clientPlrData.JumpPower) end
	if jp == nil and h and not self.flags.jump then jp = h.JumpPower end
	return ws, jp
end

function App:ActualEquippedWeight()
	local c = player.Character
	local hasPart = c ~= nil and c:FindFirstChild("SPTS_Weight") ~= nil
	local eq = Plr.equippedWeight
	if eq == nil and App._clientPlrData then eq = tonumber(App._clientPlrData.EquippedWeight) end
	if eq == nil and not hasPart then eq = 0 end
	return hasPart, eq
end

local function parseWeightReqText(text, out)
	if type(text) ~= "string" or text == "" then return end
	local lower = text:lower()
	local msMatch = lower:match("movement%s*speed[%s:%-%(]*([%d%.,]+%a*)")
		or lower:match("([%d%.,]+%a*)%s*movement%s*speed")
		or lower:match("%f[%a]ms[%s:%-%(]*([%d%.,]+%a*)")
		or lower:match("([%d%.,]+%a*)%s*ms%f[%A]")
	if msMatch then
		local val = parseAbbreviated(msMatch)
		if val and val >= 0 then out.ms = val end
	end
	local jfMatch = lower:match("jump%s*force[%s:%-%(]*([%d%.,]+%a*)")
		or lower:match("([%d%.,]+%a*)%s*jump%s*force")
		or lower:match("%f[%a]jf[%s:%-%(]*([%d%.,]+%a*)")
		or lower:match("([%d%.,]+%a*)%s*jf%f[%A]")
	if jfMatch then
		local val = parseAbbreviated(jfMatch)
		if val and val >= 0 then out.jf = val end
	end
end

function App:DetectMaxWeightTier()
	local maxFound = 0
	pcall(function()
		local screen = player:FindFirstChild("PlayerGui") and player.PlayerGui:FindFirstChild("ScreenGui")
		local frame = screen and screen:FindFirstChild("WeightFrame")
		if not frame then return end
		for _, ch in ipairs(frame:GetChildren()) do
			local idx = tonumber(ch.Name:match("^TxtBtn(%d+)$"))
			if idx and idx >= 2 then
				local tier = idx - 1
				if tier > maxFound then maxFound = tier end
			end
		end
	end)
	if maxFound >= 1 then
		self.weight.detectedMax = maxFound
		return maxFound
	end
	return self.weight.detectedMax or tonumber(self.config.maxWeightTier) or 9
end

function App:ParseWeightRequirementsFromGui()
	local now = os.clock()
	if now - (self.weight.lastCatalogAt or 0) < 15 then
		return self.weight.catalog or {}
	end
	self.weight.lastCatalogAt = now
	local catalog = {}
	pcall(function()
		local screen = player:FindFirstChild("PlayerGui") and player.PlayerGui:FindFirstChild("ScreenGui")
		local frame = screen and screen:FindFirstChild("WeightFrame")
		if not frame then return end
		local maxTier = self:DetectMaxWeightTier()
		for tier = 1, maxTier do
			local btn = frame:FindFirstChild("TxtBtn" .. tostring(tier + 1))
			if btn then
				local req = {}
				if btn:IsA("TextButton") or btn:IsA("TextLabel") then
					parseWeightReqText(btn.Text, req)
				end
				for attrName, attrVal in pairs(btn:GetAttributes()) do
					local lower = tostring(attrName):lower()
					local num = tonumber(attrVal)
					if num and num >= 0 then
						if lower:find("ms") or lower:find("movementspeed") then req.ms = num end
						if lower:find("jf") or lower:find("jumpforce") then req.jf = num end
					elseif type(attrVal) == "string" then
						parseWeightReqText(attrVal, req)
					end
				end
				for _, desc in ipairs(btn:GetDescendants()) do
					if desc:IsA("TextLabel") or desc:IsA("TextButton") then
						parseWeightReqText(desc.Text, req)
					end
				end
				if req.ms ~= nil and req.jf ~= nil then
					catalog[tier] = req
				end
			end
		end
	end)
	self.weight.catalog = catalog
	return catalog
end

function App:BestWeightFromRequirements(catalog, ms, jf)
	local best = 0
	for tier, req in pairs(catalog or {}) do
		if type(req) == "table" and req.ms ~= nil and req.jf ~= nil then
			if ms >= req.ms and jf >= req.jf and tier > best then
				best = tier
			end
		end
	end
	return best
end

function App:WeightBlockedByFailBound(tier, ms, jf, mq)
	for failTier, fb in pairs(self.weight.failBounds or {}) do
		if failTier <= tier then
			if fb.reason == "MS" and ms <= fb.ms then return true, "MS" end
			if fb.reason == "JF" and jf <= fb.jf then return true, "JF" end
			if fb.reason == "both" and (ms <= fb.ms or jf <= fb.jf) then return true, "MS+JF" end
			if fb.reason == "reject" and ms <= fb.ms and jf <= fb.jf and mq <= (fb.mq or 0) then
				return true, "locked"
			end
		end
	end
	return false, nil
end

local function nextStatMilestone(value)
	value = tonumber(value) or 0
	return math.max(value * 1.10, value + 100)
end

-- Computes limiting stat string symmetrically for Movement Speed and Jump Force.
function App:ComputeLimitingStat(ms, jf, reqMs, reqJf)
	local needMs = ms < reqMs
	local needJf = jf < reqJf
	if needMs and needJf then return "MS+JF" end
	if needMs then return "MS" end
	if needJf then return "JF" end
	return nil
end

function App:IsWeightTargetReady(target, ms, jf, mq)
	if not target then return false, nil end
	if target.mode == "exact" then
		local limit = self:ComputeLimitingStat(ms, jf, target.reqMs, target.reqJf)
		return limit == nil, limit
	end
	if target.limitingStat == "MS" then
		if ms < (target.nextCheckMs or 0) then return false, "MS" end
		return true, nil
	elseif target.limitingStat == "JF" then
		if jf < (target.nextCheckJf or 0) then return false, "JF" end
		return true, nil
	elseif target.limitingStat == "MS+JF" then
		local needMs = ms < (target.nextCheckMs or 0)
		local needJf = jf < (target.nextCheckJf or 0)
		if needMs and needJf then return false, "MS+JF" end
		if needMs then return false, "MS" end
		if needJf then return false, "JF" end
		return true, nil
	elseif target.limitingStat == "reject" then
		if mq <= (target.mq or 0) and ms < (target.nextCheckMs or 0) and jf < (target.nextCheckJf or 0) then
			return false, "locked"
		end
		return true, nil
	end
	return true, nil
end

function App:SetWeightProbeTarget(nextTier, reason, ms, jf, mq, maxTier)
	if not nextTier or nextTier > maxTier then
		self.weight.target = nil
		return
	end
	local limiting = reason
	if reason == "both" then limiting = "MS+JF" end
	local targetMs = (limiting == "MS" or limiting == "MS+JF" or limiting == "reject") and nextStatMilestone(ms) or ms
	local targetJf = (limiting == "JF" or limiting == "MS+JF" or limiting == "reject") and nextStatMilestone(jf) or jf
	self.weight.target = {
		tier = nextTier,
		mode = "probe",
		limitingStat = limiting,
		probeAtMs = ms,
		probeAtJf = jf,
		nextCheckMs = targetMs,
		nextCheckJf = targetJf,
		mq = mq,
		maxTier = maxTier,
	}
end

function App:FormatWeightTargetStatus(eq, ws, jp, ms, jf)
	local t = self.weight.target
	if not t then
		return ("max tier %d (WS %.0f, JP %.0f)"):format(eq, ws or 0, jp or 0)
	end
	if t.mode == "exact" then
		local limit = t.limitingStat or "MS+JF"
		if limit == "MS" then
			return ("T%d locked | T%d needs MS %s/%s (JF ok %s/%s)"):format(
				eq, t.tier, formatShort(ms), formatShort(t.reqMs), formatShort(jf), formatShort(t.reqJf))
		elseif limit == "JF" then
			return ("T%d locked | T%d needs JF %s/%s (MS ok %s/%s)"):format(
				eq, t.tier, formatShort(jf), formatShort(t.reqJf), formatShort(ms), formatShort(t.reqMs))
		end
		return ("T%d locked | T%d needs MS %s/%s & JF %s/%s"):format(
			eq, t.tier, formatShort(ms), formatShort(t.reqMs), formatShort(jf), formatShort(t.reqJf))
	end
	local limit = t.limitingStat or "MS+JF"
	if limit == "MS" then
		return ("T%d locked (WS %.0f, JP %.0f) | T%d needs MS %s->%s"):format(
			eq, ws or 0, jp or 0, t.tier, formatShort(ms), formatShort(t.nextCheckMs or ms))
	elseif limit == "JF" then
		return ("T%d locked (WS %.0f, JP %.0f) | T%d needs JF %s->%s"):format(
			eq, ws or 0, jp or 0, t.tier, formatShort(jf), formatShort(t.nextCheckJf or jf))
	elseif limit == "MS+JF" then
		return ("T%d locked (WS %.0f, JP %.0f) | T%d needs MS->%s & JF->%s"):format(
			eq, ws or 0, jp or 0, t.tier, formatShort(t.nextCheckMs or ms), formatShort(t.nextCheckJf or jf))
	end
	return ("T%d locked (WS %.0f, JP %.0f) | T%d waiting"):format(eq, ws or 0, jp or 0, t.tier)
end

function App:SendWeightRequest(targetTier, ms, jf, mq)
	if not self:PacedFire("EquipWeight_Request", targetTier) then
		return false
	end
	self.weight.pending = {
		tier = targetTier,
		sentAt = os.clock(),
		ackSeq = Plr.weightAckSeq or 0,
		ms = ms,
		jf = jf,
		mq = mq,
	}
	return true
end

-- Error-message-driven handler: triggered whenever WarnTxt shows MS_Weight or JP_Weight
-- (zero hardcoded stat thresholds; reacts to the game's own warning text).
function App:HandleWeightWarning(statKey)
	if not (self.alive and self.ready) then return end
	local now = os.clock()
	local hasPart, eq = self:ActualEquippedWeight()
	if not hasPart or not eq or eq <= 0 then return end
	if now - (self.weight.lastWarnAt or 0) < 0.25 and self.weight.lastWarnStat == statKey and self.weight.lastWarnTier == eq then
		return
	end
	local combined = statKey
	if self.weight.lastWarnTier == eq and now - (self.weight.lastWarnAt or 0) <= 3.0 and self.weight.lastWarnStat and self.weight.lastWarnStat ~= statKey then
		combined = "MS+JF"
	end
	self.weight.lastWarnAt = now
	self.weight.lastWarnStat = statKey
	self.weight.lastWarnTier = eq
	local ms = self:GetStat("MovementSpeed")
	local jf = self:GetStat("JumpForce")
	local mq = self:MainQuestNo()
	local maxTier = self:DetectMaxWeightTier()
	local reason = (combined == "MS+JF") and "both" or combined
	self.weight.failBounds[eq] = { ms = ms, jf = jf, mq = mq, reason = reason }
	self:SetWeightProbeTarget(eq, reason, ms, jf, mq, maxTier)
	if self.flags.weights then
		local fallback = 0
		if self.weight.working and self.weight.working >= 1 and self.weight.working < eq then
			fallback = self.weight.working
		elseif eq > 1 then
			fallback = eq - 1
		end
		self.weight.pending = nil
		self.weight.lo, self.weight.hi = nil, nil
		self.weight.restoreTarget = fallback
		self:Note("weights", ("error %s on T%d -> stepping to T%d"):format(combined, eq, fallback))
	end
end

local function classifyWeightWarning(text)
	if type(text) ~= "string" or text == "" then return nil end
	local warnTbl = StorageOK and type(Storage.WarnMsg) == "table" and Storage.WarnMsg or nil
	if warnTbl then
		if warnTbl.MS_Weight and text == warnTbl.MS_Weight then return "MS" end
		if warnTbl.JP_Weight and text == warnTbl.JP_Weight then return "JF" end
	end
	local lower = text:lower()
	if lower:find("too heavy to train movement speed") then return "MS" end
	if lower:find("too heavy to train jump force") then return "JF" end
	return nil
end

task.spawn(function()
	local gui = player:WaitForChild("PlayerGui", 15)
	local screen = gui and gui:WaitForChild("ScreenGui", 15)
	local warnTxt = screen and screen:WaitForChild("WarnTxt", 15)
	if not (App.alive and warnTxt) then return end
	local function check()
		if not warnTxt.Visible then return end
		local statKey = classifyWeightWarning(warnTxt.Text)
		if statKey then
			App:HandleWeightWarning(statKey)
		end
	end
	App:Connect(warnTxt:GetPropertyChangedSignal("Text"), check)
	App:Connect(warnTxt:GetPropertyChangedSignal("Visible"), check)
end)

-- Hand-tool arbiter: SPTS_Weight is a welded Part (NOT a Tool), so
-- "Fist Training" / "Meditate" stay equipped AT THE SAME TIME as weights.
function App:SyncHandTool(now)
	now = now or os.clock()
	-- Never equip, unequip, or switch tools while combat or quests are active.
	if self:IsCombatOrQuestActive() then return end
	if self.flags.btWeights and self.zoneSlotStat == "BodyToughness" then return end
	local c, h = self:Character()
	local bp = player:FindFirstChildOfClass("Backpack")
	if not (c and h and bp) then return end

	local wants = {}
	local eff = self:EffectiveTrainingFlags()
	if self.flags.train then
		if eff.FistStrength then
			local fsToolName = resolveFistTool(c, bp)
			wants[#wants + 1] = fsToolName
		end
		if eff.PsychicPower then wants[#wants + 1] = "Meditate" end
	end
	-- Never unequip or disturb equipped tools when FS/PP are not selected.
	if #wants == 0 then
		return
	end

	local desired = wants[1]
	if #wants > 1 then
		if self.zoneSlotStat == "FistStrength" and eff.FistStrength then
			desired = wants[1]
		elseif self.zoneSlotStat == "PsychicPower" and eff.PsychicPower then
			desired = "Meditate"
		else
			if now >= (self.handSwapAt or 0) then
				self.handIdx = ((self.handIdx or 0) % #wants) + 1
				self.handSwapAt = now + self.config.zoneDwell
			end
			desired = wants[self.handIdx or 1]
		end
	end

	local held = c:FindFirstChildOfClass("Tool")
	if not held or held.Name ~= desired then
		local want = bp:FindFirstChild(desired) or c:FindFirstChild(desired)
		if want then
			pcall(function() h:EquipTool(want) end)
			self.placedTools[desired] = true
		end
	end
end

function App:WeightStep(key, token)
	local c, h = self:Character()
	if not (c and h) then return end

	local hasPart, eq = self:ActualEquippedWeight()
	local ws, jp = self:ReadServerMovement()
	local ms = self:GetStat("MovementSpeed")
	local jf = self:GetStat("JumpForce")
	local mq = self:MainQuestNo()
	local maxTier = self:DetectMaxWeightTier()

	if not self.flags.weights then
		if hasPart or (eq and eq > 0) or self.weight.tier ~= 0 or self.weight.pending then
			self:UnequipWeight()
		end
		self:Pause(key, token, 0.8)
		return
	end

	-- 1) Finish any in-flight EquipWeight_Request only after server ack (or timeout).
	local pending = self.weight.pending
	if pending then
		local acked = (Plr.weightAckSeq or 0) > pending.ackSeq
		local elapsed = os.clock() - pending.sentAt
		if not acked and elapsed < 1.6 then
			self:Note(key, ("waiting for tier %d ack..."):format(pending.tier))
			self:Pause(key, token, 0.15)
			return
		end
		self.weight.pending = nil
		local sent = pending.tier
		if sent == 0 then
			if acked then self.weight.tier = 0 end
			self:Note(key, acked and "unequipped" or "unequip timed out")
			self:Pause(key, token, 0.8)
			return
		end
		if acked and not hasPart and eq == sent then
			-- Allow brief replication for SPTS_Weight weld part after EquipWeight_Handler.
			task.wait(0.15)
			hasPart, eq = self:ActualEquippedWeight()
			ws, jp = self:ReadServerMovement()
		end
		local msOk = (ws ~= nil and ws > 9)
		local jpOk = (jp ~= nil and jp > 9)
		local eqMatch = acked and hasPart and eq == sent
		if not acked then
			-- Server did not ack (non-existent/ignored tier): never retry it blindly.
			self.weight.failBounds[sent] = {
				ms = pending.ms,
				jf = pending.jf,
				mq = pending.mq,
				reason = "reject",
			}
			if self.weight.lo ~= nil and self.weight.hi ~= nil then
				self.weight.hi = sent - 1
			end
		elseif eqMatch and msOk and jpOk then
			self.weight.tier = sent
			self.weight.working = sent
			self.weight.restoreTarget = nil
			self.weight.best = math.max(self.weight.best or 0, sent)
			-- Clear obsolete fail bounds for tiers now proven valid.
			for ft in pairs(self.weight.failBounds) do
				if ft <= sent then self.weight.failBounds[ft] = nil end
			end
			-- If this satisfied our saved progression target, clear it so the next tier is chosen.
			if self.weight.target and self.weight.target.tier <= sent then
				self.weight.target = nil
			end
			if self.weight.lo ~= nil and self.weight.hi ~= nil then
				self.weight.lo = sent + 1
			end
		else
			local reason = "reject"
			if eqMatch then
				if not msOk and not jpOk then
					reason = "both"
				elseif not msOk then
					reason = "MS"
				else
					reason = "JF"
				end
			end
			self.weight.failBounds[sent] = {
				ms = pending.ms,
				jf = pending.jf,
				mq = pending.mq,
				reason = reason,
			}
			-- Track the lowest failed tier above best (or replace stale higher-tier probe targets
			-- during binary search) so a new account waits on T1 instead of staying stuck on T5.
			local curBest = self.weight.best or 0
			if not self.weight.target or self.weight.target.tier >= sent or self.weight.target.tier <= curBest then
				self:SetWeightProbeTarget(sent, reason, pending.ms, pending.jf, pending.mq, maxTier)
			end
			if self.weight.lo ~= nil and self.weight.hi ~= nil then
				self.weight.hi = sent - 1
			end
		end

		-- Continue binary search if active.
		if self.weight.lo ~= nil and self.weight.hi ~= nil then
			if self.weight.lo <= self.weight.hi then
				local mid = math.floor((self.weight.lo + self.weight.hi + 1) / 2)
				if self:SendWeightRequest(mid, ms, jf, mq) then
					self:Note(key, ("checking tier %d (MS %s, JF %s)..."):format(mid, formatShort(ms), formatShort(jf)))
				end
				self:Pause(key, token, 0.25)
				return
			end
			local best = self.weight.best or 0
			self.weight.lo, self.weight.hi = nil, nil
			self.weight.lastProbeMs, self.weight.lastProbeJf = ms, jf
			if best >= 1 then
				self.weight.tier = best
				self.weight.working = best
				local nextTier = best + 1
				if nextTier <= maxTier and self.weight.failBounds[nextTier] then
					local fb = self.weight.failBounds[nextTier]
					self:SetWeightProbeTarget(nextTier, fb.reason, fb.ms, fb.jf, fb.mq, maxTier)
				end
				if not hasPart or eq ~= best then
					if self:SendWeightRequest(best, ms, jf, mq) then
						self.weight.restoreTarget = nil
					else
						self.weight.restoreTarget = best
					end
					self:Note(key, ("restoring best valid tier %d..."):format(best))
				else
					self.weight.restoreTarget = nil
					self:Confirmed("weights", ("best tier %d (WS %.0f, JP %.0f | MS %s, JF %s)"):format(
						best, ws or 0, jp or 0, formatShort(ms), formatShort(jf)))
				end
			else
				self.weight.tier = 0
				self.weight.working = nil
				local fb1 = self.weight.failBounds[1]
				if fb1 then
					self:SetWeightProbeTarget(1, fb1.reason, fb1.ms, fb1.jf, fb1.mq, maxTier)
				end
				if hasPart or (eq and eq > 0) then
					if self:SendWeightRequest(0, ms, jf, mq) then
						self.weight.restoreTarget = nil
					else
						self.weight.restoreTarget = 0
					end
				else
					self.weight.restoreTarget = nil
				end
				self:Note(key, ("no tier meets both MS (%s) & JF (%s)"):format(formatShort(ms), formatShort(jf)))
			end
			self:Pause(key, token, 0.6)
			return
		end
	end

	-- 1b) Complete a queued restore (e.g. rolling back to valid tier or 0 after a failed probe).
	if self.weight.restoreTarget ~= nil then
		local want = self.weight.restoreTarget
		local settled = (want == 0 and not hasPart and (not eq or eq == 0))
			or (want > 0 and hasPart and eq == want and (ws ~= nil and ws > 9) and (jp ~= nil and jp > 9))
		if settled then
			self.weight.restoreTarget = nil
		else
			if self:SendWeightRequest(want, ms, jf, mq) then
				self.weight.restoreTarget = nil
				self:Note(key, want == 0 and "unequipping failed weight..." or ("restoring best valid tier %d..."):format(want))
			else
				self:Note(key, want == 0 and "waiting to unequip weight..." or ("waiting to restore tier %d..."):format(want))
			end
			self:Pause(key, token, 0.25)
			return
		end
	end

	if mq < 2 then
		self:Note(key, "needs Main Quest 2")
		self:Pause(key, token, 2.0)
		return
	end

	-- 2) Exact path: if live UI exposes explicit MS + JF requirements for weights,
	--    keep current weight locked onto the saved progression target until BOTH
	--    stats satisfy the target's requirements (never upgrading on one stat alone).
	local catalog = self:ParseWeightRequirementsFromGui()
	if next(catalog) then
		local best = self:BestWeightFromRequirements(catalog, ms, jf)
		local curTier = (hasPart and eq and eq > 0) and eq or 0
		if best == 0 then
			self.weight.target = nil
			if hasPart or (eq and eq > 0) then
				if self:SendWeightRequest(0, ms, jf, mq) then
					self:Note(key, "unequipping (below MS/JF req)")
				end
			else
				self:Note(key, ("no tier unlocked for MS %s / JF %s"):format(formatShort(ms), formatShort(jf)))
			end
			self:Pause(key, token, 1.0)
			return
		end
		-- Invalidate target only if reached, out of range, or available weights changed.
		local t = self.weight.target
		if t and (t.mode ~= "exact" or t.maxTier ~= maxTier or t.tier <= curTier or not catalog[t.tier]) then
			self.weight.target = nil
			t = nil
		end
		if not t then
			local nextTier = curTier + 1
			while nextTier <= maxTier and not catalog[nextTier] do nextTier += 1 end
			if nextTier <= maxTier and catalog[nextTier] then
				local req = catalog[nextTier]
				self.weight.target = {
					tier = nextTier, mode = "exact",
					reqMs = req.ms, reqJf = req.jf,
					limitingStat = self:ComputeLimitingStat(ms, jf, req.ms, req.jf),
					maxTier = maxTier,
				}
				t = self.weight.target
			end
		end
		if t then
			local ready, limit = self:IsWeightTargetReady(t, ms, jf, mq)
			t.limitingStat = limit
			if not ready and curTier >= 1 then
				-- Keep current weight locked while the weaker stat catches up.
				self:Note(key, self:FormatWeightTargetStatus(curTier, ws, jp, ms, jf))
				self:Pause(key, token, 1.0)
				return
			end
		end
		if hasPart and eq == best and (ws == nil or ws > 9) and (jp == nil or jp > 9) then
			self.weight.tier = best
			self.weight.working = best
			self:Note(key, self:FormatWeightTargetStatus(best, ws, jp, ms, jf))
			self:Pause(key, token, 1.0)
			return
		end
		if self:SendWeightRequest(best, ms, jf, mq) then
			self:Note(key, ("equipping best tier %d (MS %s, JF %s)..."):format(best, formatShort(ms), formatShort(jf)))
		end
		self:Pause(key, token, 0.3)
		return
	end

	-- 3) Server-verified path (when GUI omits explicit MS/JF numbers):
	--    Verify current equipped weight satisfies BOTH WS > 9 AND JP > 9.
	local curValid = hasPart and eq and eq > 0 and (ws ~= nil and ws > 9) and (jp ~= nil and jp > 9)
	if hasPart and eq and eq > 0 and (ws ~= nil and jp ~= nil) and not curValid then
		-- Currently wearing an overly heavy weight (violates MS or JF) — downgrade immediately.
		local top = math.max(eq - 1, 0)
		if top == 0 then
			if self:SendWeightRequest(0, ms, jf, mq) then
				self:Note(key, "unequipping invalid weight")
			end
		elseif self.weight.working and self.weight.working >= 1 and self.weight.working <= top then
			local w = self.weight.working
			if self:SendWeightRequest(w, ms, jf, mq) then
				self:Note(key, ("downgrading from tier %d -> tier %d..."):format(eq, w))
			else
				self.weight.restoreTarget = w
			end
		else
			self.weight.lo, self.weight.hi, self.weight.best = 1, top, 0
			local mid = math.floor((1 + top + 1) / 2)
			if self:SendWeightRequest(mid, ms, jf, mq) then
				self:Note(key, ("downgrading from tier %d -> testing %d..."):format(eq, mid))
			end
		end
		self:Pause(key, token, 0.3)
		return
	end

	if curValid then
		self.weight.tier = eq
		self.weight.working = eq
		local nextTier = eq + 1
		if nextTier <= maxTier then
			-- Keep saved progression target unless reached, invalidated, or maxTier changed.
			local t = self.weight.target
			if t and (t.mode ~= "probe" or t.maxTier ~= maxTier or t.tier ~= nextTier) then
				self.weight.target = nil
				t = nil
			end
			if not t then
				local fb = self.weight.failBounds and self.weight.failBounds[nextTier]
				if fb then
					self:SetWeightProbeTarget(nextTier, fb.reason, fb.ms, fb.jf, fb.mq, maxTier)
					t = self.weight.target
				end
			end
			if t then
				local ready = self:IsWeightTargetReady(t, ms, jf, mq)
				if not ready then
					-- Locked on current weight until the weaker stat catches up.
					self:Note(key, self:FormatWeightTargetStatus(eq, ws, jp, ms, jf))
					self:Pause(key, token, 1.0)
					return
				end
			end
			self.weight.lo, self.weight.hi, self.weight.best = nextTier, nextTier, eq
			if self:SendWeightRequest(nextTier, ms, jf, mq) then
				self:Note(key, ("checking tier %d (MS %s, JF %s)..."):format(nextTier, formatShort(ms), formatShort(jf)))
			end
			self:Pause(key, token, 0.3)
			return
		end
		self.weight.target = nil
		self:Note(key, ("max tier %d (WS %.0f, JP %.0f)"):format(eq, ws or 0, jp or 0))
		self:Pause(key, token, 1.0)
		return
	end

	-- Re-equip last known valid tier when none is equipped, or run initial binary search.
	local statsImproved = (ms > (self.weight.lastProbeMs or 0)) or (jf > (self.weight.lastProbeJf or 0))
	if self.weight.working and self.weight.working >= 1 and not statsImproved then
		local w = self.weight.working
		self.weight.lo, self.weight.hi, self.weight.best = w, w, 0
		if self:SendWeightRequest(w, ms, jf, mq) then
			self:Note(key, ("equipping tier %d..."):format(w))
		end
		self:Pause(key, token, 0.3)
		return
	end

	-- Respect persisted progression target when no weight is currently valid yet
	-- (avoids re-running binary search T5->T1 every +2 MS/JF on a new account).
	if self.weight.target and self.weight.target.mode == "probe" and self.weight.target.tier == 1 then
		local ready = self:IsWeightTargetReady(self.weight.target, ms, jf, mq)
		if not ready then
			if hasPart or (eq and eq > 0) then
				self:UnequipWeight()
			else
				self:Note(key, self:FormatWeightTargetStatus(0, ws, jp, ms, jf))
			end
			self:Pause(key, token, 1.0)
			return
		end
		-- Probe Tier 1 directly instead of starting at Tier 5.
		self.weight.lo, self.weight.hi, self.weight.best = 1, 1, 0
		if self:SendWeightRequest(1, ms, jf, mq) then
			self:Note(key, ("checking tier 1 (MS %s, JF %s)..."):format(formatShort(ms), formatShort(jf)))
		end
		self:Pause(key, token, 0.3)
		return
	end

	local top = maxTier
	while top >= 1 do
		local blocked = self:WeightBlockedByFailBound(top, ms, jf, mq)
		if not blocked then break end
		top = top - 1
	end
	if top < 1 then
		if hasPart or (eq and eq > 0) then
			self:UnequipWeight()
		else
			self:Note(key, ("waiting for MS/JF growth (MS %s, JF %s)"):format(formatShort(ms), formatShort(jf)))
		end
		self:Pause(key, token, 1.5)
		return
	end

	self.weight.lo, self.weight.hi, self.weight.best = 1, top, 0
	local first = math.floor((1 + top + 1) / 2)
	if self:SendWeightRequest(first, ms, jf, mq) then
		self:Note(key, ("finding best tier (%d/%d)..."):format(first, top))
	end
	self:Pause(key, token, 0.3)
end

App:Job("weights", 0.35, function(self, key, token) self:WeightStep(key, token) end)

-- =====================================================================
-- Features: auto equip best BT chains (BTWeight) & FS dumbbells (FistWeight)
-- Mirrors Auto Max Weight: exact catalog/UI detection + server ack &
-- error-message fail bounds + target lock + clean unequip on disable.
-- =====================================================================
local BT_WEIGHT_FALLBACK = {
	{ AreaStartBT = 25e12, GiveMulti = 1.6e6, ReqGrowth = 2.4642, GiveGrowth = 2 },
	{ AreaStartBT = 34e15, GiveMulti = 4.096e8, ReqGrowth = 2.8548, GiveGrowth = 2 },
	{ AreaStartBT = 1.5e20, GiveMulti = 3.9845888e11, ReqGrowth = 2.65, GiveGrowth = 2 },
	{ AreaStartBT = 3.8e23, GiveMulti = 1.4227079168e14, ReqGrowth = 2.1745, GiveGrowth = 2 },
	{ AreaStartBT = 1.9e26, GiveMulti = 3.642132267008e16, ReqGrowth = 2.0215, GiveGrowth = 2 },
	{ AreaStartBT = 5.3e28, GiveMulti = 9.32385860354048e18, ReqGrowth = 2.3482, GiveGrowth = 2 },
	{ AreaStartBT = 4.9e31, GiveMulti = 2.3869078025063629e21, ReqGrowth = 2.0617, GiveGrowth = 2 },
	{ AreaStartBT = 1.6e34, GiveMulti = 6.110483974416289e23, ReqGrowth = 2.2246, GiveGrowth = 2 },
	{ AreaStartBT = 9.6e36, GiveMulti = 1.56428389745057e26, ReqGrowth = 1.9725, GiveGrowth = 2 },
	{ AreaStartBT = 2.2e39, GiveMulti = 4.0045667774734591e28, ReqGrowth = 2.3283, GiveGrowth = 2 },
	{ AreaStartBT = 1.9e42, GiveMulti = 1.0251690950332055e31, ReqGrowth = 2.3283, GiveGrowth = 2 },
}

App.btWeight = {
	tier = 0, working = nil, pending = nil, restoreTarget = nil,
	failBounds = {}, target = nil,
}
App.fsWeight = {
	tier = 0, working = nil, pending = nil, restoreTarget = nil,
	failBounds = {}, target = nil,
}

function App:GetBTWeightTable()
	if StorageOK and type(Storage.BT_Weight) == "table" and #Storage.BT_Weight > 0 then
		return Storage.BT_Weight
	end
	return BT_WEIGHT_FALLBACK
end

function App:FindBTChainEntryByStartBT(startBT)
	if not startBT or startBT <= 0 then return nil, 0 end
	local list = self:GetBTWeightTable()
	for idx, entry in ipairs(list) do
		if type(entry) == "table" and tonumber(entry.AreaStartBT) then
			local v = tonumber(entry.AreaStartBT)
			if math.abs(v - startBT) <= math.max(1, v * 1e-6) then
				return entry, idx
			end
		end
	end
	return nil, 0
end

function App:MatchBTChainByStartBT(startBT)
	local _, idx = self:FindBTChainEntryByStartBT(startBT)
	return idx
end

local function detectFrameMaxTier(frameName, tableLen, fallback)
	local maxFound = tonumber(tableLen) or 0
	pcall(function()
		local screen = player:FindFirstChild("PlayerGui") and player.PlayerGui:FindFirstChild("ScreenGui")
		local frame = screen and screen:FindFirstChild(frameName)
		if not frame then return end
		for _, ch in ipairs(frame:GetChildren()) do
			local idx = tonumber(ch.Name:match("^TxtBtn(%d+)$"))
			if idx and idx >= 2 and (idx - 1) > maxFound then
				maxFound = idx - 1
			end
		end
	end)
	return (maxFound >= 1) and maxFound or fallback
end

local SINGLE_GEAR_SPEC = {
	btWeights = {
		stateKey = "btWeight",
		requestOp = "BTWeight_Request",
		toolName = "BTWeight",
		unlockKey = "BTWeight",
		defaultMq = 23,
		statName = "BodyToughness",
		statShort = "BT",
		prefix = "C",
		noun = "chain",
		frameName = "BTWeightFrame",
		modelKey = "SPTS_BT_Weight",
		ackKey = "btWeightAckSeq",
		eqKey = "equippedBTChain",
	},
	fsWeights = {
		stateKey = "fsWeight",
		requestOp = "FistWeight_Request",
		toolName = "Fist Training2",
		unlockKey = "Fist Training2",
		defaultMq = 24,
		statName = "FistStrength",
		statShort = "FS",
		prefix = "W",
		noun = "dumbbell",
		frameName = "FistUpgradeFrame",
		modelKey = nil,
		ackKey = "fsWeightAckSeq",
		eqKey = "equippedFSWeight",
	},
}

function App:GetSingleGearCatalog(flagKey)
	local spec = SINGLE_GEAR_SPEC[flagKey]
	local catalog, maxTier = {}, 0
	if flagKey == "btWeights" then
		local list = self:GetBTWeightTable()
		for i, entry in ipairs(list) do
			if type(entry) == "table" and tonumber(entry.AreaStartBT) then
				catalog[i] = { req = tonumber(entry.AreaStartBT), mq = spec.defaultMq }
			end
		end
		maxTier = detectFrameMaxTier(spec.frameName, #list, self.config.maxBTChainTier or 11)
	else
		local list = StorageOK and type(Storage.FS_Weight) == "table" and Storage.FS_Weight or nil
		if list then
			for i, entry in ipairs(list) do
				if type(entry) == "table" and type(entry.Req) == "table" then
					catalog[i] = {
						req = tonumber(entry.Req.FistStrength) or 0,
						mq = tonumber(entry.Req.MainQuest) or spec.defaultMq,
					}
				end
			end
		end
		maxTier = detectFrameMaxTier(spec.frameName, list and #list or 0, self.config.maxFSWeightTier or 21)
	end
	return catalog, maxTier
end

function App:UnequipSingleGear(flagKey)
	local spec = SINGLE_GEAR_SPEC[flagKey]
	local st = self[spec.stateKey]
	local c = player.Character
	local h = c and c:FindFirstChildOfClass("Humanoid")
	local heldTool = c and c:FindFirstChild(spec.toolName)
	local hasModel = spec.modelKey and c and c:FindFirstChild(spec.modelKey) ~= nil
	local eq = tonumber(Plr[spec.eqKey]) or 0
	if heldTool and h then
		pcall(function() h:UnequipTools() end)
	end
	if eq > 0 or hasModel or st.tier ~= 0 or st.pending or st.restoreTarget ~= nil then
		if self:PacedFire(spec.requestOp, 0) then
			st.tier = 0
			st.pending = nil
			st.restoreTarget = nil
			if flagKey == "btWeights" then
				Plr.btChainStartBT = 0
				Plr.equippedBTChain = 0
				if self.bt then self.bt.zonesCacheAt = 0 end
			else
				Plr.equippedFSWeight = 0
			end
			self:Note(flagKey, spec.noun .. " unequipped")
		else
			st.pending = nil
			st.restoreTarget = 0
			self:Note(flagKey, "waiting to unequip " .. spec.noun .. "...")
		end
	end
end

function App:UnequipBTWeight()
	self:UnequipSingleGear("btWeights")
end

function App:UnequipFSWeight()
	self:UnequipSingleGear("fsWeights")
end

function App:HandleSingleGearWarning(flagKey, text)
	if not (self.alive and self.ready) then return end
	local spec = SINGLE_GEAR_SPEC[flagKey]
	local st = self[spec.stateKey]
	local lower = tostring(text or ""):lower()
	if flagKey == "btWeights" and lower:find("too heavy for this area") then
		if self.bt then self.bt.zonesCacheAt = 0 end
		return
	end
	local reqStr = lower:match("needs%s+([%d%.,]+%a*)")
	local parsedReq = reqStr and parseAbbreviated(reqStr) or nil
	local failTier = (st.pending and st.pending.tier)
		or (st.target and st.target.tier)
		or ((tonumber(Plr[spec.eqKey]) or 0) + 1)
	if failTier and failTier >= 1 then
		local statVal = self:GetStat(spec.statName)
		local gateReq = parsedReq or math.max(statVal * 1.10, statVal + 100)
		st.failBounds[failTier] = { req = gateReq, atStat = statVal, fromServer = true }
		st.pending = nil
		if self.flags[flagKey] then
			self:Note(flagKey, ("%s%d needs %s %s"):format(spec.prefix, failTier, spec.statShort, formatShort(gateReq)))
		end
	end
end

function App:HandleBTWeightWarning(text)
	self:HandleSingleGearWarning("btWeights", text)
end

function App:HandleFSWeightWarning(text)
	self:HandleSingleGearWarning("fsWeights", text)
end

local function hideGearFrame(frameName)
	pcall(function()
		local screen = player:FindFirstChild("PlayerGui") and player.PlayerGui:FindFirstChild("ScreenGui")
		local frame = screen and screen:FindFirstChild(frameName)
		if frame and frame.Visible then
			frame.Visible = false
		end
	end)
end

function App:CanHoldSingleGear(flagKey)
	if self.flags.monster == true or self.currentMobTier ~= nil then
		return false, "paused for combat"
	end
	if self.flags.quests or self.flags.sideQuests then
		if flagKey == "btWeights" then
			local inBT = (self.bt and self.bt.ownerKey == "quests")
			if not inBT then return false, "paused for quests" end
		elseif flagKey == "fsWeights" then
			local c = player.Character
			if not (c and c:FindFirstChild("Fist Training2")) then
				return false, "paused for quests"
			end
		end
	end
	if self.flags.train then
		local eff = self:EffectiveTrainingFlags()
		if flagKey == "btWeights" then
			if (eff.FistStrength or eff.PsychicPower) and self.zoneSlotStat ~= "BodyToughness" then
				return false, "paused for " .. tostring(self.zoneSlotStat or "FS/PP")
			end
		elseif flagKey == "fsWeights" then
			if (eff.BodyToughness or eff.PsychicPower) and self.zoneSlotStat ~= "FistStrength" then
				return false, "paused for " .. tostring(self.zoneSlotStat or "BT/PP")
			end
		end
	end
	return true, nil
end

-- Selects the best BT chain for the current context:
--   - If standing inside a specific BT pool without zone relocation/adaptive BT,
--     choose the highest chain valid in THAT pool (higher pools require more BT).
--   - Otherwise (when relocating/adaptive or outside pools), evaluate all
--     (chain, pool) pairs and choose the chain yielding the highest valid BT gain
--     (respecting survivability observations when adaptiveBT is ON).
function App:SelectBestBTChain(btStat, mq, maxTier, failBounds)
	local list = self:GetBTWeightTable()
	local zones = self:GetBTZones()
	local _, h, r = self:Character()
	local isZoneManaged = (self.flags.train and (self.flags.relocateZone or self.flags.adaptiveBT))
		or (self.bt and self.bt.ownerKey == "quests")

	local occupiedZone = nil
	if r and zones then
		for _, z in ipairs(zones) do
			if z.part and z.part.Parent and insidePart(r, z.part) then
				occupiedZone = z
			end
		end
	end

	local function isChainBlocked(tier)
		local fb = failBounds and failBounds[tier]
		if not (fb and fb.fromServer) then return false end
		return btStat < (fb.req or math.huge)
	end

	if occupiedZone and not isZoneManaged then
		local best, nextReq = 0, nil
		for tier = 1, math.min(maxTier, #list) do
			local entry = list[tier]
			if type(entry) == "table" and tonumber(entry.AreaStartBT) then
				local reqGrowth = tonumber(entry.ReqGrowth) or 2.65
				local reqBT = tonumber(entry.AreaStartBT) * (reqGrowth ^ math.max(0, (occupiedZone.tier or 1) - 1))
				if btStat >= reqBT and not isChainBlocked(tier) then
					best = tier
				elseif not nextReq then
					nextReq = reqBT
				end
			end
		end
		return best, nextReq, occupiedZone.label
	end

	local bestChain, bestGive = 0, 0
	for _, z in ipairs(zones or {}) do
		local baseG = z.baseGive or z.give or 0
		if z.part and z.part.Parent and mq >= (z.mq or 0) and btStat >= (z.damage * 2) then
			if baseG > bestGive then
				bestGive = baseG
			end
		end
	end

	local nextReq = nil
	for tier = 1, math.min(maxTier, #list) do
		local entry = list[tier]
		if type(entry) == "table" and tonumber(entry.AreaStartBT) then
			local startBT = tonumber(entry.AreaStartBT)
			local reqGrowth = tonumber(entry.ReqGrowth) or 2.65
			local giveMulti = tonumber(entry.GiveMulti) or 0
			local giveGrowth = tonumber(entry.GiveGrowth) or 2
			local tierBlocked = isChainBlocked(tier)
			local chainMaxGive = 0
			local anyPoolUnlocked = false
			for i, z in ipairs(zones or {}) do
				if z.part and z.part.Parent and mq >= (z.mq or 0) then
					local reqBT = startBT * (reqGrowth ^ (i - 1))
					if btStat >= reqBT then
						anyPoolUnlocked = true
						local okSurvive = true
						if self.flags.adaptiveBT and self.flags.train and h and h.MaxHealth > 0 then
							local obs = self.bt and self.bt.obs and self.bt.obs[btObsKey(z.key, tier)]
							if obs and not obs.zeroDamage and (obs.rawMaxHit or 0) > 0 then
								local eval = evaluateBTZone(z, btStat, mq, h.Health, h.MaxHealth, obs, self.config.btReservePct, self.bt.regenPerSec, nil)
								okSurvive = eval.survivable
							end
						end
						if okSurvive then
							local g = giveMulti * (giveGrowth ^ (i - 1))
							if g > chainMaxGive then
								chainMaxGive = g
							end
						end
					end
				end
			end
			if not tierBlocked and anyPoolUnlocked and chainMaxGive >= bestGive then
				bestGive = chainMaxGive
				bestChain = tier
			elseif not nextReq and not anyPoolUnlocked then
				nextReq = startBT
			end
		end
	end
	return bestChain, nextReq, nil
end

function App:SingleGearStep(flagKey, key, token)
	local spec = SINGLE_GEAR_SPEC[flagKey]
	local st = self[spec.stateKey]
	local c, h = self:Character()
	if not (c and h) then return end

	if not self.flags[flagKey] then
		self:UnequipSingleGear(flagKey)
		self:Pause(key, token, 0.8)
		return
	end

	local mq = self:MainQuestNo()
	local gateMq = spec.defaultMq
	if StorageOK and type(Storage.Unlocked_INFO) == "table" and type(Storage.Unlocked_INFO[spec.unlockKey]) == "table" then
		gateMq = tonumber(Storage.Unlocked_INFO[spec.unlockKey].QuestNo) or gateMq
	end
	if not self:HasOwnedTool(spec.toolName) then
		local msg = mq < gateMq
			and ("needs Main Quest " .. tostring(gateMq))
			or ("waiting for " .. spec.toolName .. " tool")
		self:Note(key, msg)
		self:Pause(key, token, 2.0)
		return
	end

	local canHold, pauseReason = self:CanHoldSingleGear(flagKey)
	if not canHold then
		st.pending = nil
		self:Note(key, pauseReason)
		self:Pause(key, token, 0.25)
		return
	end

	-- Server drops BTWeight / Fist Training2 tiers whenever the Tool is not held.
	local bp = player:FindFirstChildOfClass("Backpack")
	local heldTool = c:FindFirstChild(spec.toolName)
	if not heldTool then
		-- Wait briefly if mid-Move teleport before equipping tool
		if self.move then
			self:Pause(key, token, 0.1)
			return
		end
		local wantTool = bp and bp:FindFirstChild(spec.toolName)
		if wantTool then
			pcall(function() h:EquipTool(wantTool) end)
			task.wait(0.08)
			hideGearFrame(spec.frameName)
			c, h = self:Character()
			heldTool = c and c:FindFirstChild(spec.toolName)
		end
		if not heldTool then
			self:Note(key, "equipping " .. spec.toolName .. " tool...")
			self:Pause(key, token, 0.2)
			return
		end
	else
		hideGearFrame(spec.frameName)
	end

	local statVal = self:GetStat(spec.statName)
	local catalog, maxTier = self:GetSingleGearCatalog(flagKey)
	local eq = tonumber(Plr[spec.eqKey])
	local hasModel = (not spec.modelKey) or (c:FindFirstChild(spec.modelKey) ~= nil)

	-- 1) Finish in-flight request via server ack or timeout (never block known tiers on timeout).
	local pending = st.pending
	if pending then
		local acked = (Plr[spec.ackKey] or 0) > pending.ackSeq
		local elapsed = os.clock() - pending.sentAt
		if not acked and elapsed < 1.6 then
			self:Note(key, ("waiting for %s%d ack..."):format(spec.prefix, pending.tier))
			self:Pause(key, token, 0.15)
			return
		end
		st.pending = nil
		local sent = pending.tier
		if sent == 0 then
			if acked then st.tier = 0 end
			self:Note(key, acked and (spec.noun .. " unequipped") or "unequip timed out")
			self:Pause(key, token, 0.6)
			return
		end
		if acked then
			local confirmedTier = tonumber(Plr[spec.eqKey]) or sent
			st.tier = confirmedTier
			st.working = confirmedTier
			st.restoreTarget = nil
			for ft in pairs(st.failBounds) do
				if ft <= confirmedTier then st.failBounds[ft] = nil end
			end
			self:Confirmed(key, ("%s%d equipped"):format(spec.prefix, confirmedTier))
		elseif not catalog[sent] and not st.failBounds[sent] then
			-- Only probe-lock unknown tiers lacking a static/live catalog row
			st.failBounds[sent] = { req = math.max(statVal * 1.10, statVal + 100), atStat = statVal, fromServer = false }
		end
		self:Pause(key, token, 0.35)
		return
	end

	-- 2) Select highest valid tier for current stats and training context.
	local best, nextReq, zoneContext = 0, nil, nil
	if flagKey == "btWeights" then
		best, nextReq, zoneContext = self:SelectBestBTChain(statVal, mq, maxTier, st.failBounds)
	else
		for tier = 1, maxTier do
			local entry = catalog[tier]
			local fb = st.failBounds[tier]
			local fbBlocked = fb ~= nil and fb.fromServer == true and statVal < (fb.req or math.huge)
			if entry then
				if statVal >= (entry.req or 0) and mq >= (entry.mq or 0) and not fbBlocked then
					best = tier
				elseif not nextReq and statVal < (entry.req or 0) then
					nextReq = entry.req
				end
			elseif not (fb ~= nil and statVal < (fb.req or math.huge)) then
				best = tier
				break
			end
		end
		local nt = (best < maxTier) and (best + 1) or nil
		if not nextReq and nt then
			nextReq = (catalog[nt] and catalog[nt].req) or (st.failBounds[nt] and st.failBounds[nt].req)
		end
	end

	local nextTier = (best < maxTier) and (best + 1) or nil

	if best == 0 then
		if (eq and eq > 0) or (spec.modelKey and hasModel) then
			self:UnequipSingleGear(flagKey)
		else
			if nextReq then
				local ctx = zoneContext and (" in " .. zoneContext) or ""
				self:Note(key, ("needs %s %s/%s for %s1%s"):format(
					spec.statShort, formatShort(statVal), formatShort(nextReq), spec.prefix, ctx))
			else
				self:Note(key, ("no %s unlocked (%s %s)"):format(
					spec.noun, spec.statShort, formatShort(statVal)))
			end
		end
		self:Pause(key, token, 0.8)
		return
	end

	if eq == best and hasModel then
		st.tier = best
		st.working = best
		if flagKey == "fsWeights" and self.flags.train and self:EffectiveTrainingFlags().FistStrength then
			if os.clock() - (App.lastFistActivate or 0) >= 4 then
				App.lastFistActivate = os.clock()
				pcall(function() heldTool:Activate() end)
			end
		end
		if nextTier and nextReq then
			self:Note(key, ("%s%d locked | %s%d needs %s %s/%s"):format(
				spec.prefix, best, spec.prefix, nextTier, spec.statShort,
				formatShort(statVal), formatShort(nextReq)))
		else
			self:Note(key, ("max %s%d (%s %s)"):format(spec.prefix, best, spec.statShort, formatShort(statVal)))
		end
		self:Pause(key, token, 0.6)
		return
	end

	if self:PacedFire(spec.requestOp, best) then
		st.pending = {
			tier = best,
			sentAt = os.clock(),
			ackSeq = Plr[spec.ackKey] or 0,
		}
		self:Note(key, ("equipping %s%d (%s %s)..."):format(spec.prefix, best, spec.statShort, formatShort(statVal)))
	end
	self:Pause(key, token, 0.3)
end

function App:BTWeightStep(key, token)
	self:SingleGearStep("btWeights", key, token)
end

function App:FistWeightStep(key, token)
	self:SingleGearStep("fsWeights", key, token)
end

App:Job("btWeights", 0.35, function(self, key, token) self:BTWeightStep(key, token) end)
App:Job("fsWeights", 0.35, function(self, key, token) self:FistWeightStep(key, token) end)

-- =====================================================================
-- Feature: skill casting helper (internal to Auto Mob Farm & Main Quest)
-- =====================================================================
function App:SpamSkillsOnTarget(key, token, target, onlySelected, expectedTier)
	if not self:Valid(key, token) or Plr.inSafeZone then return false end
	if not validateLiveMob(target, expectedTier) then return false end
	local selected = App.castSet or {}
	local castedAny = false
	for _, skill in ipairs(SKILL_LIST) do
		if not self:Valid(key, token) then break end
		if not validateLiveMob(target, expectedTier) then break end
		if self:IsSkillUnlocked(skill) then
			local allowed = (not onlySelected) or selected[skill.label]
			if allowed then
				if self:CastSkill(key, token, skill, target, expectedTier) then
					castedAny = true
				end
			end
		end
	end
	return castedAny
end

-- Feature: no skill cooldown (pin the client debounce stamps each frame)
function App:NoCdStep(key, token)
	if not debounceTable then
		if os.clock() - debounceCheckedAt > 5 then
			debounceCheckedAt = os.clock()
			debounceTable = locateDebounceTable()
			if debounceTable then self:Confirmed("nocd", "cooldown table located") end
		end
	end
	if not debounceTable then
		self:Note(key, "scanning GC for the cooldown table...")
		self:Pause(key, token, 0.5)
		return
	end
	for k in pairs(debounceTable) do debounceTable[k] = 0 end
	self:Note(key, "skill cooldowns pinned (reversible)")
end

App:Job("nocd", 0.15, function(self, key, token) self:NoCdStep(key, token) end)

-- =====================================================================
-- Feature: unified Auto Mob Farm + Main Quest mob helper
-- On activation or death recovery, finds one valid living mob of the
-- selected type (unlimited range), teleports directly to that mob plus
-- Hover Height, anchors stationary, locks onto it, casts all selected
-- unlocked spells, immediately switches to the next living mob on kill,
-- detects newly spawned/respawned mobs, and claims Hunt Index sets.
-- =====================================================================
App.mobFarmBasePos = nil
App.mobFarmAnchor = nil
App.mobFarmAnchorRoot = nil
App.mobFarmTarget = nil
App.mobFarmPendingResume = false
App.mobFarmRespawnWaitUntil = 0
App.lastIndexClaimCheck = 0

function App:ReleaseMobFarmAnchor()
	local r = self.mobFarmAnchorRoot
	if r and r.Parent then
		pcall(function() r.Anchored = false end)
	end
	self.mobFarmAnchorRoot = nil
end

function App:HoldMobFarmAnchor(pos, aimPos)
	local _, _, r = self:Character()
	if not (r and pos) then return false end
	pcall(function()
		r.AssemblyLinearVelocity = Vector3.zero
		r.AssemblyAngularVelocity = Vector3.zero
		local rot = r.CFrame.Rotation
		if aimPos then
			local flat = Vector3.new(aimPos.X - pos.X, 0, aimPos.Z - pos.Z)
			if flat.Magnitude >= 0.05 then
				r.CFrame = CFrame.new(pos, Vector3.new(aimPos.X, pos.Y, aimPos.Z))
			else
				r.CFrame = CFrame.new(pos) * rot
			end
		else
			r.CFrame = CFrame.new(pos) * rot
		end
		r.Anchored = true
	end)
	self.mobFarmAnchor = pos
	self.mobFarmAnchorRoot = r
	return true
end

function App:UpdateMobFarmHoverHeight()
	if self.flags.monster and self.mobFarmBasePos then
		local hover = tonumber(self.config.mobHoverHeight) or 10
		local pos = self.mobFarmBasePos + Vector3.new(0, hover, 0)
		local aimPos = self.mobFarmTarget and self.mobFarmTarget.position or nil
		self:HoldMobFarmAnchor(pos, aimPos)
	end
end

-- Used by Main Quest kill objectives (M1..M10).
function App:AttackMob(key, token, best, useSpells)
	local okMob, _, startPos = validateLiveMob(best, best and best.tier)
	if not okMob then return false end
	App.currentMobTier = best.tier
	if best.distance > 6 then
		self:Note(key, ("%s @ %.0f studs — closing in"):format(best.model.Name, best.distance))
		if not self:Move(key, token, startPos, 3) then
			self:EndSoulAttack()
			App.currentMobTier = nil
			return false
		end
		if not self:Grounded(key, token) then
			self:EndSoulAttack()
			App.currentMobTier = nil
			return false
		end
	end
	local died = false
	local attackDeadline = os.clock() + 4
	while os.clock() < attackDeadline do
		if not self:Valid(key, token) then self:EndSoulAttack() App.currentMobTier = nil return false end
		local alive, _, targetPos = validateLiveMob(best, best.tier)
		if not alive then died = true break end
		if useSpells then
			self:SpamSkillsOnTarget(key, token, best, false, best.tier)
		else
			self:AimAtTarget(targetPos)
			App.castSide = not App.castSide
			self:GuardedFire(key, token, "Skill_Punch", App.castSide and "Right" or "Left")
		end
		task.wait(self.config.punchInterval)
		if self.move or not self.flags[key] then self:EndSoulAttack() App.currentMobTier = nil return false end
	end
	if self.soulAttackTarget == best.model then
		self:EndSoulAttack()
	end
	if died then
		invalidateMob(best.model)
		self:Confirmed("mob", "server downed a " .. tostring(best.model.Name))
	end
	App.currentMobTier = nil
	return died
end

-- Unlimited-range target acquisition strictly for the single selected mob tier.
function App:AcquireMobFarmTarget(targetTier, force)
	local now = os.clock()
	local backoff = targetTier and App.mobBackoff[targetTier]
	if backoff and backoff > now then
		self:EndSoulAttack()
		self.mobFarmTarget = nil
		return nil
	end
	-- Keep current locked target while alive & still matching targetTier.
	local cur = self.mobFarmTarget
	if cur then
		local okCur = validateLiveMob(cur, targetTier)
		if okCur then
			return cur
		end
		if self.soulAttackTarget == cur.model then
			self:EndSoulAttack()
		end
		if not validateLiveMob(cur, nil) and cur.model then
			invalidateMob(cur.model)
			local mt = targetTier and MOB_BY_TIER[targetTier]
			if cur.tier == targetTier and mt then
				self:Confirmed("monster", "killed " .. mt.name)
			end
		end
	end
	-- Acquire closest living mob of targetTier anywhere in workspace.Monsters (unlimited range).
	local best = self:FindLiveMob(targetTier, self.mobFarmAnchor, force)
	if best and self.soulAttackTarget and self.soulAttackTarget ~= best.model then
		self:EndSoulAttack()
	end
	self.mobFarmTarget = best
	return best
end

function App:MobStep(key, token)
	local now = os.clock()
	if now - (self.lastIndexClaimCheck or 0) >= 5 then
		self.lastIndexClaimCheck = now
		local claimable = self:ClaimableSets()
		for _, setId in ipairs(claimable) do
			if self:GuardedFire(key, token, "Claim_SetItem_Reward", setId) then
				self:Note(key, "claiming completed index set " .. tostring(setId))
				if not self:Pause(key, token, 0.8) then return end
			end
		end
	end

	local targetTier = self.selectedMobTier
	local mt = targetTier and MOB_BY_TIER[targetTier]
	if not mt then
		self:EndSoulAttack()
		self:ReleaseMobFarmAnchor()
		self:Note(key, "select a target mob first")
		self:Pause(key, token, 0.4)
		return
	end

	local c, h, r = self:Character()
	if not (c and h and r) then
		self:Note(key, "waiting for character")
		self:Pause(key, token, 0.3)
		return
	end

	if now < (self.mobFarmRespawnWaitUntil or 0) then
		self:Note(key, "respawned — settling before teleport...")
		self:Pause(key, token, 0.1)
		return
	end

	local backoff = App.mobBackoff[targetTier]
	if backoff and backoff > now then
		self:EndSoulAttack()
		self:Note(key, ("%s too strong — backing off"):format(mt.name))
		self:Pause(key, token, 0.35)
		return
	end

	-- On start, target change, or death recovery: move into spawn zone if needed
	-- (SPTS only spawns mobs around players inside MonsterSpawns.<tier>), then
	-- teleport directly to ONE valid living mob matching targetTier.
	if not self.mobFarmAnchor then
		local firstTarget = self:FindLiveMob(targetTier, nil, true)
		if not firstTarget then
			self:EndSoulAttack()
			local spawnPos = self:MobGroupPosition(targetTier)
			if spawnPos and (r.Position - spawnPos).Magnitude > 60 then
				self:Note(key, ("moving to %s spawn to trigger mobs..."):format(mt.name))
				if not self:Move(key, token, spawnPos, 4) then return end
			else
				self:Note(key, ("waiting for %s to spawn..."):format(mt.name))
			end
			self:Pause(key, token, 0.35)
			return
		end
		local okFirst, _, basePos = validateLiveMob(firstTarget, targetTier)
		if not okFirst then return end
		local hover = tonumber(self.config.mobHoverHeight) or 10
		local pos = basePos + Vector3.new(0, hover, 0)
		self:Note(key, ("teleporting to %s..."):format(mt.name))
		if not self:Move(key, token, pos, 0) then return end
		self.mobFarmBasePos = basePos
		self.mobFarmTarget = firstTarget
		self:HoldMobFarmAnchor(pos, basePos)
		if self.mobFarmPendingResume then
			self.mobFarmPendingResume = false
			self:Confirmed("monster", "resumed on " .. mt.name .. " after death")
			pcall(function()
				if App._window then
					App._window:Notify("Auto Mob Farm resumed after death", 2)
				end
			end)
		end
	elseif self.mobFarmAnchorRoot ~= r or not r.Anchored or (r.Position - self.mobFarmAnchor).Magnitude > 6 then
		local aimPos = self.mobFarmTarget and self.mobFarmTarget.position or nil
		self:HoldMobFarmAnchor(self.mobFarmAnchor, aimPos)
	end

	if not self:HasSelectedUnlockedSpell() then
		self:EndSoulAttack()
		self:Note(key, "tick unlocked spells in Spells checklist")
		if not App.emptySpellHintAt or now - App.emptySpellHintAt > 20 then
			App.emptySpellHintAt = now
			pcall(function() App._window:Notify("Select unlocked spells in Combat -> Spells", 2.5) end)
		end
		self:Pause(key, token, 0.35)
		return
	end

	-- Close SoulAttack if user unchecked it while active.
	local soulSelected = false
	for _, skill in ipairs(SKILL_LIST) do
		if skill.key == "SoulAttack" and self:IsSkillUnlocked(skill) and (App.castSet or {})[skill.label] then
			soulSelected = true
			break
		end
	end
	if not soulSelected and self.soulAttackTarget then
		self:EndSoulAttack()
	end

	local target = self:AcquireMobFarmTarget(targetTier, false)
	if not target then
		self:EndSoulAttack()
		self:Note(key, ("waiting for %s respawn..."):format(mt.name))
		self:Pause(key, token, 0.15)
		return
	end

	local okTarget, _, targetPos = validateLiveMob(target, targetTier)
	if not okTarget then
		self:EndSoulAttack()
		if target.model then invalidateMob(target.model) end
		self.mobFarmTarget = nil
		return
	end

	App.currentMobTier = targetTier
	App.lastMobTier = targetTier
	App.lastMobAt = os.clock()
	local hover = tonumber(self.config.mobHoverHeight) or 10
	if not self.mobFarmBasePos or (targetPos - self.mobFarmBasePos).Magnitude > 12 then
		local nextAnchor = targetPos + Vector3.new(0, hover, 0)
		self.mobFarmBasePos = targetPos
		self:HoldMobFarmAnchor(nextAnchor, targetPos)
	else
		self:AimAtTarget(targetPos)
	end
	local castOk = self:SpamSkillsOnTarget(key, token, target, true, targetTier)
	if castOk then
		App.lastMobAt = os.clock()
	end
	local stillAlive = validateLiveMob(target, targetTier)
	App.currentMobTier = nil
	if not stillAlive then
		self:EndSoulAttack()
		invalidateMob(target.model)
		self.mobFarmTarget = nil
		self:Confirmed("monster", "killed " .. mt.name)
		self:Note(key, ("killed %s — switching target"):format(mt.name))
		return
	end
	local dist = self.mobFarmAnchor and (target.position - self.mobFarmAnchor).Magnitude or target.distance
	self:Note(key, ("locked %s (%.0f studs) | %s"):format(mt.name, dist, castOk and "casting" or "pacing"))
	self:Pause(key, token, self.config.castInterval)
end

App:Job("monster", 0.05, function(self, key, token) self:MobStep(key, token) end)

-- =====================================================================
-- Feature: quests (Main + Side top-to-bottom)
-- Side quests (Daily + Weekly):
--   1. Collect every completed reward first (top-to-bottom layoutIndex).
--   2. Pick the FIRST incomplete quest from the top, train its stat in
--      the best unlocked zone (MS+JF always together, in place, no move).
-- Main quest:
--   1. When ready (Done or No == 0), teleport to Sath, talk + instant skip.
--   2. Read Req goals (Quest_INFO or GUI fallback):
--      - stat goal   -> train in best zone (MS+JF together in place)
--      - mob M<n>    -> teleport & farm mob tier with spell spam
--      - player kill -> NEVER chase players; keep training stat instead
-- =====================================================================
local QUEST_COOL = 0
local STAT_NAMES_SET = {
	FistStrength = true, BodyToughness = true, PsychicPower = true,
	MovementSpeed = true, JumpForce = true,
}

-- Returns sorted list of Daily/Weekly quests ordered top-to-bottom (layoutIndex).
function App:SortedSideQuests(kind)
	local out = {}
	if not StorageOK or type(Storage.DailyandWeekliQuest_INFO) ~= "table" then return out end
	local bucket = (kind == "daily") and "DailyQuest" or "WeeklyQuest"
	local verb = (kind == "daily") and "DLQ" or "WLQ"
	local qdata = Plr.quest and Plr.quest[bucket]
	local screen = player:FindFirstChild("PlayerGui") and player.PlayerGui:FindFirstChild("ScreenGui")
	local guiFrame = screen and screen:FindFirstChild((kind == "daily") and "DailyQuestFrame" or "WeeklyQuestFrame")
	for abbr, family in pairs(Storage.DailyandWeekliQuest_INFO) do
		local quests = type(family) == "table" and family[bucket]
		local statName = STAT_OF_ABBR[abbr]
		local isSupported = (statName ~= nil) or (abbr == "AL") or (abbr == "MK")
		if type(quests) == "table" and isSupported then
			for questId, info in pairs(quests) do
				if type(info) == "table" and tonumber(info.req) then
					local idx = tonumber(info.layoutIndex) or 99
					local entry = type(qdata) == "table" and qdata[questId] or nil
					local claimed = (type(entry) == "table" and entry.Claim == true) or false
					local progress = (type(entry) == "table" and tonumber(entry.Progress)) or nil
					local reqOverride = nil
					if guiFrame then
						local row = guiFrame:FindFirstChild("MaxFrame" .. tostring(idx))
						local btn = row and row:FindFirstChild("ClaimBtn")
						if btn and btn.Text == "Done" then claimed = true end
						if row then
							local progLbl = row:FindFirstChild("ProgTxt")
							if progLbl and type(progLbl.Text) == "string" then
								local curStr, tgtStr = progLbl.Text:match("^%s*([%d%.,%a]+)%s*/%s*([%d%.,%a]+)")
								if not progress and curStr then
									progress = parseAbbreviated(curStr)
								end
								if tgtStr then
									local liveReq = parseAbbreviated(tgtStr)
									if liveReq and liveReq > 0 then reqOverride = liveReq end
								end
							end
						end
					end
					if not progress then
						progress = statName and self:GetStat(statName) or 0
					end
					out[#out + 1] = {
						id = questId, kind = kind, verb = verb,
						stat = statName, abbr = abbr,
						req = reqOverride or info.req, layoutIndex = idx,
						progress = progress, claimed = claimed,
					}
				end
			end
		end
	end
	table.sort(out, function(a, b)
		if a.layoutIndex ~= b.layoutIndex then return a.layoutIndex < b.layoutIndex end
		return tostring(a.id) < tostring(b.id)
	end)
	return out
end

function App:ClaimDueSideQuests(key, token)
	local claimedAny = false
	for _, kind in ipairs({ "daily", "weekly" }) do
		for _, q in ipairs(self:SortedSideQuests(kind)) do
			local attempt = questAttempts[q.id] or 0
			if not q.claimed and attempt < 3 and q.progress >= q.req then
				if self:GuardedFire(key, token, q.verb, q.id, "Claim") then
					questAttempts[q.id] = attempt + 1
					self:Confirmed("sideQuest", ("claimed %s %s"):format(kind, tostring(q.id)))
					self:Note("quests", ("claimed %s %s (%s >= %s)"):format(
						kind, tostring(q.id), formatShort(q.progress), formatShort(q.req)))
					claimedAny = true
					if not self:Pause(key, token, 0.8) then return claimedAny end
				end
			end
		end
	end
	return claimedAny
end

function App:NextIncompleteSideQuest()
	for _, kind in ipairs({ "daily", "weekly" }) do
		for _, q in ipairs(self:SortedSideQuests(kind)) do
			if not q.claimed and q.progress < q.req and q.abbr ~= "AL" then
				return q
			end
		end
	end
	return nil
end

function App:MainQuestTalk(key, token)
	local function ensureTalkReady()
		self:UnequipAllTools()
		local _, talkHum = self:Character()
		if talkHum and talkHum.WalkSpeed == 0 and not self.flags.speed then
			local curWs = Plr.serverWalkSpeed or (App._clientPlrData and tonumber(App._clientPlrData.WalkSpeed)) or 16
			if curWs > 0 then pcall(function() talkHum.WalkSpeed = curWs end) end
		end
	end
	ensureTalkReady()
	task.wait(0.05)
	local sath = workspace.Map
		and workspace.Map:FindFirstChild("QuestNPC")
		and workspace.Map.QuestNPC:FindFirstChild("Sathopian")
	local sathPart = RS:FindFirstChild("SathPart")
	local frontPos, npcPos = self:NpcFrontSpot(sath)
	if not npcPos and sathPart and sathPart:IsA("BasePart") then
		npcPos = sathPart.Position
		frontPos = npcPos + Vector3.new(-6, 0, 0)
	end
	if frontPos and npcPos then
		local _, _, root = self:Character()
		local distToNpc = root and (root.Position - npcPos).Magnitude or math.huge
		if distToNpc > 12 then
			self:Note(key, "teleporting in front of Sathopian")
			if not self:Move(key, token, frontPos, 2) then return false end
			if not self:Grounded(key, token) then return false end
		end
		self:AimAtTarget(npcPos)
	end

	local gui = player:FindFirstChild("PlayerGui")
	local screen = gui and gui:FindFirstChild("ScreenGui")
	local talkBtn = screen and screen:FindFirstChild("QuestTalkBtn")
	local msgFrame = screen and screen:FindFirstChild("QuestMsgFrame")
	if not (talkBtn and msgFrame) then
		return false
	end
	local npcValue = talkBtn:FindFirstChild("Npc")

	-- Wait for the game's proximity loop (PlayerScripts_LocalScript:8522) to show QuestTalkBtn for Sath.
	local waitBtnUntil = os.clock() + 3.5
	while os.clock() < waitBtnUntil do
		if not self:Valid(key, token) then return false end
		if talkBtn.Visible and (not npcValue or npcValue.Value == "Sath") then break end
		if msgFrame.Visible then break end
		ensureTalkReady()
		task.wait(0.1)
	end
	if not msgFrame.Visible and not (talkBtn.Visible and (not npcValue or npcValue.Value == "Sath")) then
		self:Note(key, "waiting for Sathopian talk button")
		QUEST_COOL = os.clock() + 3
		return false
	end

	local before = self:MainQuestNo()
	local beforeMq = Plr.quest and Plr.quest.MainQuest
	local wasDone = type(beforeMq) == "table" and beforeMq.Done == true
	local pageValue = msgFrame:FindFirstChild("Page")
	local btn = msgFrame:FindFirstChild("Btn")
	if not msgFrame.Visible then
		fireButtonSignal(talkBtn, "Activated")
	end

	-- Game runs Camera:Interpolate(..., 1) + wait(1) before Page >= 2.
	local waitMsgUntil = os.clock() + 3.5
	while os.clock() < waitMsgUntil do
		if not self:Valid(key, token) then return false end
		if pageValue and pageValue.Value >= 2 then break end
		task.wait(0.1)
	end

	if pageValue and btn and pageValue.Value >= 2 then
		local instant = self.flags.instantSkip ~= false
		if instant then
			pageValue.Value = 999
			fireButtonSignal(btn, "Activated")
		else
			local guard = 0
			while pageValue.Value >= 2 and pageValue.Value < 900 and guard < 40 do
				guard += 1
				fireButtonSignal(btn, "Activated")
				if not self:Pause(key, token, 0.35) then return false end
			end
		end
		self:GuardedFire(key, token, "QuestTalkEnd", npcValue and npcValue.Value or "Sath")
		self:Confirmed("quest", "dialogue finished" .. (instant and " (instant skip)" or " (paged)"))
	else
		self:Note(key, "Sathopian dialog did not open")
		QUEST_COOL = os.clock() + 4
		return false
	end

	local advanced = false
	local deadline = os.clock() + 6
	while os.clock() < deadline do
		if not self:Valid(key, token) then return false end
		if self:MainQuestNo() ~= before then advanced = true break end
		local mq = Plr.quest and Plr.quest.MainQuest
		if wasDone and type(mq) == "table" and mq.Done == false then
			advanced = true
			break
		end
		task.wait(0.2)
	end
	if advanced then
		QUEST_COOL = 0
		self:Confirmed("quest", ("main quest -> %d"):format(self:MainQuestNo()))
		return true
	end
	QUEST_COOL = os.clock() + 10
	return false
end

function App:ReadMainQuestGoal()
	local no = self:MainQuestNo()
	local mq = Plr.quest and Plr.quest.MainQuest
	if type(mq) == "table" and mq.Done == true then
		return { kind = "talk" }
	end
	if no == 0 then
		return { kind = "talk" }
	end
	local sorted = questInfoSorted()
	local info = sorted and (sorted[no + 1] or sorted[no])
	local statGoal, mobGoal, sawPlayerKill = nil, nil, false
	if info and type(info.Req) == "table" then
		for _, row in ipairs(info.Req) do
			if type(row) == "table" then
				local header = tostring(row.HeaderTxt or ""):lower()
				if header:find("player") or header:find("hero") or header:find("villain") or header:find("innocent") then
					sawPlayerKill = true
				end
				for k, v in pairs(row) do
					local amount = tonumber(v)
					if k ~= "HeaderTxt" and amount then
						if STAT_NAMES_SET[k] then
							if self:GetStat(k) < amount and not statGoal then
								statGoal = { kind = "stat", stat = k, req = amount }
							end
						elseif type(k) == "string" and k:match("^M%d+$") then
							local tier = tonumber(k:sub(2))
							local extra = Plr.quest and Plr.quest.ExtraQuest
							local kills = type(extra) == "table" and tonumber(extra[k]) or 0
							if tier and kills < amount and not mobGoal then
								mobGoal = { kind = "mob", tier = tier, req = amount, cur = kills }
							end
						elseif k == "HeroKilled" or k == "VillainKilled" or k == "InnocentKilled" then
							sawPlayerKill = true
						end
					end
				end
			end
		end
	end
	-- Live GUI fallback if Quest_INFO isn't synced yet
	if not statGoal and not mobGoal then
		local screen = player:FindFirstChild("PlayerGui") and player.PlayerGui:FindFirstChild("ScreenGui")
		local frame = screen and screen:FindFirstChild("MainQuestFrame")
		local visibleRows, claimableRows = 0, 0
		for idx = 1, 5 do
			local row = frame and frame:FindFirstChild("MaxFrame" .. idx)
			if row and row.Visible then
				visibleRows += 1
				local cb = row:FindFirstChild("ClaimBtn")
				if cb and cb.Visible then
					claimableRows += 1
				else
					local qt = row:FindFirstChild("QuestTxt")
					local txt = qt and tostring(qt.Text) or ""
					local lower = txt:lower()
					local mappedStat = QUESTTXT_TO_STAT[txt]
					if mappedStat and not statGoal then
						statGoal = { kind = "stat", stat = mappedStat, req = 0 }
					elseif lower:find("player") or lower:find("hero") or lower:find("villain") or lower:find("innocent") then
						sawPlayerKill = true
					end
				end
			end
		end
		if visibleRows > 0 and claimableRows == visibleRows then
			return { kind = "talk" }
		end
	end
	if statGoal then return statGoal end
	if mobGoal then return mobGoal end
	if sawPlayerKill then
		-- Never chase players: keep training fallback stat in best zone.
		return { kind = "stat", stat = self.config.questFallbackStat or "FistStrength + BodyToughness", req = 0, playerKillSkipped = true }
	end
	return { kind = "talk" }
end

function App:QuestStep(key, token)
	local runMain = self.flags.quests == true
	local runSide = self.flags.sideQuests == true
	self.questTrainingSA = false

	-- Always collect completed Daily/Weekly rewards when either quest mode runs.
	if runSide or runMain then
		self:ClaimDueSideQuests(key, token)
	end

	-- 1) Main quest priority
	if runMain then
		syncFromLiveClientData()
		local goal = self:ReadMainQuestGoal()
		if goal.kind ~= "stat" or (goal.stat ~= "BodyToughness" and goal.stat ~= "FistStrength + BodyToughness") then
			self:ResetBTTransientState("quests")
		end
		if goal.kind == "talk" then
			if self.questAutoFlight then self:StopGameFlight() end
			self:UnequipAllTools()
			if os.clock() >= QUEST_COOL then
				if self:MainQuestTalk(key, token) then return end
			end
		elseif goal.kind == "stat" then
			if goal.stat ~= "PsychicPower" and self.questAutoFlight then
				self:StopGameFlight()
			end
			local isSA = (goal.stat == "MovementSpeed" or goal.stat == "JumpForce")
			self.questTrainingSA = isSA
			local ok, info = self:TrainStatOnce(key, token, goal.stat, true, false)
			if ok then
				local tag = goal.playerKillSkipped and " (player-kill skipped)" or ""
				self:Note(key, ("Main Q%d: %s%s"):format(self:MainQuestNo(), tostring(info), tag))
			end
			self:Pause(key, token, 0.25)
			return
		elseif goal.kind == "mob" then
			if self.questAutoFlight then self:StopGameFlight() end
			local best = self:FindLiveMob(goal.tier, nil, true)
			if best then
				self:Note(key, ("Main Q%d: farming M%d (%d/%d)"):format(
					self:MainQuestNo(), goal.tier, goal.cur or 0, goal.req or 0))
				self:AttackMob(key, token, best, true)
				return
			else
				local spawnPos = self:MobGroupPosition(goal.tier)
				local _, _, root = self:Character()
				if spawnPos and root and (root.Position - spawnPos).Magnitude > 60 then
					self:Note(key, ("Main Q%d: moving to M%d spawn..."):format(self:MainQuestNo(), goal.tier))
					if not self:Move(key, token, spawnPos, 4) then return end
				else
					self:Note(key, ("Main Q%d: waiting for M%d spawn"):format(self:MainQuestNo(), goal.tier))
				end
				self:Pause(key, token, 0.5)
				return
			end
		end
	end

	-- 2) Side quests (Daily + Weekly) top-to-bottom
	if runSide then
		local q = self:NextIncompleteSideQuest()
		if q then
			if q.abbr == "MK" then
				if self.questAutoFlight then self:StopGameFlight() end
				self:ResetBTTransientState("quests")
				local mkTier = self.selectedMobTier or 1
				local best = self:FindLiveMob(mkTier, nil, true) or self:NearestLiveMob(nil, true)
				if best then
					self:Note(key, ("Side %s #%d (MK): %s (%s/%s)"):format(
						q.kind, q.layoutIndex, best.model.Name, formatShort(q.progress), formatShort(q.req)))
					self:AttackMob(key, token, best, true)
					return
				else
					local spawnPos = self:MobGroupPosition(mkTier)
					local _, _, root = self:Character()
					if spawnPos and root and (root.Position - spawnPos).Magnitude > 60 then
						self:Note(key, ("Side %s #%d (MK): moving to mob spawn..."):format(q.kind, q.layoutIndex))
						if not self:Move(key, token, spawnPos, 4) then return end
					end
					self:Pause(key, token, 0.5)
					return
				end
			end
			if q.stat ~= "BodyToughness" then
				self:ResetBTTransientState("quests")
			end
			if q.stat ~= "PsychicPower" and self.questAutoFlight then
				self:StopGameFlight()
			end
			local isSA = (q.stat == "MovementSpeed" or q.stat == "JumpForce")
			self.questTrainingSA = isSA
			local ok, info = self:TrainStatOnce(key, token, q.stat, true, true)
			if ok then
				self:Note(key, ("Side %s #%d (%s): %s (%s/%s)"):format(
					q.kind, q.layoutIndex, q.id, tostring(info), formatShort(q.progress), formatShort(q.req)))
			end
			self:Pause(key, token, 0.25)
			return
		end
		if self.questAutoFlight then self:StopGameFlight() end
		self:ResetBTTransientState("quests")
		self:Note(key, "all Daily/Weekly quests done & claimed")
	end

	self:Pause(key, token, 0.5)
end

App:Job("quests", 0.35, function(self, key, token) self:QuestStep(key, token) end)
App:Job("sideQuests", 0.35, function(self, key, token)
	-- Side quest work is coordinated inside QuestStep so movement stays single-owner.
	if self.flags.quests then
		self:Note(key, "handled sequentially with Main quest")
		self:Pause(key, token, 1.0)
		return
	end
	self:QuestStep(key, token)
end)

-- =====================================================================
-- Feature: auto equip best (server ranks gear; we only send the opcode)
-- =====================================================================
local lastEquipBest = 0

function App:EquipBestStep(key, token)
	if os.clock() - lastEquipBest < self.config.equipBestInterval then
		self:Note(key, ("equip-best cadence (%.0f s left)"):format(
			self.config.equipBestInterval - (os.clock() - lastEquipBest)))
		self:Pause(key, token, 0.5)
		return
	end
	lastEquipBest = os.clock()
	if self:GuardedFire(key, token, "InvRequest", "EquipBestEquipment_Request") then
		self:Note(key, "server ranked and equipped the best gear")
	end
	self:Pause(key, token, 1)
end

App:Job("equipBest", 1.0, function(self, key, token) self:EquipBestStep(key, token) end)

-- =====================================================================
-- Input (panic), idle keeper, camera FOV, fullbright
-- =====================================================================
App:Connect(UserInputService.InputBegan, function(input, gameProcessed)
	if gameProcessed then return end
	if not App.alive then return end
	if input.KeyCode == Enum.KeyCode.P then
		App:StopAll()
	end
end)

App:Connect(player.Idled, function()
	local vu = game:GetService("VirtualUser")
	pcall(function()
		vu:CaptureController()
		vu:ClickButton2(Vector2.new(0, 0))
	end)
end)

App:Connect(Players.PlayerRemoving, function(leavingPlayer)
	if leavingPlayer == player and App.alive then
		App:SaveState(true)
	end
end)

pcall(function()
	App:Connect(player.OnTeleport, function()
		if App.alive then
			App:SaveState(true)
		end
	end)
end)

local fovCamera = nil
App:Connect(RunService.Heartbeat, function()
	if not App.alive then return end
	if App.flags.fov then
		local camera = workspace.CurrentCamera
		if camera then
			if fovCamera ~= camera then
				if fovCamera then fovCamera.FieldOfView = App.savedFov end
				fovCamera = camera
				App.savedFov = camera.FieldOfView
			end
			camera.FieldOfView = App.config.fovValue
		end
	elseif fovCamera then
		fovCamera.FieldOfView = App.savedFov
		fovCamera = nil
	end
	if App.flags.fullbright then
		if not App.lightSnapshot then
			App.lightSnapshot = {
				Brightness = Lighting.Brightness, ClockTime = Lighting.ClockTime,
				Ambient = Lighting.Ambient, OutdoorAmbient = Lighting.OutdoorAmbient,
			}
		end
		Lighting.Brightness = 2
		Lighting.ClockTime = 14
		Lighting.Ambient = Color3.fromRGB(160, 160, 160)
		Lighting.OutdoorAmbient = Color3.fromRGB(160, 160, 160)
	elseif App.lightSnapshot then
		for property, value in pairs(App.lightSnapshot) do
			pcall(function() Lighting[property] = value end)
		end
		App.lightSnapshot = nil
	end
end)

App:Connect(RunService.Stepped, function() if App.alive then App:ApplyCharacter() end end)

local function bindCharacterDeath(character)
	local h = character and character:WaitForChild("Humanoid", 10)
	if not h then return end
	h.Died:Once(function()
		App:Note("player", "died — pausing, waiting for respawn")
		App:ResetBTTransientState()
		if App.btWeight then App.btWeight.pending = nil end
		if App.fsWeight then App.fsWeight.pending = nil end
		Plr.equippedBTChain = 0
		Plr.btChainStartBT = 0
		Plr.equippedFSWeight = 0
		App:ReleaseMobFarmAnchor()
		App.mobFarmAnchor = nil
		App.mobFarmBasePos = nil
		App.mobFarmTarget = nil
		App:EndSoulAttack()
		App:CancelMove()
		if App.flags.monster then
			App.mobFarmPendingResume = true
			App:Note("monster", "died — finding new target after respawn")
		end
		if App.flags.deathReturn and App.returnSpot then
			App:Note("deathReturn", "return queued: " .. App.returnSpot.label)
		end
		App:RecordAntiSpamkillDeath(character)
	end)
end

if player.Character then
	task.spawn(bindCharacterDeath, player.Character)
end

App:Connect(player.CharacterAdded, function(character)
	if App.btWeight then App.btWeight.pending = nil end
	if App.fsWeight then App.fsWeight.pending = nil end
	Plr.equippedBTChain = 0
	Plr.btChainStartBT = 0
	Plr.equippedFSWeight = 0
	task.spawn(bindCharacterDeath, character)
	task.delay(0.5, function() App:BindCharacter() end)
	-- Auto Mob Farm death recovery: clear stale anchor so MobStep acquires a
	-- fresh valid living mob of the selected type, teleports directly to it,
	-- and resumes casting with the exact same configuration and spells.
	if App.flags.monster then
		App:ReleaseMobFarmAnchor()
		App.mobFarmAnchor = nil
		App.mobFarmBasePos = nil
		App.mobFarmTarget = nil
		App.mobFarmPendingResume = true
		App.mobFarmRespawnWaitUntil = os.clock() + 1.0
		App:Note("monster", "respawned — acquiring new target...")
	elseif App.flags.deathReturn and App.returnSpot then
		local spot = App.returnSpot
		task.spawn(function()
			local hrp = character:WaitForChild("HumanoidRootPart", 10)
			local respawnHum = character:WaitForChild("Humanoid", 10)
			if not (hrp and respawnHum) or respawnHum.Health <= 0 then return end
			-- Let the spawn pad settle before the warp.
			task.wait(1.2)
			if not (App.alive and App.ready and App.flags.deathReturn) then return end
			if respawnHum.Health <= 0 then return end
			local leaseKey = "deathReturn_move" -- ephemeral lease, toggle flag untouched
			for _ = 1, 6 do
				if not (App.alive and App.flags.deathReturn) then return end
				if respawnHum.Health <= 0 then return end
				local token = (App.generations[leaseKey] or 0) + 1
				App.generations[leaseKey] = token
				App.flags[leaseKey] = true -- Move() needs an armed flag
				local okCall, moved = pcall(function()
					return App:Move(leaseKey, token, spot.position, 2)
				end)
				App.flags[leaseKey] = nil
				if okCall and moved then
					App:Confirmed("deathReturn", "returned to " .. spot.label .. " after respawn")
					pcall(function()
						if App._window then
							App._window:Notify("Returned after death: " .. spot.label, 2.5)
						end
					end)
					return
				else
					-- Lease contention or teleport correction: re-arm shortly.
					App:Note("deathReturn", "return retry: " .. tostring(not okCall and moved or "not reached"))
				end
				task.wait(0.6)
			end
		end)
	end
end)

-- =====================================================================
-- UI (SmugLibV2)
-- =====================================================================
local win
local okWindow, windowErr = xpcall(function()
	win = Library:CreateWindow("💥 SPTS · SmugHub", {
		Width = 680, Height = 560,
		ConfigKey = SMUGLIB_CONFIG_KEY, ConfigAutoSave = true,
		ToggleKey = Enum.KeyCode.RightShift,
	})
	return win
end, function(err) return err end)
if not okWindow or not win then
	warn("[SPTS] window: " .. tostring(windowErr))
	App:Unload()
	return
end
App._window = win
win:SetOnClose(function() App:Unload() end)

App.loadingUI = true

local function setReturnSpot(label, position)
	App.returnSpot = { label = tostring(label), position = position }
	App:SaveState(true)
end

local function toggle(section, label, key, onChange, defaultValue)
	App.toggleOnChange[key] = onChange
	local control = section:Toggle(label, function(v)
		local on = v and true or false
		App.pendingFlags[key] = on
		if App.ready then
			App.flags[key] = on
			App.generations[key] = (App.generations[key] or 0) + 1
			if on then App:Note(key, "enabled") end
			if onChange then onChange(on) end
		end
		if not App.loadingUI then
			App:SaveState(true)
		end
	end, false)
	local initial = false
	if savedState and type(savedState.flags) == "table" and type(savedState.flags[key]) == "boolean" then
		initial = savedState.flags[key]
	elseif type(defaultValue) == "boolean" then
		initial = defaultValue
	else
		local okGet, val = pcall(function() return control:Get() end)
		if okGet and type(val) == "boolean" then
			initial = val
		end
	end
	App.pendingFlags[key] = initial
	App.flags[key] = false -- armed once App.ready becomes true
	App.controls[key] = control
	pcall(function() control:Set(initial) end)
	return control
end

local function slider(section, label, key, min, max, step, onChange)
	local initial = math.clamp(tonumber(App.config[key]) or min, min, max)
	if savedState and type(savedState.config) == "table" and isFiniteNumber(savedState.config[key]) then
		initial = math.clamp(savedState.config[key], min, max)
	end
	App.config[key] = initial
	local control = section:Slider(label, min, max, initial, function(v)
		local clamped = math.clamp(tonumber(v) or App.config[key], min, max)
		App.config[key] = clamped
		if onChange then onChange(clamped) end
		if not App.loadingUI then
			App:SaveState(false)
		end
	end, step or 1)
	if not (savedState and type(savedState.config) == "table" and isFiniteNumber(savedState.config[key])) then
		local okGet, val = pcall(function() return control:Get() end)
		if okGet and isFiniteNumber(val) then
			initial = math.clamp(val, min, max)
			App.config[key] = initial
		end
	end
	pcall(function() control:Set(initial) end)
	return control
end

local function bindPersistedDropdown(dropKey, dropdown, validMap)
	local saved = savedState and type(savedState.teleportDrops) == "table" and savedState.teleportDrops[dropKey] or nil
	if type(saved) == "string" then
		App.teleportDrops[dropKey] = saved
		if not validMap or validMap[saved] ~= nil then
			pcall(function() dropdown:Set(saved) end)
		end
	else
		local okGet, cur = pcall(function() return dropdown:Get() end)
		if okGet and type(cur) == "string" then
			App.teleportDrops[dropKey] = cur
		end
	end
end

function App:RestorePendingFlags()
	local restored = {}
	self._restoringFlags = true
	local okRestore, errRestore = pcall(function()
		for key, on in pairs(self.pendingFlags) do
			if on == true and self.controls[key] then
				self.flags[key] = true
				self.generations[key] = (self.generations[key] or 0) + 1
				self:Note(key, "restored ON")
				local cb = self.toggleOnChange[key]
				if cb then
					pcall(cb, true)
				end
				restored[#restored + 1] = key
			else
				self.flags[key] = false
			end
		end
	end)
	self._restoringFlags = false
	if not okRestore then error(errRestore) end
	table.sort(restored)
	return restored
end

-- Shared mob tier labels for Teleport -> Mob Groups and Combat -> Mobs.
local mobLabels, mobLabelToName, mobLabelToTier = {}, {}, {}
for _, mt in ipairs(MOB_TIERS) do
	local label = ("%s %s (%s)"):format(mt.tier, mt.name, mt.area)
	mobLabels[#mobLabels + 1] = label
	mobLabelToName[label] = mt.name
	mobLabelToTier[label] = mt.tier
end

-- ---------------- Farm tab ----------------
local trainTab = win:Folder("🏋️ Farm")

local trainSec = trainTab:Section("Stats")
local statOptions = { "FistStrength", "BodyToughness", "PsychicPower", SPEED_AGILITY_LABEL }
App.trainingSet = {}
local function normalizeTrainSelection(list)
	local set = {}
	for _, name in ipairs(list or {}) do
		if name == "MovementSpeed" or name == "JumpForce" then
			set[SPEED_AGILITY_LABEL] = true
		else
			set[name] = true
		end
	end
	return set
end
local trainChecklist = trainSec:Checklist("Stats to Train", statOptions, function(list)
	App.trainingSet = normalizeTrainSelection(list)
	if not App.loadingUI then App:SaveState(true) end
end)
do
	local restored = {}
	if savedState and type(savedState.trainingList) == "table" then
		restored = savedState.trainingList
	else
		pcall(function()
			for _, name in ipairs(trainChecklist.GetSelected() or {}) do
				restored[#restored + 1] = name
			end
		end)
	end
	App.trainingSet = normalizeTrainSelection(restored)
	pcall(function() trainChecklist:SetSelected(setToSortedArray(App.trainingSet)) end)
end
toggle(trainSec, "▶️ Auto Farm", "train", function(on)
	if not on then
		App:EmergencyEscapePushZone("train")
		App:ResetBTTransientState("train")
	end
end)
toggle(trainSec, "📍 Auto Best Zone (FS/BT/PP)", "relocateZone")
toggle(trainSec, "🛡️ Adaptive BT Push (Survivable)", "adaptiveBT", function(on)
	if not on then
		App:EmergencyEscapePushZone()
		App:ResetBTTransientState()
	end
end, true)
trainSec:Button("✅ Select All", function()
	pcall(function() trainChecklist:SetSelected(statOptions) end)
	App.trainingSet = normalizeTrainSelection(statOptions)
	App:SaveState(true)
	pcall(function() win:Notify("All stats selected", 1.8) end)
end)
trainSec:Button("🚫 Clear", function()
	pcall(function() trainChecklist:SetSelected({}) end)
	App.trainingSet = {}
	App:SaveState(true)
	pcall(function() win:Notify("Selection cleared", 1.8) end)
end)

local safetySec = trainTab:Section("Anti-Ban Protection")
toggle(safetySec, "🛡️ Anti-Spamkill Hop (AutoExec)", "antiSpamkill", function(on)
	App.spamkillDeaths = {}
	App._lastDeathCharacter = nil
	if on then
		if App._restoringFlags then
			App:Note("antiSpamkill", "restored ON — watching deaths (0/3 in 5m)")
			pcall(function()
				if win then win:Notify("Anti-Spamkill Protection restored ON (0/3 deaths in 5m)", 3) end
			end)
		else
			App:Note("antiSpamkill", "watching deaths (0/3 in 5m)")
			App:ShowAutoExecWarning()
		end
	else
		App:HideAutoExecWarning()
		App:Note("antiSpamkill", "off")
	end
end)

local weightSec = trainTab:Section("Weights & Chains")
toggle(weightSec, "🏋️ Auto Max Weight (MS+JF)", "weights", function(on)
	if not on then
		App:UnequipWeight()
	end
end)
toggle(weightSec, "⛓️ Auto Best BT Chains", "btWeights", function(on)
	if not on then
		App:UnequipBTWeight()
	end
end)
toggle(weightSec, "🥊 Auto Best FS Weights", "fsWeights", function(on)
	if not on then
		App:UnequipFSWeight()
	end
end)

local paceSec = trainTab:Section("Timing")
slider(paceSec, "MS Gap (s)", "strideInterval", 1.2, 8, 0.1)
slider(paceSec, "JF Gap (s)", "hopInterval", 0.5, 5, 0.1)
slider(paceSec, "Zone Rotate (s)", "zoneDwell", 4, 60, 1)
slider(paceSec, "BT Safe Reserve (%)", "btReservePct", 5, 50, 1)

-- ---------------- Upgrade tab ----------------
local upgradeTab = win:Folder("⬆️ Upgrade")
local upgradeSec = upgradeTab:Section("Multipliers")
local upgradeOptions = { "FS", "BT", "PP", "MS", "JF" }
local upgradeChecklist = upgradeSec:Checklist("Stats to Upgrade", upgradeOptions, function(list)
	App.upgradeSet = arrayToSet(list)
	if not App.loadingUI then App:SaveState(true) end
end)
do
	local restored = {}
	if savedState and type(savedState.upgradeList) == "table" then
		restored = savedState.upgradeList
	else
		pcall(function()
			for _, abbr in ipairs(upgradeChecklist.GetSelected() or {}) do
				restored[#restored + 1] = abbr
			end
		end)
	end
	App.upgradeSet = arrayToSet(restored)
	pcall(function() upgradeChecklist:SetSelected(setToSortedArray(App.upgradeSet)) end)
end
toggle(upgradeSec, "⬆️ Auto Upgrade", "upgrade")
upgradeSec:Button("✅ Select All", function()
	pcall(function() upgradeChecklist:SetSelected(upgradeOptions) end)
	App.upgradeSet = arrayToSet(upgradeOptions)
	App:SaveState(true)
	pcall(function() win:Notify("All multipliers selected", 1.8) end)
end)

local equipSec = upgradeTab:Section("Gear")
toggle(equipSec, "🗡️ Auto Equip Best", "equipBest")
slider(equipSec, "Equip Gap (s)", "equipBestInterval", 10, 120)

-- ---------------- Teleport tab (all known spots, one dropdown per stat) --
-- Every entry: {label, position}. Zones ordered weakest -> strongest give
-- (ascending), so the last entry is the best farming spot for that stat.
local DESTINATIONS = {
	FistStrength = {
		{ "Base gain (anywhere)", nil },
		{ "Training Area 2 (+10/stack, MQ 4)", Vector3.new(407, 260, 979) },
		{ "Training Area 3 (+100/stack, MQ 10)", Vector3.new(-2277, 1955, 1051) },
		{ "Training Area 4 (+2K/stack, needs FS 1B)", Vector3.new(1176, 4776, -2294) },
		{ "Training Area 5 (+68.9K/stack, needs FS 100B)", Vector3.new(1379, 9256, 1648) },
		{ "Training Area 6 (+1.28M/stack, needs FS 10T)", Vector3.new(-367, 15681, -10) },
		{ "Star FS Training 1 (same spot as TA 4)", Vector3.new(1176, 4776, -2294) },
		{ "Star FS Training 2 (same spot as TA 5)", Vector3.new(1379, 9256, 1648) },
		{ "Star FS Training 3 (same spot as TA 6)", Vector3.new(-367, 15681, -10) },
	},
	BodyToughness = {
		{ "Water (+5/cycle, needs DMG 50)", Vector3.new(367, 248, -445) },
		{ "Fire (+10/cycle, needs DMG 5K)", Vector3.new(356, 265, -494) },
		{ "Ice (+20/cycle, needs DMG 50K)", Vector3.new(1635, 257, 2247) },
		{ "Tornado (+50/cycle, needs DMG 500K)", Vector3.new(-2302, 1003, 1069) },
		{ "Lava (+100/cycle, needs DMG 5M)", Vector3.new(-2047, 710, -1880) },
		{ "Green Fire (+2K/cycle, needs DMG 500M)", Vector3.new(-251, 290, 979) },
		{ "Acid (+40K/cycle, needs DMG 50B)", Vector3.new(-279, 280, 991) },
		{ "Lava Part 2 (+800K/cycle, needs DMG 5T)", Vector3.new(-279, 280, 1006) },
	},
	PsychicPower = {
		{ "Base gain (anywhere, +10)", nil },
		{ "Training Area 3 (+100/cycle, needs PP 1M)", Vector3.new(-2535, 5489, -535) },
		{ "Training Area 4 (+16.1K/cycle, needs PP 1B)", Vector3.new(-2566, 5506, -442) },
		{ "Training Area 5 (+1.54M/cycle, needs PP 1T)", Vector3.new(-2588, 5528, -505) },
		{ "Training Area 6 (+100M/cycle, needs PP 1Qa)", Vector3.new(-2548, 5408, -491) },
		{ "Training Area 7 (+2B/cycle, needs PP 100Qa)", Vector3.new(-2568, 5523, -544) },
		{ "Training Area 8 (+40B/cycle, needs PP 4.3Qi)", Vector3.new(-2598, 5524, -453) },
		{ "Training Area 9 (+800B/cycle, needs PP 820Qi)", Vector3.new(-2610, 5560, -558) },
		{ "Training Area 10 (+64T/cycle, needs PP 29Sx)", Vector3.new(-2644, 5576, -431) },
		{ "Training Area 11 (+5.12Qa/cycle, needs PP 5.2Sp)", Vector3.new(-2639, 5559, -507) },
		{ "Training Area 12 (+409.6Qa/cycle, needs PP 660Sp)", Vector3.new(-2744, 5666, -534) },
		{ "Training Area 13 Stone Lotus (+122.9Qi, 94Oc)", Vector3.new(-1814, 5480, -683) },
		{ "Training Area 14 Floating Lantern (+36.9Sx, 63No)", Vector3.new(-2369, 5520, -1259) },
		{ "Training Area 15 Quiet Bell (+11.1Sp, 35Dc)", Vector3.new(-3145, 5560, -1066) },
		{ "Training Area 16 Sky Pine (+3.32Oc, 19Ud)", Vector3.new(-3366, 5600, -297) },
		{ "Training Area 17 Old Turtle (+995Oc, 7.2Dd)", Vector3.new(-2811, 5635, 279) },
		{ "Training Area 18 Pink Tree (+299No, 4.7Td)", Vector3.new(-2035, 5690, 86) },
	},
	MovementSpeed = {
		{ "AFK Run Pad 1 (needs MQ 2)", Vector3.new(-526, 251, 1450) },
		{ "AFK Run Pad 2 (needs MQ 2)", Vector3.new(-446, 251, 1450) },
		{ "AFK Run Pad 3 (needs MQ 2)", Vector3.new(-422, 251, 1450) },
		{ "AFK Run Pad 4 (needs MQ 2)", Vector3.new(-550, 251, 1450) },
		{ "AFK Run Pad 5 (needs MQ 2)", Vector3.new(-434, 251, 1450) },
		{ "AFK Run Pad 6 (needs MQ 2)", Vector3.new(-538, 251, 1450) },
	},
	JumpForce = {
		{ "AFK Jump Pad 1 (needs MQ 2)", Vector3.new(-545, 250, 1484) },
		{ "AFK Jump Pad 2 (needs MQ 2)", Vector3.new(-509, 250, 1484) },
		{ "AFK Jump Pad 3 (needs MQ 2)", Vector3.new(-527, 250, 1484) },
		{ "AFK Jump Pad 4 (needs MQ 2)", Vector3.new(-424, 250, 1484) },
		{ "AFK Jump Pad 5 (needs MQ 2)", Vector3.new(-460, 250, 1484) },
		{ "AFK Jump Pad 6 (needs MQ 2)", Vector3.new(-442, 250, 1484) },
	},
}

local tpTab = win:Folder("🌀 Teleport")
local deathSec = tpTab:Section("Return")
toggle(deathSec, "💀 Return After Death", "deathReturn")

for _, statName in ipairs({ "FistStrength", "BodyToughness", "PsychicPower",
	"MovementSpeed", "JumpForce" }) do
	local sec = tpTab:Section(statName)
	local list, labelToPos, validLabels = {}, {}, {}
	for _, entry in ipairs(DESTINATIONS[statName] or {}) do
		list[#list + 1] = entry[1]
		labelToPos[entry[1]] = entry[2]
		validLabels[entry[1]] = true
	end
	local dropKey = "tp_" .. statName
	local dropdown
	dropdown = sec:Dropdown("Go to", list, function(val)
		if type(val) == "string" then
			App.teleportDrops[dropKey] = val
			if not App.loadingUI then App:SaveState(true) end
		end
	end, list[1])
	bindPersistedDropdown(dropKey, dropdown, validLabels)
	if statName == "FistStrength" or statName == "BodyToughness" or statName == "PsychicPower" then
		sec:Button("⚡ Teleport to best unlocked", function()
			local best = App:BestZoneForStat(statName)
			if not best then
				pcall(function() win:Notify("No unlocked part zone yet (base gain works anywhere)", 2.5) end)
				return
			end
			local leaseKey = "tp_best_" .. statName
			local token = (App.generations[leaseKey] or 0) + 1
			App.generations[leaseKey] = token
			App.flags[leaseKey] = true
			task.spawn(function()
				local okCall, moved = pcall(function()
					return App:Move(leaseKey, token, best.part.Position, 2)
				end)
				App.flags[leaseKey] = nil
				if okCall and moved then
					App:Confirmed("teleport", statName .. " best -> " .. best.part.Name)
					setReturnSpot(statName .. " best (" .. best.part.Name .. ")", best.part.Position)
					pcall(function() win:Notify("Teleported to best " .. statName .. ": " .. best.part.Name, 2) end)
				else
					App:Note("teleport", "failed: " .. tostring(not okCall and moved or "not reached"))
					pcall(function() win:Notify("Teleport failed", 2.5) end)
				end
			end)
		end)
	end
	sec:Button("🌀 Teleport here", function()
		local label = dropdown and dropdown.Get()
		local position = label and labelToPos[label]
		if not position then
			pcall(function() win:Notify("Pick a concrete spot first", 2) end)
			return
		end
		local leaseKey = "tp_" .. statName
		local token = (App.generations[leaseKey] or 0) + 1
		App.generations[leaseKey] = token
		App.flags[leaseKey] = true -- Move() needs an armed flag
		task.spawn(function()
			local okCall, moved = pcall(function()
				return App:Move(leaseKey, token, position, 2)
			end)
			App.flags[leaseKey] = nil
			if okCall and moved then
				App:Confirmed("teleport", statName .. " -> " .. tostring(label))
				setReturnSpot(tostring(label), position)
				pcall(function() win:Notify("Teleported: " .. tostring(label), 2) end)
			else
				App:Note("teleport", "failed: " .. tostring(not okCall and moved or "not reached"))
				pcall(function() win:Notify("Teleport failed", 2.5) end)
			end
		end)
	end)
end

local mobTpSec = tpTab:Section("📍 Mob Groups")
local groupDrop = mobTpSec:Dropdown("Mob Group", mobLabels, function(val)
	if type(val) == "string" then
		App.teleportDrops.mobGroup = val
		if not App.loadingUI then App:SaveState(true) end
	end
end, mobLabels[1])
bindPersistedDropdown("mobGroup", groupDrop, mobLabelToTier)
local function teleportToMobSpot(leaseKey, label, targetPos)
	local token = (App.generations[leaseKey] or 0) + 1
	App.generations[leaseKey] = token
	App.flags[leaseKey] = true
	task.spawn(function()
		local okCall, moved = pcall(function()
			return App:Move(leaseKey, token, targetPos, 3)
		end)
		App.flags[leaseKey] = nil
		if okCall and moved then
			setReturnSpot(label, targetPos)
			App:Confirmed("teleport", label)
			pcall(function() win:Notify("Teleported: " .. label, 1.8) end)
		else
			App:Note("teleport", "failed: " .. tostring(not okCall and moved or "not reached"))
			pcall(function() win:Notify("Teleport failed", 2) end)
		end
	end)
end
mobTpSec:Button("📍 Teleport to Group", function()
	local label = groupDrop and groupDrop.Get()
	local tier = label and mobLabelToTier[label]
	if not tier then
		pcall(function() win:Notify("Select a mob group first", 2) end)
		return
	end
	local mob = App:FindLiveMob(tier, nil, true)
	if mob then
		teleportToMobSpot("tp_mobgrp", tostring(label), mob.position)
		return
	end
	local basePos = App:MobGroupPosition(tier)
	if not basePos then
		pcall(function() win:Notify("No live mob or spawn found for this group", 2) end)
		return
	end
	pcall(function() win:Notify("No live mob found — teleporting to group spawn", 2) end)
	teleportToMobSpot("tp_mobgrp", tostring(label) .. " (spawn)", basePos)
end)
mobTpSec:Button("🎯 Nearest Mob Group", function()
	local mob = App:NearestLiveMob(nil, true)
	if mob then
		local mt = MOB_BY_TIER[mob.tier]
		teleportToMobSpot("tp_nearest", mt and (mt.tier .. " " .. mt.name) or "Nearest", mob.position)
		return
	end
	local tier, basePos = App:NearestMobGroup()
	if not basePos then
		pcall(function() win:Notify("No mob group found", 2) end)
		return
	end
	local mt = MOB_BY_TIER[tier]
	pcall(function() win:Notify("No live mob found — teleporting to nearest spawn", 2) end)
	teleportToMobSpot("tp_nearest", mt and (mt.tier .. " " .. mt.name .. " (spawn)") or "Nearest", basePos)
end)

local npcTpSec = tpTab:Section("🧑 NPCs")
local npcByLabel = {}
local function buildNpcOptions()
	npcByLabel = {}
	local labels = {}
	for _, npc in ipairs(App:ScanNPCs()) do
		npcByLabel[npc.label] = npc
		labels[#labels + 1] = npc.label
	end
	return labels
end
local npcLabels = buildNpcOptions()
local npcDrop = npcTpSec:Dropdown("NPC", npcLabels, function(val)
	if type(val) == "string" then
		App.teleportDrops.npc = val
		if not App.loadingUI then App:SaveState(true) end
	end
end, npcLabels[1])
bindPersistedDropdown("npc", npcDrop, npcByLabel)
npcTpSec:Button("📍 Teleport to NPC", function()
	local label = npcDrop and npcDrop.Get()
	local npc = label and npcByLabel[label]
	if not npc then
		pcall(function() win:Notify("Select an NPC first", 2) end)
		return
	end
	local frontPos, npcPos = App:NpcFrontSpot(npc.model)
	frontPos = frontPos or npc.frontPosition
	npcPos = npcPos or npc.position
	if not frontPos then
		pcall(function() win:Notify("NPC position unavailable", 2) end)
		return
	end
	local leaseKey = "tp_npc"
	local token = (App.generations[leaseKey] or 0) + 1
	App.generations[leaseKey] = token
	App.flags[leaseKey] = true
	task.spawn(function()
		local okCall, moved = pcall(function()
			return App:Move(leaseKey, token, frontPos, 2)
		end)
		App.flags[leaseKey] = nil
		if okCall and moved then
			if npcPos then App:AimAtTarget(npcPos) end
			setReturnSpot(npc.name, frontPos)
			App:Confirmed("teleport", "NPC -> " .. npc.name)
			pcall(function() win:Notify("Teleported to " .. npc.name, 1.8) end)
		else
			App:Note("teleport", "failed: " .. tostring(not okCall and moved or "not reached"))
			pcall(function() win:Notify("Teleport failed", 2) end)
		end
	end)
end)
npcTpSec:Button("🔄 Refresh NPCs", function()
	local refreshed = buildNpcOptions()
	pcall(function() npcDrop:SetOptions(refreshed) end)
	local savedNpc = App.teleportDrops.npc
	if savedNpc and npcByLabel[savedNpc] then
		local prevLoading = App.loadingUI
		App.loadingUI = true
		pcall(function() npcDrop:Set(savedNpc) end)
		App.loadingUI = prevLoading
	end
	pcall(function() win:Notify(("Found %d NPCs"):format(#refreshed), 1.8) end)
end)

-- ---------------- Combat tab ----------------
local combatTab = win:Folder("⚔️ Combat")

local mobSec = combatTab:Section("Mobs")
local function applySelectedMob(label)
	local tier = label and mobLabelToTier[label]
	local name = label and mobLabelToName[label]
	if tier and name then
		local changed = (App.selectedMobTier ~= tier)
		App.selectedMobTier = tier
		App.selectedMobName = name
		App.selectedMobLabel = label
		if changed and App.flags.monster then
			App.generations.monster = (App.generations.monster or 0) + 1
			App:EndSoulAttack()
			App:ReleaseMobFarmAnchor()
			App.mobFarmBasePos = nil
			App.mobFarmAnchor = nil
			App.mobFarmTarget = nil
			App.mobFarmPendingResume = false
			App:Note("monster", "switching target -> " .. name)
		end
	end
end
local mobDrop = mobSec:Dropdown("Target Mob", mobLabels, function(val)
	applySelectedMob(val)
	if not App.loadingUI then App:SaveState(true) end
end, mobLabels[1])
do
	local initialMob = nil
	if savedState and type(savedState.selectedMobLabel) == "string" and mobLabelToTier[savedState.selectedMobLabel] then
		initialMob = savedState.selectedMobLabel
	else
		pcall(function()
			local cur = mobDrop and mobDrop.Get and mobDrop.Get()
			if cur and mobLabelToTier[cur] then initialMob = cur end
		end)
	end
	initialMob = initialMob or mobLabels[1]
	applySelectedMob(initialMob)
	pcall(function() mobDrop:Set(initialMob) end)
end

toggle(mobSec, "🩸 Auto Mob Farm", "monster", function(on)
	App.mobFarmPendingResume = false
	App.mobFarmRespawnWaitUntil = 0
	if on then
		App:EmergencyEscapePushZone()
		App:ResetBTTransientState()
		App:ReleaseMobFarmAnchor()
		App.mobFarmBasePos = nil
		App.mobFarmAnchor = nil
		App.mobFarmTarget = nil
		App:Note("monster", "starting (" .. tostring(App.selectedMobName or "?") .. ")...")
	else
		App:EndSoulAttack()
		App:ReleaseMobFarmAnchor()
		App.mobFarmBasePos = nil
		App.mobFarmAnchor = nil
		App.mobFarmTarget = nil
		App:Note("monster", "stopped")
	end
end)
slider(mobSec, "Hover Height", "mobHoverHeight", 0, 30, 1, function()
	App:UpdateMobFarmHoverHeight()
end)

local castSec = combatTab:Section("Spells")
App.castSet = {}
App.desiredCastSet = {}
App.unlockedSpellLabels = {}
local updatingSkillUI = false
local function syncCastSetFromDesired(unlockedMap)
	local active = {}
	for label, on in pairs(App.desiredCastSet) do
		if on == true and (not unlockedMap or unlockedMap[label]) then
			active[label] = true
		end
	end
	App.castSet = active
end
local castChecklist
castChecklist = castSec:Checklist("Unlocked Spells", {}, function(list)
	if updatingSkillUI then return end
	local picked = arrayToSet(list)
	local unlockedMap = {}
	for _, label in ipairs(App.unlockedSpellLabels or {}) do
		unlockedMap[label] = true
		if picked[label] then
			App.desiredCastSet[label] = true
		else
			App.desiredCastSet[label] = nil
		end
	end
	-- When no skill catalog is built yet, trust picked list directly.
	if #(App.unlockedSpellLabels or {}) == 0 then
		App.desiredCastSet = picked
		syncCastSetFromDesired(nil)
	else
		syncCastSetFromDesired(unlockedMap)
	end
	if not App.loadingUI then App:SaveState(true) end
end)
App.castChecklist = castChecklist
do
	local restored = {}
	if savedState and type(savedState.castList) == "table" then
		restored = savedState.castList
	else
		pcall(function()
			for _, label in ipairs(castChecklist.GetSelected() or {}) do
				restored[#restored + 1] = label
			end
		end)
	end
	App.desiredCastSet = arrayToSet(restored)
	syncCastSetFromDesired(nil)
end
castSec:Button("✅ Select All", function()
	local all = App.unlockedSpellLabels or {}
	for _, label in ipairs(all) do
		App.desiredCastSet[label] = true
	end
	local unlockedMap = arrayToSet(all)
	syncCastSetFromDesired(unlockedMap)
	updatingSkillUI = true
	pcall(function() castChecklist:SetSelected(all) end)
	updatingSkillUI = false
	App:SaveState(true)
	pcall(function() win:Notify("All unlocked spells selected", 1.8) end)
end)
castSec:Button("🚫 Clear", function()
	App.desiredCastSet = {}
	App.castSet = {}
	updatingSkillUI = true
	pcall(function() castChecklist:SetSelected({}) end)
	updatingSkillUI = false
	App:SaveState(true)
	pcall(function() win:Notify("Spell selection cleared", 1.8) end)
end)
toggle(castSec, "⏱️ No Cooldown", "nocd")
slider(castSec, "Cast Gap (s)", "castInterval", 0.05, 4, 0.05)

local skillOptionsBuilt = ""
local skillSelectedBuilt = ""
local function rebuildSkillOptions()
	local options, isUnlocked = {}, {}
	for _, skill in ipairs(SKILL_LIST) do
		if App:IsSkillUnlocked(skill) then
			options[#options + 1] = skill.label
			isUnlocked[skill.label] = true
		end
	end
	table.sort(options)
	App.unlockedSpellLabels = options
	local preserved = {}
	-- Never prune App.desiredCastSet here: stats/unlocks may still be replicating.
	for label, on in pairs(App.desiredCastSet) do
		if on == true and isUnlocked[label] then
			preserved[#preserved + 1] = label
		end
	end
	table.sort(preserved)
	syncCastSetFromDesired(isUnlocked)
	local fingerprint = table.concat(options, "|")
	local selFingerprint = table.concat(preserved, "|")
	if fingerprint ~= skillOptionsBuilt or selFingerprint ~= skillSelectedBuilt then
		skillOptionsBuilt = fingerprint
		skillSelectedBuilt = selFingerprint
		updatingSkillUI = true
		pcall(function() App.castChecklist:SetOptions(options) end)
		pcall(function() App.castChecklist:SetSelected(preserved) end)
		updatingSkillUI = false
	end
end
App.onSkillCatalogChanged = rebuildSkillOptions

-- ---------------- Quests tab ----------------
local questTab = win:Folder("📜 Quests")
local questSec = questTab:Section("Auto Quests")
toggle(questSec, "📜 Main Quest", "quests", function(on)
	if not on then
		App:EmergencyEscapePushZone("quests")
		App:ResetBTTransientState("quests")
		if not App.flags.sideQuests and App.questAutoFlight then
			App:StopGameFlight()
		end
	end
end)
toggle(questSec, "📋 Side Quests (Top → Down)", "sideQuests", function(on)
	if not on then
		App:EmergencyEscapePushZone("sideQuests")
		App:ResetBTTransientState("sideQuests")
		if not App.flags.quests and App.questAutoFlight then
			App:StopGameFlight()
		end
	end
end)
toggle(questSec, "⏩ Instant Skip", "instantSkip")
local fallbackStats = { "FistStrength + BodyToughness", "FistStrength", "BodyToughness", "PsychicPower" }
local FALLBACK_VALID = {
	["FistStrength + BodyToughness"] = true,
	FistStrength = true,
	BodyToughness = true,
	PsychicPower = true,
}
local questFallbackDrop = questSec:Dropdown("Kill-Player Fallback", fallbackStats, function(val)
	if val and FALLBACK_VALID[val] then
		App.config.questFallbackStat = val
		if not App.loadingUI then App:SaveState(true) end
	end
end, App.config.questFallbackStat)
do
	local initialFallback = nil
	if savedState and type(savedState.config) == "table" and FALLBACK_VALID[savedState.config.questFallbackStat] then
		initialFallback = savedState.config.questFallbackStat
	else
		local okGet, cur = pcall(function() return questFallbackDrop:Get() end)
		if okGet and FALLBACK_VALID[cur] then
			initialFallback = cur
		end
	end
	if initialFallback then
		App.config.questFallbackStat = initialFallback
		pcall(function() questFallbackDrop:Set(initialFallback) end)
	end
end

-- ---------------- Player tab ----------------
local playerTab = win:Folder("🧍 Player")
local movementSec = playerTab:Section("Movement")
toggle(movementSec, "🏃 Walk Speed", "speed")
slider(movementSec, "Speed Value", "speedValue", 16, 200)
toggle(movementSec, "🦘 Jump Power", "jump")
slider(movementSec, "Jump Value", "jumpValue", 20, 300)
toggle(movementSec, "👻 Noclip", "noclip")

local utilitySec = playerTab:Section("Visual")
toggle(utilitySec, "🔭 Custom FOV", "fov")
slider(utilitySec, "FOV Value", "fovValue", 30, 120)
toggle(utilitySec, "☀️ Fullbright", "fullbright")

-- ---------------- Status tab ----------------
local diagTab = win:Folder("⚙️ Status")
local diagSec = diagTab:Section("Live")

local diagControls = {}
for _, key in ipairs({ "train", "weights", "btWeights", "fsWeights", "upgrade", "monster", "nocd", "quests", "sideQuests", "equipBest", "deathReturn", "antiSpamkill" }) do
	diagControls[key] = diagSec:Label("")
end
local syncLabel = diagSec:Label("")
local btLabel = diagSec:Label("")
local statLabel = diagSec:Label("")
local lastLabel = diagSec:Label("")

local diagSec2 = diagTab:Section("Control")
diagSec2:Button("🛑 Stop All", function()
	App:StopAll()
	pcall(function() win:Notify("All automation OFF", 2) end)
end)
diagSec2:Button("📡 Refresh Quests", function()
	App:PacedFire("RequestQuestInfo")
end)
diagSec2:Button("💾 Save Config", function()
	App:SaveState(true)
	pcall(function() win:SaveConfig() end)
	pcall(function() win:Notify("Config saved", 1.8) end)
end)
diagSec2:Button("🗑️ Unload", function()
	App:Unload()
end)

App.loadingUI = false
if not savedState then
	App:SaveState(true)
end

-- ---------------- diagnostics loop ----------------
task.spawn(function()
	while App.alive do
		if App.ready and win then
			for key, control in pairs(diagControls) do
				local status = App.status[key]
				local on = App.flags[key] and "ON" or "off"
				pcall(function()
					control:SetText(("%s [%s] %s"):format(key, on, status or "idle"))
				end)
			end
			pcall(function()
				syncLabel:SetText(("sync: MQ %s | tokens %s | zone: %s | gap %.2f s"):format(
					tostring(App:MainQuestNo()),
					type(Plr.token) == "number" and formatShort(Plr.token) or "?",
					tostring(App.flags.relocateZone and "best-auto" or "in place"),
					App.dynGap or 1))
			end)
			pcall(function()
				local btStatus = (App.bt and App.bt.statusLine) or "idle"
				btLabel:SetText(("BT adaptive [%s]: %s"):format(
					App.flags.adaptiveBT and "ON" or "off",
					tostring(btStatus)))
			end)
			pcall(function()
				statLabel:SetText(("FS %s | BT %s | PP %s | MS %s | JF %s"):format(
					formatShort(App:GetStat("FistStrength")), formatShort(App:GetStat("BodyToughness")),
					formatShort(App:GetStat("PsychicPower")), formatShort(App:GetStat("MovementSpeed")),
					formatShort(App:GetStat("JumpForce"))))
			end)
			pcall(function()
				lastLabel:SetText("Last: " .. tostring(App.lastResult))
			end)
		end
		task.wait(0.5)
	end
end)

-- Ready gate: hydrate immediately from _G.ClientPlrData before arming.
task.spawn(function()
	pcall(guiHydrationPass)
	local deadline = os.clock() + 10
	while App.alive and os.clock() < deadline
		and not (Plr.bootAt or Plr.questKnown or next(Plr.stats)) do
		task.wait(0.25)
		pcall(guiHydrationPass)
	end
	if App.alive then
		App.ready = true
		if App.onSkillCatalogChanged then App.onSkillCatalogChanged() end
		local restored = App:RestorePendingFlags()
		if #restored > 0 then
			App:Note("app", ("hub ready — restored %d active setting(s)"):format(#restored))
			pcall(function()
				win:Notify(("SPTS SmugHub loaded. Restored %d active setting(s). RShift: menu | P: panic"):format(#restored), 4)
			end)
		else
			App:Note("app", "hub ready — all automation OFF")
			pcall(function()
				win:Notify("SPTS SmugHub loaded. All automation OFF. RShift: menu | P: panic", 4)
			end)
		end
	end
end)

return App
