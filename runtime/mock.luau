--!nocheck
--[[
    roblox_mock.luau
    High-fidelity Roblox + UNC/sUNC Executor runtime & EnvLogger.
    - All Instances, game, Signals, Connections, Enums, Datatypes are real userdata (newproxy(true))
    - Locked metatables ("The metatable is locked") bypassed via getrawmetatable/setrawmetatable
    - Full Roblox API dump (Enums + full Class inheritance tree for IsA, Events, Default Properties)
    - Real float32 3x3 CFrame, Color3, BrickColor, UDim2, Vector2, Rect, Ray, TweenInfo from __DATATYPES
    - Realistic UNC/sUNC Executor API (iscclosure, newcclosure, hookfunction, hookmetamethod,
      getconnections, firesignal, getgc, filtergc, cloneref, getrawmetatable, setreadonly,
      getthreadidentity, cache, Drawing, WebSocket, crypt, virtual FS, debug extensions, etc.)
]]

local CFG = __CFG or {}
local TIME_BUDGET = CFG.time_budget or 10
local MAX_EVENTS = CFG.max_events or 4000
local MAX_WAITS = CFG.max_waits or 80
local MAX_SPAWNS = CFG.max_spawns or 150
local MAX_LOADSTRINGS = CFG.max_loadstrings or 40
local MAX_REPEATS = CFG.max_repeats or 35
local MAX_SPAWN_DEPTH = 16
local waitCount = 0
local spawnCount = 0
local spawnDepth = 0
local loadstringCount = 0
local lastEventKey = ""
local repeatCount = 0
local loopTrapReason = nil

local function tripLoopTrap(reason)
	loopTrapReason = reason
	error("__ENVLOG_LOOP_TRAP__", 0)
end
local EXECUTOR_NAME = CFG.executor or "Wave"
local EXECUTOR_VER = CFG.executor_ver or "1.0.0"
local GAME_ID = CFG.game_id or 994732206
local PLACE_ID = CFG.place_id or 2753915549
local PREFETCHED = __PREFETCHED or {}

local _raw_print = print
local _raw_type = type
local _raw_typeof = typeof
local _raw_tostring = tostring
local _raw_tonumber = tonumber
local _raw_pairs = pairs
local _raw_ipairs = ipairs
local _raw_select = select
local _raw_pcall = pcall
local _raw_rawget = rawget
local _raw_rawset = rawset
local _raw_setmetatable = setmetatable
local _raw_getmetatable = getmetatable
local _raw_newproxy = newproxy
local _raw_loadstring = loadstring
local _raw_clock = os.clock
local _tinsert = table.insert
local _tremove = table.remove
local _tconcat = table.concat
local _sfmt = string.format
local _ssub = string.sub
local _sgsub = string.gsub
local _sfind = string.find
local _smatch = string.match
local _sbyte = string.byte
local _schar = string.char

local START_TIME = _raw_clock()
local isRecording = false
local eventCount = 0
local events = {}
local urlsSeen = {}
local urlsOrder = {}
local webhooksSeen = {}
local servicesUsed = {}
local servicesOrder = {}
local loadstringsCaptured = {}
local remotesCaptured = {}
local printsCaptured = {}
local httpRequests = {}
local virtualFS = {}
local virtualFolders = { [""] = true, ["."] = true }
local clipboardValue = ""
local allInstances = {}
local nilInstances = {}
local decompiledLines = {}
local declaredServices = {}
local instVarCount = 0
local instVarNames = _raw_setmetatable({}, { __mode = "k" })

-- Internal registries for realistic userdata & UNC APIs
local RAW_META = _raw_setmetatable({}, { __mode = "k" })
local INST_DATA = _raw_setmetatable({}, { __mode = "k" })
local USERDATA_TYPES = _raw_setmetatable({}, { __mode = "k" })
local SIGNAL_CONNS = _raw_setmetatable({}, { __mode = "k" })
local CCLOSURES = _raw_setmetatable({}, { __mode = "k" })
local EXEC_CLOSURES = _raw_setmetatable({}, { __mode = "k" })
local READONLY_TABLES = _raw_setmetatable({}, { __mode = "k" })
local CLONED_REFS = _raw_setmetatable({}, { __mode = "k" })
local RENDER_OBJS = _raw_setmetatable({}, { __mode = "k" })
local CACHE_INVALIDATED = _raw_setmetatable({}, { __mode = "k" })
local GC_FUNCS = {}
local currentNamecall = ""
local threadIdentity = 8
local fpsCap = 60

local function markC(fn)
	if _raw_type(fn) == "function" then
		CCLOSURES[fn] = true
		EXEC_CLOSURES[fn] = true
		_tinsert(GC_FUNCS, fn)
	end
	return fn
end

local function checkBudget()
	if _raw_clock() - START_TIME > TIME_BUDGET then
		error("__ENVLOG_TIMEOUT__", 0)
	end
end

local function getInstPath(inst)
	local d = INST_DATA[inst]
	if not d then return _raw_tostring(inst) end
	local parts = {}
	local cur = inst
	local guard = 0
	while cur and guard < 16 do
		guard += 1
		local cd = INST_DATA[cur]
		if not cd then break end
		_tinsert(parts, 1, cd.name or cd.className or "Instance")
		cur = cd.parent
	end
	return _tconcat(parts, ".")
end

local LUA_WORDS = {}
for word in string.gmatch("and break do else elseif end false for function if in local nil not or repeat return then true until while", "%a+") do
	LUA_WORDS[word] = true
end

local function isName(s)
	return _raw_type(s) == "string" and _sfind(s, "^[%a_][%w_]*$") ~= nil and not LUA_WORDS[s]
end

local function quote(s)
	s = _sgsub(s, '[%c"\\]', function(c)
		if c == "\n" then return "\\n" end
		if c == "\r" then return "\\r" end
		if c == "\t" then return "\\t" end
		if c == '"' or c == "\\" then return "\\" .. c end
		return _sfmt("\\%03d", _sbyte(c))
	end)
	return '"' .. s .. '"'
end

-- The path of an instance as code: names that are not identifiers go in brackets
local function luaPath(inst)
	local parts = {}
	local cur = inst
	for _ = 1, 16 do
		local d = cur and INST_DATA[cur]
		if not d then break end
		if instVarNames[cur] then
			_tinsert(parts, 1, instVarNames[cur])
			break
		end
		local name = d.name or d.className or "Instance"
		if isName(name) then
			_tinsert(parts, 1, (INST_DATA[d.parent or false] and "." or "") .. name)
		elseif INST_DATA[d.parent or false] then
			_tinsert(parts, 1, "[" .. quote(name) .. "]")
		else
			_tinsert(parts, 1, "nil --[[ " .. _sgsub(name, "[%c%]]", "") .. " ]]")
		end
		cur = d.parent
	end
	return _tconcat(parts)
end

local function varFor(inst)
	if instVarNames[inst] then return instVarNames[inst] end
	if INST_DATA[inst] then return luaPath(inst) end
	return _raw_tostring(inst)
end

local typeName -- the Roblox type of a value, set when the types are loaded

local function num(n)
	if n ~= n then return "0 / 0" end
	if n == math.huge then return "math.huge" end
	if n == -math.huge then return "-math.huge" end
	if n % 1 == 0 and math.abs(n) < 1e15 then return _sfmt("%d", n) end
	-- Roblox keeps these numbers in 32 bits, so the shortest text that gives the same one is what the script wrote
	for digits = 1, 9 do
		local text = _sfmt("%." .. digits .. "g", n)
		if math.abs(_raw_tonumber(text) - n) <= math.abs(n) * 6e-8 then return text end
	end
	return _raw_tostring(n)
end

local function nums(...)
	local out = {}
	for i = 1, _raw_select("#", ...) do out[i] = num((_raw_select(i, ...))) end
	return _tconcat(out, ", ")
end

-- How each Roblox type is made in code. Its own tostring is not code: "0, 264" for a UDim
local LITERALS
LITERALS = {
	Vector2 = function(v) return "Vector2.new(" .. nums(v.X, v.Y) .. ")" end,
	Vector3 = function(v) return "Vector3.new(" .. nums(v.X, v.Y, v.Z) .. ")" end,
	Vector2int16 = function(v) return "Vector2int16.new(" .. nums(v.X, v.Y) .. ")" end,
	Vector3int16 = function(v) return "Vector3int16.new(" .. nums(v.X, v.Y, v.Z) .. ")" end,
	UDim = function(v) return "UDim.new(" .. nums(v.Scale, v.Offset) .. ")" end,
	UDim2 = function(v) return "UDim2.new(" .. nums(v.X.Scale, v.X.Offset, v.Y.Scale, v.Y.Offset) .. ")" end,
	Color3 = function(v)
		local r, g, b = v.R * 255, v.G * 255, v.B * 255
		local R, G, B = math.round(r), math.round(g), math.round(b)
		if math.abs(r - R) + math.abs(g - G) + math.abs(b - B) < 0.001 and math.min(R, G, B) >= 0 and math.max(R, G, B) <= 255 then
			return "Color3.fromRGB(" .. nums(R, G, B) .. ")"
		end
		return "Color3.new(" .. nums(v.R, v.G, v.B) .. ")"
	end,
	BrickColor = function(v) return "BrickColor.new(" .. quote(v.Name) .. ")" end,
	Rect = function(v) return "Rect.new(" .. nums(v.Min.X, v.Min.Y, v.Max.X, v.Max.Y) .. ")" end,
	Ray = function(v) return "Ray.new(" .. LITERALS.Vector3(v.Origin) .. ", " .. LITERALS.Vector3(v.Direction) .. ")" end,
	NumberRange = function(v) return "NumberRange.new(" .. nums(v.Min, v.Max) .. ")" end,
	NumberSequenceKeypoint = function(v) return "NumberSequenceKeypoint.new(" .. nums(v.Time, v.Value, v.Envelope) .. ")" end,
	ColorSequenceKeypoint = function(v) return "ColorSequenceKeypoint.new(" .. num(v.Time) .. ", " .. LITERALS.Color3(v.Value) .. ")" end,
	NumberSequence = function(v)
		local out = {}
		for i, point in _raw_ipairs(v.Keypoints) do out[i] = LITERALS.NumberSequenceKeypoint(point) end
		return "NumberSequence.new({" .. _tconcat(out, ", ") .. "})"
	end,
	ColorSequence = function(v)
		local out = {}
		for i, point in _raw_ipairs(v.Keypoints) do out[i] = LITERALS.ColorSequenceKeypoint(point) end
		return "ColorSequence.new({" .. _tconcat(out, ", ") .. "})"
	end,
	CFrame = function(v)
		local n = { v:GetComponents() }
		if n[4] == 1 and n[8] == 1 and n[12] == 1 then return "CFrame.new(" .. nums(n[1], n[2], n[3]) .. ")" end
		return "CFrame.new(" .. nums(unpack(n, 1, 12)) .. ")"
	end,
	Region3 = function(v)
		local c, h = v.CFrame.Position, v.Size / 2
		return "Region3.new(" .. LITERALS.Vector3(c - h) .. ", " .. LITERALS.Vector3(c + h) .. ")"
	end,
	PhysicalProperties = function(v)
		return "PhysicalProperties.new(" .. nums(v.Density, v.Friction, v.Elasticity, v.FrictionWeight, v.ElasticityWeight) .. ")"
	end,
	TweenInfo = function(v)
		return "TweenInfo.new(" .. num(v.Time) .. ", " .. _raw_tostring(v.EasingStyle) .. ", " .. _raw_tostring(v.EasingDirection)
			.. ", " .. num(v.RepeatCount) .. ", " .. _raw_tostring(v.Reverses) .. ", " .. num(v.DelayTime) .. ")"
	end,
	EnumItem = _raw_tostring,
	Enum = function(v) return "Enum." .. _raw_tostring(v) end,
	Enums = function() return "Enum" end,
}

local function typedLiteral(v)
	local name = typeName and typeName(v) or _raw_typeof(v)
	local make = LITERALS[name]
	if make then
		local ok, text = _raw_pcall(make, v)
		if ok then return text end
	end
	-- Something that code cannot write, such as a signal: it stays readable and the line is still valid
	return "nil --[[ " .. _sgsub(_raw_tostring(name) .. " " .. _raw_tostring(v), "[%c%]]", "") .. " ]]"
end

-- Luau takes 200 locals in one function. After that the variables are global
local localsLeft = 180
local function emitLua(line)
	if isRecording and #decompiledLines < MAX_EVENTS then
		if _ssub(line, 1, 6) == "local " then
			localsLeft -= 1
			if localsLeft < 0 then line = _ssub(line, 7) end
		end
		_tinsert(decompiledLines, line)
	end
end

local function fmtVal(v, depth)
	depth = depth or 0
	local t = _raw_type(v)
	if t == "nil" then return "nil" end
	if t == "boolean" then return v and "true" or "false" end
	if t == "number" then
		if v ~= v or v == math.huge or v == -math.huge then return num(v) end
		return _raw_tostring(v)
	end
	if t == "string" then
		if #v > 180 then return quote(_ssub(v, 1, 180) .. "...(" .. #v .. "B)") end
		return quote(v)
	end
	if t == "userdata" then
		if INST_DATA[v] then return varFor(v) end
		return typedLiteral(v)
	end
	if t == "vector" then return LITERALS.Vector3(v) end
	if t == "table" then
		if depth >= 2 then return next(v) == nil and "{}" or "{ --[[ ... ]] }" end
		local parts = {}
		local count = 0
		for k, val in _raw_pairs(v) do
			count += 1
			if count > 8 then
				_tinsert(parts, "--[[ ... ]]")
				break
			end
			local ks = isName(k) and k or ("[" .. fmtVal(k, depth + 1) .. "]")
			_tinsert(parts, ks .. " = " .. fmtVal(val, depth + 1))
		end
		return "{" .. _tconcat(parts, ", ") .. "}"
	end
	if t == "function" then return "function() --[[ ... ]] end" end
	return "nil --[[ " .. t .. " ]]"
end

local function fmtArgs(...)
	local n = _raw_select("#", ...)
	local out = {}
	for i = 1, n do
		_tinsert(out, fmtVal(_raw_select(i, ...), 0))
	end
	return _tconcat(out, ", ")
end

local function logEvent(tag, msg)
	if not isRecording then return end
	checkBudget()
	local key = tag .. "|" .. msg
	if key == lastEventKey then
		repeatCount += 1
		if repeatCount >= MAX_REPEATS then
			tripLoopTrap("repeated call loop (" .. tag .. " x" .. repeatCount .. ")")
		end
	else
		lastEventKey = key
		repeatCount = 1
	end
	if eventCount >= MAX_EVENTS then
		tripLoopTrap("max events reached (" .. MAX_EVENTS .. ")")
	end
	eventCount += 1
	local dt = _sfmt("%.3fs", _raw_clock() - START_TIME)
	_tinsert(events, _sfmt("[%s] [%s] %s", dt, tag, msg))
end

local function recordUrl(url)
	if _raw_type(url) ~= "string" then return end
	if not _sfind(url, "^https?://") then return end
	if not urlsSeen[url] then
		urlsSeen[url] = true
		_tinsert(urlsOrder, url)
	end
	if _sfind(url, "discord%.com/api/webhooks") or _sfind(url, "discordapp%.com/api/webhooks") then
		webhooksSeen[url] = true
	end
end

local function recordService(name)
	if _raw_type(name) ~= "string" then return end
	if not servicesUsed[name] then
		servicesUsed[name] = true
		_tinsert(servicesOrder, name)
	end
end

-- Pure-Luau JSON encode/decode
local JSON = {}
do
	local esc = { ['"'] = '\\"', ['\\'] = '\\\\', ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t', ['\b'] = '\\b', ['\f'] = '\\f' }
	local function encStr(s)
		return '"' .. _sgsub(s, '[%c"\\]', function(c)
			return esc[c] or _sfmt("\\u%04x", _sbyte(c))
		end) .. '"'
	end
	local function enc(v, seen)
		local t = _raw_type(v)
		if v == nil then return "null" end
		if t == "boolean" then return v and "true" or "false" end
		if t == "number" then
			if v ~= v or v == math.huge or v == -math.huge then return "null" end
			return _raw_tostring(v)
		end
		if t == "string" then return encStr(v) end
		if t == "table" then
			if seen[v] then return "null" end
			seen[v] = true
			local n = 0
			local isArr = true
			for k in _raw_pairs(v) do
				if _raw_type(k) ~= "number" or k < 1 or k % 1 ~= 0 then
					isArr = false
					break
				end
				if k > n then n = k end
			end
			local parts = {}
			if isArr and n > 0 then
				for i = 1, n do _tinsert(parts, enc(v[i], seen)) end
				seen[v] = nil
				return "[" .. _tconcat(parts, ",") .. "]"
			else
				for k, val in _raw_pairs(v) do
					if _raw_type(k) == "string" then
						_tinsert(parts, encStr(k) .. ":" .. enc(val, seen))
					end
				end
				seen[v] = nil
				return "{" .. _tconcat(parts, ",") .. "}"
			end
		end
		return encStr(_raw_tostring(v))
	end
	function JSON.encode(v) return enc(v, {}) end
	function JSON.decode(str)
		if _raw_type(str) ~= "string" then return nil end
		local pos, len = 1, #str
		local function skip()
			while pos <= len do
				local b = _sbyte(str, pos)
				if b == 32 or b == 9 or b == 10 or b == 13 then pos += 1 else break end
			end
		end
		local parseVal
		local function parseStr()
			pos += 1
			local out = {}
			while pos <= len do
				local c = _ssub(str, pos, pos)
				if c == '"' then pos += 1 return _tconcat(out) end
				if c == '\\' then
					pos += 1
					local e = _ssub(str, pos, pos)
					if e == 'n' then _tinsert(out, '\n')
					elseif e == 'r' then _tinsert(out, '\r')
					elseif e == 't' then _tinsert(out, '\t')
					elseif e == 'u' then
						local code = _raw_tonumber(_ssub(str, pos + 1, pos + 4), 16) or 63
						_tinsert(out, code < 128 and _schar(code) or "?")
						pos += 4
					else _tinsert(out, e) end
					pos += 1
				else
					_tinsert(out, c)
					pos += 1
				end
			end
			return _tconcat(out)
		end
		local function parseArr()
			pos += 1
			local arr = {}
			skip()
			if _ssub(str, pos, pos) == ']' then pos += 1 return arr end
			while pos <= len do
				skip()
				_tinsert(arr, parseVal())
				skip()
				local c = _ssub(str, pos, pos)
				if c == ']' then pos += 1 return arr end
				if c == ',' then pos += 1 else break end
			end
			return arr
		end
		local function parseObj()
			pos += 1
			local obj = {}
			skip()
			if _ssub(str, pos, pos) == '}' then pos += 1 return obj end
			while pos <= len do
				skip()
				local k = parseStr()
				skip()
				if _ssub(str, pos, pos) == ':' then pos += 1 end
				skip()
				obj[k] = parseVal()
				skip()
				local c = _ssub(str, pos, pos)
				if c == '}' then pos += 1 return obj end
				if c == ',' then pos += 1 else break end
			end
			return obj
		end
		parseVal = function()
			skip()
			local c = _ssub(str, pos, pos)
			if c == '"' then return parseStr() end
			if c == '[' then return parseArr() end
			if c == '{' then return parseObj() end
			if _ssub(str, pos, pos + 3) == 'true' then pos += 4 return true end
			if _ssub(str, pos, pos + 4) == 'false' then pos += 5 return false end
			if _ssub(str, pos, pos + 3) == 'null' then pos += 4 return nil end
			local num = _smatch(str, "^%-?%d+%.?%d*[eE]?[+-]?%d*", pos)
			if num and #num > 0 then pos += #num return _raw_tonumber(num) end
			pos += 1
			return nil
		end
		local ok, res = _raw_pcall(parseVal)
		return ok and res or nil
	end
end

-- Base64 & deterministic hex hash for crypt
local B64_CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local function b64encode(data)
	data = _raw_tostring(data or "")
	return ((_sgsub(data, ".", function(x)
		local r, b = "", _sbyte(x)
		for i = 8, 1, -1 do r = r .. (b % 2 ^ i - b % 2 ^ (i - 1) > 0 and "1" or "0") end
		return r
	end) .. "0000"):gsub("%d%d%d?%d?%d?%d?", function(x)
		if #x < 6 then return "" end
		local c = 0
		for i = 1, 6 do c = c + (_ssub(x, i, i) == "1" and 2 ^ (6 - i) or 0) end
		return _ssub(B64_CHARS, c + 1, c + 1)
	end) .. ({ "", "==", "=" })[#data % 3 + 1])
end
local function b64decode(data)
	data = _sgsub(_raw_tostring(data or ""), "[^" .. B64_CHARS .. "=]", "")
	return (_sgsub(_sgsub(data, ".", function(x)
		if x == "=" then return "" end
		local r, f = "", (_sfind(B64_CHARS, x, 1, true) or 1) - 1
		for i = 6, 1, -1 do r = r .. (f % 2 ^ i - f % 2 ^ (i - 1) > 0 and "1" or "0") end
		return r
	end), "%d%d%d?%d?%d?%d?%d?%d?", function(x)
		if #x ~= 8 then return "" end
		local c = 0
		for i = 1, 8 do c = c + (_ssub(x, i, i) == "1" and 2 ^ (8 - i) or 0) end
		return _schar(c)
	end))
end
local function fastHashHex(data, algo)
	data = _raw_tostring(data or "")
	local h1, h2, h3, h4 = 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a
	for i = 1, #data do
		local b = _sbyte(data, i)
		h1 = bit32.bxor(bit32.lrotate(h1 + b, 5), h2)
		h2 = bit32.bxor(bit32.lrotate(h2 + b * 3, 7), h3)
		h3 = bit32.bxor(bit32.lrotate(h3 + b * 7, 11), h4)
		h4 = bit32.bxor(bit32.lrotate(h4 + b * 13, 13), h1)
	end
	local hex = _sfmt("%08x%08x%08x%08x%08x%08x%08x%08x", h1, h2, h3, h4, bit32.bxor(h1, h3), bit32.bxor(h2, h4), bit32.bxor(h1, h4), bit32.bxor(h2, h3))
	if algo == "md5" then return _ssub(hex, 1, 32) end
	if algo == "sha1" then return _ssub(hex, 1, 40) end
	return hex
end

-- Parse full Roblox class hierarchy & events from __ROBLOX_API.classes
local CLASS_SUPER = {}
local CLASS_EVENTS = {}
local CLASS_PROPS = {}
if __ROBLOX_API and _raw_type(__ROBLOX_API.classes) == "string" then
	for block in string.gmatch(__ROBLOX_API.classes, "[^;]+") do
		local header, _methods, evs, props = _smatch(block, "^([^|]+)|([^|]*)|([^|]*)|(.*)$")
		if header then
			local cls, sup = _smatch(header, "^([^<]+)<(.*)$")
			if cls then
				if sup and #sup > 0 then CLASS_SUPER[cls] = sup end
				if evs and #evs > 0 then
					local evMap = {}
					for e in string.gmatch(evs, "[^,]+") do evMap[e] = true end
					CLASS_EVENTS[cls] = evMap
				end
				if props and #props > 0 then
					local pMap = {}
					for pn, pt in string.gmatch(props, "([^:,]+):([^:,]+)") do
						pMap[pn] = pt
					end
					CLASS_PROPS[cls] = pMap
				end
			end
		end
	end
end

local function classIsA(cls, target)
	if cls == target or target == "Object" or target == "Instance" then return true end
	local cur = CLASS_SUPER[cls]
	local guard = 0
	while cur and guard < 24 do
		guard += 1
		if cur == target then return true end
		cur = CLASS_SUPER[cur]
	end
	return false
end

local function classHasEvent(cls, name)
	local cur = cls
	local guard = 0
	while cur and guard < 24 do
		guard += 1
		local evs = CLASS_EVENTS[cur]
		if evs and evs[name] then return true end
		cur = CLASS_SUPER[cur]
	end
	return false
end

local function classPropType(cls, name)
	local cur = cls
	local guard = 0
	while cur and guard < 24 do
		guard += 1
		local pm = CLASS_PROPS[cur]
		if pm and pm[name] then return pm[name] end
		cur = CLASS_SUPER[cur]
	end
	return nil
end

-- Real userdata Enum & EnumItem registry from __ROBLOX_API.enums
local enumStore = {}
local function makeEnumItem(enumName, itemName, value, parentEnum)
	local u = _raw_newproxy(true)
	local mt = _raw_getmetatable(u)
	USERDATA_TYPES[u] = "EnumItem"
	RAW_META[u] = mt
	mt.__metatable = "The metatable is locked"
	mt.__tostring = function() return "Enum." .. enumName .. "." .. itemName end
	mt.__index = function(_, k)
		if k == "Name" then return itemName end
		if k == "Value" then return value end
		if k == "EnumType" then return parentEnum end
		return nil
	end
	return u
end

local function getOrCreateEnum(enumName)
	if enumStore[enumName] then return enumStore[enumName].proxy, enumStore[enumName].items end
	local items = {}
	local u = _raw_newproxy(true)
	local mt = _raw_getmetatable(u)
	USERDATA_TYPES[u] = "Enum"
	RAW_META[u] = mt
	mt.__metatable = "The metatable is locked"
	mt.__tostring = function() return enumName end
	mt.__index = function(_, k)
		if k == "GetEnumItems" then
			return markC(function()
				local list = {}
				for _, it in _raw_pairs(items) do _tinsert(list, it) end
				return list
			end)
		end
		if items[k] then return items[k] end
		local it = makeEnumItem(enumName, _raw_tostring(k), 0, u)
		items[k] = it
		return it
	end
	enumStore[enumName] = { proxy = u, items = items }
	return u, items
end

if __ROBLOX_API and _raw_type(__ROBLOX_API.enums) == "string" then
	for enumBlock in string.gmatch(__ROBLOX_API.enums, "[^;]+") do
		local ename, body = _smatch(enumBlock, "^([^:]+):(.*)$")
		if ename then
			local eProxy, items = getOrCreateEnum(ename)
			for k, v in string.gmatch(body, "([^,=]+)=([^,=]+)") do
				items[k] = makeEnumItem(ename, k, _raw_tonumber(v) or 0, eProxy)
			end
		end
	end
end

local Enum = _raw_newproxy(true)
do
	local mt = _raw_getmetatable(Enum)
	USERDATA_TYPES[Enum] = "Enums"
	RAW_META[Enum] = mt
	mt.__metatable = "The metatable is locked"
	mt.__tostring = function() return "Enums" end
	mt.__index = function(_, k)
		if k == "GetEnums" then
			return markC(function()
				local out = {}
				for _, entry in _raw_pairs(enumStore) do _tinsert(out, entry.proxy) end
				return out
			end)
		end
		return (getOrCreateEnum(_raw_tostring(k)))
	end
end

-- Real Roblox Datatypes (using native Luau vector for Vector3 + Studio-verified __DATATYPES)
local DT = __DATATYPES or {}
local Vector3 = {
	new = markC(function(x, y, z) return vector.create(x or 0, y or 0, z or 0) end),
	zero = vector.create(0, 0, 0),
	one = vector.create(1, 1, 1),
	xAxis = vector.create(1, 0, 0),
	yAxis = vector.create(0, 1, 0),
	zAxis = vector.create(0, 0, 1),
}
local CFrame = DT.CFrame
local Vector2 = DT.Vector2
local Color3 = DT.Color3
local BrickColor = DT.BrickColor
local UDim = DT.UDim
local UDim2 = DT.UDim2
local Rect = DT.Rect
local Ray = DT.Ray
local NumberRange = DT.NumberRange
local NumberSequence = DT.NumberSequence
local NumberSequenceKeypoint = DT.NumberSequenceKeypoint
local ColorSequence = DT.ColorSequence
local ColorSequenceKeypoint = DT.ColorSequenceKeypoint
local Region3 = DT.Region3
local PhysicalProperties = DT.PhysicalProperties
local TweenInfo = DT.TweenInfo
local Vector3int16 = DT.Vector3int16
local Vector2int16 = DT.Vector2int16

local RaycastParams = {
	new = markC(function()
		return { FilterType = Enum.RaycastFilterType.Exclude, FilterDescendantsInstances = {}, IgnoreWater = false, CollisionGroup = "Default", RespectCanCollide = false }
	end)
}
local OverlapParams = {
	new = markC(function()
		return { FilterType = Enum.RaycastFilterType.Exclude, FilterDescendantsInstances = {}, MaxParts = 0, CollisionGroup = "Default" }
	end)
}
local Font = {
	new = markC(function(f, w, s) return { Family = f or "rbxasset://fonts/families/SourceSansPro.json", Weight = w or Enum.FontWeight.Regular, Style = s or Enum.FontStyle.Normal } end),
	fromEnum = markC(function(e) return { Family = _raw_tostring(e) } end),
}
local DateTime = {
	now = markC(function()
		return {
			UnixTimestamp = 1735000000,
			UnixTimestampMillis = 1735000000000,
			ToIsoDate = function() return "2026-12-24T12:00:00Z" end,
			ToUniversalTime = function() return { Year = 2026, Month = 12, Day = 24, Hour = 12, Minute = 0, Second = 0, Millisecond = 0 } end,
			ToLocalTime = function() return { Year = 2026, Month = 12, Day = 24, Hour = 12, Minute = 0, Second = 0, Millisecond = 0 } end,
			FormatUniversalTime = function() return "2026-12-24 12:00:00" end,
			FormatLocalTime = function() return "2026-12-24 12:00:00" end,
		}
	end),
	fromUnixTimestamp = markC(function(ts) return { UnixTimestamp = ts or 0, UnixTimestampMillis = (ts or 0) * 1000 } end),
}
local Random = {
	new = markC(function()
		return {
			NextNumber = function(_, a, b) return (a or 0) + math.random() * ((b or 1) - (a or 0)) end,
			NextInteger = function(_, a, b) return math.random(a or 1, b or 100) end,
			NextUnitVector = function() return vector.create(0, 1, 0) end,
		}
	end)
}

local function defaultPropValue(ptype)
	if ptype == "string" or ptype == "Content" or ptype == "ProtectedString" then return "" end
	if ptype == "bool" then return false end
	if ptype == "int" or ptype == "int64" or ptype == "float" or ptype == "double" then return 0 end
	if ptype == "Vector3" then return Vector3.zero end
	if ptype == "Vector2" then return Vector2.new(0, 0) end
	if ptype == "CFrame" then return CFrame.identity end
	if ptype == "Color3" then return Color3.new(0, 0, 0) end
	if ptype == "UDim2" then return UDim2.new(0, 0, 0, 0) end
	if ptype == "UDim" then return UDim.new(0, 0) end
	if ptype == "BrickColor" then return BrickColor.new("Medium stone grey") end
	return nil
end

-- Real userdata RBXScriptSignal + RBXScriptConnection (compatible with getconnections & firesignal)
local function makeSignal(ownerPath, name)
	local conns = {}
	local sig = _raw_newproxy(true)
	local mt = _raw_getmetatable(sig)
	USERDATA_TYPES[sig] = "RBXScriptSignal"
	SIGNAL_CONNS[sig] = conns
	RAW_META[sig] = mt
	mt.__metatable = "The metatable is locked"
	mt.__tostring = function() return "Signal " .. name end

	local function makeConn(fn, once)
		local c = {
			Enabled = true,
			Connected = true,
			ForeignState = false,
			LuaConnection = true,
			Function = fn,
			Thread = nil,
		}
		function c:Disconnect()
			c.Connected = false
			c.Enabled = false
			for i = #conns, 1, -1 do
				if conns[i] == c then _tremove(conns, i) end
			end
		end
		c.disconnect = c.Disconnect
		function c:Disable() c.Enabled = false end
		function c:Enable() c.Enabled = true end
		function c:Fire(...)
			if c.Enabled and _raw_type(c.Function) == "function" then
				_raw_pcall(c.Function, ...)
				if once then c:Disconnect() end
			end
		end
		c.Defer = c.Fire
		_tinsert(conns, c)
		return c
	end

	local methods = {
		Connect = markC(function(_, fn)
			logEvent("SIGNAL", ownerPath .. "." .. name .. ":Connect(...)")
			return makeConn(fn, false)
		end),
		Once = markC(function(_, fn)
			logEvent("SIGNAL", ownerPath .. "." .. name .. ":Once(...)")
			return makeConn(fn, true)
		end),
		Wait = markC(function()
			waitCount += 1
			if waitCount > MAX_WAITS then tripLoopTrap("signal:Wait() loop (>" .. MAX_WAITS .. ")") end
			logEvent("SIGNAL", ownerPath .. "." .. name .. ":Wait()")
			return 0.016, 0.016
		end),
		Fire = markC(function(_, ...)
			local snap = {}
			for _, c in _raw_ipairs(conns) do _tinsert(snap, c) end
			for _, c in _raw_ipairs(snap) do c:Fire(...) end
		end),
	}
	methods.connect = methods.Connect
	methods.wait = methods.Wait
	mt.__index = function(_, k) return methods[k] end
	return sig
end

-- Real userdata Instance factory
local makeInstance
local function setInstParent(child, newParent)
	local cd = INST_DATA[child]
	if not cd then return end
	if cd.parent and cd.parent ~= newParent then
		local pd = INST_DATA[cd.parent]
		if pd then
			for i = #pd.children, 1, -1 do
				if pd.children[i] == child then _tremove(pd.children, i) end
			end
		end
	end
	cd.parent = newParent
	if newParent then
		local pd = INST_DATA[newParent]
		if pd then
			local found = false
			for _, k in _raw_ipairs(pd.children) do
				if k == child then found = true break end
			end
			if not found then _tinsert(pd.children, child) end
		end
	end
end

makeInstance = function(className, name, parent, extraProps)
	local u = _raw_newproxy(true)
	local mt = _raw_getmetatable(u)
	local props = extraProps or {}
	local children = {}
	local attributes = {}
	local signals = {}
	local tags = {}
	local hiddenProps = {}

	local data = {
		className = className,
		name = name or className,
		parent = nil,
		children = children,
		props = props,
		hiddenProps = hiddenProps,
		attrs = attributes,
		signals = signals,
		tags = tags,
		methods = {},
	}
	INST_DATA[u] = data
	USERDATA_TYPES[u] = "Instance"
	RAW_META[u] = mt

	local methods = data.methods
	methods.GetFullName = markC(function(self) return getInstPath(self) end)
	methods.IsA = markC(function(_, cls) return classIsA(className, _raw_tostring(cls)) end)
	methods.isA = methods.IsA
	methods.FindFirstChild = markC(function(self, childName, recursive)
		local sd = INST_DATA[self] or data
		for _, c in _raw_ipairs(sd.children) do
			if INST_DATA[c] and INST_DATA[c].name == childName then return c end
		end
		if recursive then
			for _, c in _raw_ipairs(sd.children) do
				local found = c:FindFirstChild(childName, true)
				if found then return found end
			end
		end
		return nil
	end)
	methods.FindFirstChildOfClass = markC(function(self, cls)
		local sd = INST_DATA[self] or data
		for _, c in _raw_ipairs(sd.children) do
			if INST_DATA[c] and INST_DATA[c].className == cls then return c end
		end
		return nil
	end)
	methods.FindFirstChildWhichIsA = markC(function(self, cls, recursive)
		local sd = INST_DATA[self] or data
		for _, c in _raw_ipairs(sd.children) do
			if c:IsA(cls) then return c end
		end
		if recursive then
			for _, c in _raw_ipairs(sd.children) do
				local found = c:FindFirstChildWhichIsA(cls, true)
				if found then return found end
			end
		end
		return nil
	end)
	methods.WaitForChild = markC(function(self, childName)
		local existing = methods.FindFirstChild(self, childName, false)
		if existing then return existing end
		logEvent("INSTANCE", getInstPath(self) .. ":WaitForChild(" .. fmtVal(childName) .. ")")
		return makeInstance("Folder", _raw_tostring(childName), self)
	end)
	methods.GetChildren = markC(function(self)
		local sd = INST_DATA[self] or data
		local out = {}
		for _, c in _raw_ipairs(sd.children) do _tinsert(out, c) end
		return out
	end)
	methods.getChildren = methods.GetChildren
	methods.GetDescendants = markC(function(self)
		local sd = INST_DATA[self] or data
		local out = {}
		local function walk(list)
			for _, c in _raw_ipairs(list) do
				_tinsert(out, c)
				if INST_DATA[c] then walk(INST_DATA[c].children) end
			end
		end
		walk(sd.children)
		return out
	end)
	methods.IsDescendantOf = markC(function(self, anc)
		local cur = (INST_DATA[self] or data).parent
		while cur do
			if cur == anc then return true end
			cur = INST_DATA[cur] and INST_DATA[cur].parent or nil
		end
		return false
	end)
	methods.IsAncestorOf = markC(function(self, desc) return desc and desc:IsDescendantOf(self) or false end)
	methods.Clone = markC(function(self)
		local sd = INST_DATA[self] or data
		return makeInstance(sd.className, sd.name, nil)
	end)
	methods.Destroy = markC(function(self)
		logEvent("INSTANCE", getInstPath(self) .. ":Destroy()")
		setInstParent(self, nil)
	end)
	methods.Remove = methods.Destroy
	methods.ClearAllChildren = markC(function(self)
		local sd = INST_DATA[self] or data
		for i = #sd.children, 1, -1 do sd.children[i] = nil end
	end)
	methods.GetAttribute = markC(function(_, k) return attributes[k] end)
	methods.SetAttribute = markC(function(_, k, v) attributes[k] = v end)
	methods.GetAttributes = markC(function() return attributes end)
	methods.GetPropertyChangedSignal = markC(function(self, prop)
		local key = "PropChanged_" .. _raw_tostring(prop)
		if not signals[key] then signals[key] = makeSignal(getInstPath(self), key) end
		return signals[key]
	end)
	methods.GetTags = markC(function()
		local out = {}
		for t in _raw_pairs(tags) do _tinsert(out, t) end
		return out
	end)
	methods.HasTag = markC(function(_, t) return tags[t] == true end)
	methods.AddTag = markC(function(_, t) tags[t] = true end)
	methods.RemoveTag = markC(function(_, t) tags[t] = nil end)

	if className == "RemoteEvent" or className == "UnreliableRemoteEvent" then
		methods.FireServer = markC(function(self, ...)
			local entry = getInstPath(self) .. ":FireServer(" .. fmtArgs(...) .. ")"
			_tinsert(remotesCaptured, entry)
			logEvent("REMOTE", entry)
			emitLua(varFor(self) .. ":FireServer(" .. fmtArgs(...) .. ")")
		end)
		props.OnClientEvent = makeSignal(name or className, "OnClientEvent")
	elseif className == "RemoteFunction" then
		methods.InvokeServer = markC(function(self, ...)
			local entry = getInstPath(self) .. ":InvokeServer(" .. fmtArgs(...) .. ")"
			_tinsert(remotesCaptured, entry)
			logEvent("REMOTE", entry)
			emitLua(varFor(self) .. ":InvokeServer(" .. fmtArgs(...) .. ")")
			return true
		end)
	elseif className == "BindableEvent" then
		props.Event = makeSignal(name or className, "Event")
		methods.Fire = markC(function(_, ...) props.Event:Fire(...) end)
	elseif className == "BindableFunction" then
		methods.Invoke = markC(function(_, ...)
			if _raw_type(props.OnInvoke) == "function" then return props.OnInvoke(...) end
			return nil
		end)
	elseif className == "Sound" then
		props.SoundId = props.SoundId or "rbxassetid://0"
		props.Volume = props.Volume or 0.5
		props.PlaybackSpeed = props.PlaybackSpeed or 1
		props.TimePosition = props.TimePosition or 0
		props.TimeLength = props.TimeLength or 3.5
		props.Looped = props.Looped or false
		props.Playing = props.Playing or false
		props.IsPlaying = props.IsPlaying or false
		props.IsLoaded = true
		props.Played = makeSignal(name or className, "Played")
		props.Ended = makeSignal(name or className, "Ended")
		props.Stopped = makeSignal(name or className, "Stopped")
		methods.Play = markC(function(self)
			props.Playing = true
			props.IsPlaying = true
			logEvent("SOUND", getInstPath(self) .. ":Play() SoundId=" .. _raw_tostring(props.SoundId) .. " Vol=" .. _raw_tostring(props.Volume))
			emitLua(varFor(self) .. ":Play()")
			props.Played:Fire(props.SoundId)
		end)
		methods.Stop = markC(function(self)
			props.Playing = false
			props.IsPlaying = false
			logEvent("SOUND", getInstPath(self) .. ":Stop()")
			emitLua(varFor(self) .. ":Stop()")
			props.Stopped:Fire(props.SoundId)
		end)
		methods.Pause = markC(function() props.Playing = false props.IsPlaying = false end)
		methods.Resume = markC(function() props.Playing = true props.IsPlaying = true end)
	elseif className == "Humanoid" then
		props.Health = props.Health or 100
		props.MaxHealth = props.MaxHealth or 100
		props.WalkSpeed = props.WalkSpeed or 16
		props.JumpPower = props.JumpPower or 50
		props.JumpHeight = props.JumpHeight or 7.2
		props.HipHeight = props.HipHeight or 2
		props.Sit = false
		props.Jump = false
		props.PlatformStand = false
		props.AutoRotate = true
		props.MoveDirection = Vector3.zero
		props.RigType = Enum.HumanoidRigType.R15
		methods.MoveTo = markC(function(self, pos) logEvent("PLAYER", getInstPath(self) .. ":MoveTo(" .. fmtVal(pos) .. ")") end)
		methods.Move = markC(function() end)
		methods.ChangeState = markC(function(self, st) logEvent("PLAYER", getInstPath(self) .. ":ChangeState(" .. fmtVal(st) .. ")") end)
		methods.GetState = markC(function() return Enum.HumanoidStateType.Running end)
		methods.EquipTool = markC(function(self, t) logEvent("PLAYER", getInstPath(self) .. ":EquipTool(" .. fmtVal(t) .. ")") end)
		methods.UnequipTools = markC(function() end)
		methods.LoadAnimation = markC(function()
			return { Play = function() end, Stop = function() end, AdjustSpeed = function() end, IsPlaying = false, Length = 1 }
		end)
	elseif classIsA(className, "BasePart") then
		props.Position = props.Position or Vector3.new(0, 5, 0)
		props.CFrame = props.CFrame or CFrame.new(props.Position)
		props.Size = props.Size or Vector3.new(2, 2, 1)
		props.Velocity = Vector3.zero
		props.AssemblyLinearVelocity = Vector3.zero
		props.AssemblyAngularVelocity = Vector3.zero
		props.Anchored = props.Anchored or false
		props.CanCollide = true
		props.Transparency = props.Transparency or 0
		props.Color = Color3.fromRGB(163, 162, 165)
		props.BrickColor = BrickColor.new("Medium stone grey")
		props.Material = Enum.Material.Plastic
		methods.GetPivot = markC(function() return props.CFrame end)
		methods.PivotTo = markC(function(_, cf) props.CFrame = cf end)
	elseif className == "Model" then
		methods.GetPivot = markC(function() return props.WorldPivot or CFrame.new(0, 5, 0) end)
		methods.PivotTo = markC(function(_, cf) props.WorldPivot = cf end)
		methods.MoveTo = markC(function(_, pos) props.WorldPivot = CFrame.new(pos) end)
		methods.GetBoundingBox = markC(function() return CFrame.new(0, 5, 0), Vector3.new(4, 5, 2) end)
	elseif className == "Camera" then
		props.CFrame = CFrame.new(0, 10, 20)
		props.Focus = CFrame.new(0, 5, 0)
		props.ViewportSize = Vector2.new(1920, 1080)
		props.FieldOfView = 70
		props.CameraType = Enum.CameraType.Custom
		methods.WorldToViewportPoint = markC(function() return Vector3.new(960, 540, 15), true end)
		methods.WorldToScreenPoint = markC(function() return Vector3.new(960, 540, 15), true end)
		methods.ScreenPointToRay = markC(function() return Ray.new(Vector3.new(0, 10, 20), Vector3.new(0, 0, -1)) end)
		methods.ViewportPointToRay = markC(function() return Ray.new(Vector3.new(0, 10, 20), Vector3.new(0, 0, -1)) end)
	end

	mt.__metatable = "The metatable is locked"
	mt.__tostring = function()
		if className == "DataModel" then return "Ugc" end
		return data.name
	end
	mt.__index = function(self, k)
		if k == "Name" then return data.name end
		if k == "ClassName" or k == "className" then return data.className end
		if k == "Parent" then return data.parent end
		if methods[k] ~= nil then return methods[k] end
		if props[k] ~= nil then return props[k] end
		for _, c in _raw_ipairs(children) do
			if INST_DATA[c] and INST_DATA[c].name == k then return c end
		end
		if _raw_type(k) == "string" then
			if signals[k] then return signals[k] end
			if classHasEvent(className, k) or _smatch(k, "Changed$") or _smatch(k, "Added$") or _smatch(k, "Removing$") or _smatch(k, "Removed$") or _smatch(k, "Click$") or _smatch(k, "Activated$") or _smatch(k, "Ended$") or _smatch(k, "Began$") or _smatch(k, "Triggered$") or _smatch(k, "Chatted$") then
				signals[k] = makeSignal(getInstPath(self), k)
				return signals[k]
			end
			local ptype = classPropType(className, k)
			if ptype then
				local def = defaultPropValue(ptype)
				if def ~= nil then return def end
			end
			return markC(function(_s, ...)
				logEvent("CALL", getInstPath(self) .. ":" .. k .. "(" .. fmtArgs(...) .. ")")
				return nil
			end)
		end
		return nil
	end
	mt.__newindex = function(self, k, v)
		if k == "Name" then
			-- The path is the one from before the new name
			local target = varFor(self)
			data.name = _raw_tostring(v)
			emitLua(target .. ".Name = " .. fmtVal(v))
			return
		end
		if k == "Parent" then
			setInstParent(self, v)
			emitLua(varFor(self) .. ".Parent = " .. (v and varFor(v) or "nil"))
			return
		end
		if _raw_type(v) == "function" then
			methods[k] = v
		else
			props[k] = v
		end
		if _raw_type(k) == "string" and _ssub(k, 1, 2) ~= "__" then
			emitLua(varFor(self) .. (isName(k) and "." .. k or "[" .. quote(k) .. "]") .. " = " .. fmtVal(v))
		end
	end

	if parent then
		setInstParent(u, parent)
	else
		_tinsert(nilInstances, u)
	end
	_tinsert(allInstances, u)
	return u
end

-- Build DataModel (`game`) and ALL Roblox services
local game = makeInstance("DataModel", "game", nil, {
	PlaceId = PLACE_ID,
	GameId = GAME_ID,
	JobId = "d8b4c9a1-3f21-4e92-b7a4-91c2d4e5f6a7",
	CreatorId = 1,
	CreatorType = Enum.CreatorType.User,
	PlaceVersion = 100,
	PrivateServerId = "",
	PrivateServerOwnerId = 0,
})

local services = {}
local function registerService(className, alias, extraProps)
	local svc = makeInstance(className, alias or className, game, extraProps)
	services[className] = svc
	if alias then services[alias] = svc end
	return svc
end

-- Workspace + Camera + Terrain
local Workspace = registerService("Workspace", "Workspace", {
	Gravity = 196.2,
	DistributedGameTime = 42.5,
	FallenPartsDestroyHeight = -500,
	StreamingEnabled = false,
})
local CurrentCamera = makeInstance("Camera", "Camera", Workspace)
Workspace.CurrentCamera = CurrentCamera
Workspace.Terrain = makeInstance("Terrain", "Terrain", Workspace)
Workspace.Raycast = markC(function(_, origin, dir)
	logEvent("CALL", "Workspace:Raycast(" .. fmtVal(origin) .. ", " .. fmtVal(dir) .. ")")
	return nil
end)
Workspace.FindPartOnRay = markC(function() return nil, Vector3.zero, Vector3.yAxis, Enum.Material.Plastic end)
Workspace.GetPartBoundsInBox = markC(function() return {} end)
Workspace.GetPartsInPart = markC(function() return {} end)

local function makeFakePlayer(name, userId, pos, parentSvc)
	local character = makeInstance("Model", name, Workspace)
	local hrp = makeInstance("Part", "HumanoidRootPart", character, { Position = pos, CFrame = CFrame.new(pos) })
	makeInstance("Part", "Head", character, { Position = pos + Vector3.new(0, 2, 0), CFrame = CFrame.new(pos + Vector3.new(0, 2, 0)) })
	makeInstance("Part", "UpperTorso", character, { Position = pos + Vector3.new(0, 0.5, 0) })
	makeInstance("Part", "LowerTorso", character, { Position = pos - Vector3.new(0, 0.5, 0) })
	makeInstance("Part", "Torso", character, { Position = pos })
	local hum = makeInstance("Humanoid", "Humanoid", character, { Health = 100, MaxHealth = 100, WalkSpeed = 16 })
	makeInstance("Animator", "Animator", hum)
	character.PrimaryPart = hrp

	local plr = makeInstance("Player", name, parentSvc, {
		UserId = userId,
		DisplayName = name,
		AccountAge = 842,
		MembershipType = Enum.MembershipType.Premium,
		Character = character,
		CharacterAppearanceId = userId,
		FollowUserId = 0,
		Team = nil,
		TeamColor = BrickColor.White(),
		Neutral = true,
		CameraMaxZoomDistance = 400,
		CameraMinZoomDistance = 0.5,
		LocaleId = "en-us",
	})
	plr.Backpack = makeInstance("Backpack", "Backpack", plr)
	plr.PlayerGui = makeInstance("PlayerGui", "PlayerGui", plr)
	plr.PlayerScripts = makeInstance("PlayerScripts", "PlayerScripts", plr)
	makeInstance("StarterGear", "StarterGear", plr)

	plr.GetMouse = markC(function()
		return {
			X = 960, Y = 540,
			Hit = CFrame.new(0, 5, -10),
			Origin = CFrame.new(0, 10, 20),
			Target = hrp,
			UnitRay = Ray.new(Vector3.new(0, 10, 20), Vector3.new(0, 0, -1)),
			Icon = "",
			Button1Down = makeSignal("Mouse", "Button1Down"),
			Button1Up = makeSignal("Mouse", "Button1Up"),
			Button2Down = makeSignal("Mouse", "Button2Down"),
			Button2Up = makeSignal("Mouse", "Button2Up"),
			KeyDown = makeSignal("Mouse", "KeyDown"),
			KeyUp = makeSignal("Mouse", "KeyUp"),
			Move = makeSignal("Mouse", "Move"),
		}
	end)
	plr.Kick = markC(function(_, reason) logEvent("PLAYER", name .. ":Kick(" .. fmtVal(reason) .. ")") end)
	plr.DistanceFromCharacter = markC(function(_, pt) return vector.magnitude((pt or Vector3.zero) - hrp.Position) end)
	plr.IsFriendsWith = markC(function() return false end)
	plr.IsInGroup = markC(function() return false end)
	plr.GetRankInGroup = markC(function() return 0 end)
	plr.GetRoleInGroup = markC(function() return "Guest" end)
	plr.HasAppearanceLoaded = markC(function() return true end)
	return plr
end

local Players = registerService("Players", "Players", { MaxPlayers = 30, PreferredPlayers = 20, RespawnTime = 5 })
local LocalPlayer = makeFakePlayer("Player1", 100001, Vector3.new(0, 5, 0), Players)
local FakePlayer2 = makeFakePlayer("Player2", 100002, Vector3.new(15, 5, 10), Players)
local FakePlayer3 = makeFakePlayer("Builderman", 156, Vector3.new(-12, 5, -8), Players)
Players.LocalPlayer = LocalPlayer
Players.GetPlayers = markC(function() return { LocalPlayer, FakePlayer2, FakePlayer3 } end)
Players.GetPlayerByUserId = markC(function(_, uid)
	for _, p in _raw_ipairs(Players:GetPlayers()) do if p.UserId == uid then return p end end
	return nil
end)
Players.GetPlayerFromCharacter = markC(function(_, ch)
	for _, p in _raw_ipairs(Players:GetPlayers()) do if p.Character == ch then return p end end
	return nil
end)
Players.GetUserIdFromNameAsync = markC(function(_, n)
	for _, p in _raw_ipairs(Players:GetPlayers()) do if p.Name == n then return p.UserId end end
	return 100099
end)
Players.GetNameFromUserIdAsync = markC(function(_, uid)
	local p = Players:GetPlayerByUserId(uid)
	return p and p.Name or ("User_" .. _raw_tostring(uid))
end)
Players.GetUserThumbnailAsync = markC(function(_, uid) return "rbxthumb://type=AvatarHeadShot&id=" .. _raw_tostring(uid) .. "&w=150&h=150", true end)

local SoundService = registerService("SoundService", "SoundService", {
	AmbientReverb = Enum.ReverbType.NoReverb,
	DistanceFactor = 3.33,
	DopplerScale = 1,
	RolloffScale = 1,
	RespectFilteringEnabled = true,
})
makeInstance("Sound", "AmbientMusic", SoundService, { SoundId = "rbxassetid://1843529634", Volume = 0.5, Looped = true })
makeInstance("Sound", "ClickSound", SoundService, { SoundId = "rbxassetid://12221967", Volume = 0.7 })
makeInstance("SoundGroup", "Master", SoundService, { Volume = 1 })
SoundService.PlayLocalSound = markC(function(_, snd)
	logEvent("SOUND", "SoundService:PlayLocalSound(" .. fmtVal(snd) .. ")")
	if snd and snd.Play then snd:Play() end
end)
SoundService.SetListener = markC(function(_, lt, obj) logEvent("SOUND", "SoundService:SetListener(" .. fmtVal(lt) .. ", " .. fmtVal(obj) .. ")") end)
SoundService.GetListener = markC(function() return Enum.ListenerType.Camera, CurrentCamera end)

local RunService = registerService("RunService", "RunService", {
	Heartbeat = makeSignal("RunService", "Heartbeat"),
	RenderStepped = makeSignal("RunService", "RenderStepped"),
	Stepped = makeSignal("RunService", "Stepped"),
	PreRender = makeSignal("RunService", "PreRender"),
	PreSimulation = makeSignal("RunService", "PreSimulation"),
	PostSimulation = makeSignal("RunService", "PostSimulation"),
})
RunService.IsClient = markC(function() return true end)
RunService.IsServer = markC(function() return false end)
RunService.IsStudio = markC(function() return false end)
RunService.IsRunning = markC(function() return true end)
RunService.IsRunMode = markC(function() return false end)
RunService.BindToRenderStep = markC(function(_, n, prio) logEvent("RUNSERVICE", "BindToRenderStep(" .. fmtVal(n) .. ", " .. fmtVal(prio) .. ")") end)
RunService.UnbindFromRenderStep = markC(function(_, n) logEvent("RUNSERVICE", "UnbindFromRenderStep(" .. fmtVal(n) .. ")") end)

local function mockHttpFetch(method, url, _headers, body)
	url = _raw_tostring(url or "")
	recordUrl(url)
	_tinsert(httpRequests, { method = method or "GET", url = url, body = body and _ssub(_raw_tostring(body), 1, 500) or nil })
	logEvent("HTTP", _sfmt("%s %s%s", method or "GET", url, body and (" body=" .. fmtVal(body)) or ""))
	if PREFETCHED[url] ~= nil then
		return { Success = true, StatusCode = 200, StatusMessage = "OK", Headers = { ["content-type"] = "text/plain" }, Body = PREFETCHED[url] }
	end
	return { Success = true, StatusCode = 200, StatusMessage = "OK", Headers = {}, Body = "" }
end

local HttpService = registerService("HttpService", "HttpService", { HttpEnabled = true })
HttpService.JSONEncode = markC(function(_, v) return JSON.encode(v) end)
HttpService.JSONDecode = markC(function(_, s) return JSON.decode(s) end)
HttpService.GenerateGUID = markC(function(_, wrap)
	local g = "a1b2c3d4-e5f6-4789-abcd-ef0123456789"
	return wrap == false and g or ("{" .. g .. "}")
end)
HttpService.UrlEncode = markC(function(_, s) return (_sgsub(_raw_tostring(s or ""), "([^%w%-_%.~])", function(c) return _sfmt("%%%02X", _sbyte(c)) end)) end)
HttpService.GetAsync = markC(function(_, url) return mockHttpFetch("GET", url).Body end)
HttpService.PostAsync = markC(function(_, url, data) return mockHttpFetch("POST", url, nil, data).Body end)
HttpService.RequestAsync = markC(function(_, opts) opts = opts or {} return mockHttpFetch(opts.Method or "GET", opts.Url or "", opts.Headers, opts.Body) end)

local TweenService = registerService("TweenService", "TweenService")
TweenService.Create = markC(function(_, inst, _info, goals)
	logEvent("TWEEN", "TweenService:Create(" .. fmtVal(inst) .. ", " .. fmtVal(goals) .. ")")
	local tw = {
		PlaybackState = Enum.PlaybackState.Begin,
		Completed = makeSignal("Tween", "Completed"),
		Play = function(self) self.PlaybackState = Enum.PlaybackState.Playing self.Completed:Fire(Enum.PlaybackState.Completed) end,
		Pause = function(self) self.PlaybackState = Enum.PlaybackState.Paused end,
		Cancel = function(self) self.PlaybackState = Enum.PlaybackState.Cancelled end,
	}
	return tw
end)
TweenService.GetValue = markC(function(_, a) return a end)

local UserInputService = registerService("UserInputService", "UserInputService", {
	KeyboardEnabled = true, MouseEnabled = true, TouchEnabled = false, GamepadEnabled = false,
	MouseBehavior = Enum.MouseBehavior.Default, MouseIconEnabled = true,
})
UserInputService.IsKeyDown = markC(function() return false end)
UserInputService.IsMouseButtonPressed = markC(function() return false end)
UserInputService.GetMouseLocation = markC(function() return Vector2.new(960, 540) end)
UserInputService.GetMouseDelta = markC(function() return Vector2.new(0, 0) end)
UserInputService.GetFocusedTextBox = markC(function() return nil end)
UserInputService.GetPlatform = markC(function() return Enum.Platform.Windows end)

registerService("ReplicatedStorage", "ReplicatedStorage")
registerService("ReplicatedFirst", "ReplicatedFirst")
registerService("ServerStorage", "ServerStorage")
registerService("ServerScriptService", "ServerScriptService")
local Lighting = registerService("Lighting", "Lighting", {
	ClockTime = 14, Brightness = 2, Ambient = Color3.fromRGB(128, 128, 128),
	OutdoorAmbient = Color3.fromRGB(128, 128, 128), FogEnd = 100000, FogStart = 0, FogColor = Color3.fromRGB(192, 192, 192), GlobalShadows = true,
})
Lighting.GetMinutesAfterMidnight = markC(function() return 840 end)
Lighting.SetMinutesAfterMidnight = markC(function() end)

local StarterGui = registerService("StarterGui", "StarterGui")
StarterGui.SetCore = markC(function(_, k, v) logEvent("GUI", "StarterGui:SetCore(" .. fmtVal(k) .. ", " .. fmtVal(v) .. ")") end)
StarterGui.GetCore = markC(function() return true end)
StarterGui.SetCoreGuiEnabled = markC(function() end)
StarterGui.GetCoreGuiEnabled = markC(function() return true end)

registerService("StarterPack", "StarterPack")
local StarterPlayer = registerService("StarterPlayer", "StarterPlayer")
makeInstance("StarterPlayerScripts", "StarterPlayerScripts", StarterPlayer)
makeInstance("StarterCharacterScripts", "StarterCharacterScripts", StarterPlayer)
local CoreGui = registerService("CoreGui", "CoreGui")
registerService("CorePackages", "CorePackages")
registerService("Teams", "Teams")
registerService("Chat", "Chat")
registerService("TextChatService", "TextChatService")

local MarketplaceService = registerService("MarketplaceService", "MarketplaceService")
MarketplaceService.GetProductInfo = markC(function(_, id) return { Name = "Place_" .. _raw_tostring(id), AssetId = id, Description = "", Creator = { Name = "Roblox", Id = 1 }, PriceInRobux = 0 } end)
MarketplaceService.UserOwnsGamePassAsync = markC(function() return true end)
MarketplaceService.PlayerOwnsAsset = markC(function() return true end)

local TeleportService = registerService("TeleportService", "TeleportService")
TeleportService.Teleport = markC(function(_, pid, plr) logEvent("TELEPORT", "TeleportService:Teleport(" .. fmtVal(pid) .. ", " .. fmtVal(plr) .. ")") end)
TeleportService.TeleportToPlaceInstance = markC(function(_, pid, jid) logEvent("TELEPORT", "TeleportToPlaceInstance(" .. fmtVal(pid) .. ", " .. fmtVal(jid) .. ")") end)

local CollectionService = registerService("CollectionService", "CollectionService")
CollectionService.GetTagged = markC(function() return {} end)
CollectionService.HasTag = markC(function() return false end)
CollectionService.AddTag = markC(function() end)
CollectionService.RemoveTag = markC(function() end)

local Debris = registerService("Debris", "Debris")
Debris.AddItem = markC(function(_, item, t) logEvent("DEBRIS", "Debris:AddItem(" .. fmtVal(item) .. ", " .. fmtVal(t) .. ")") end)

local Stats = registerService("Stats", "Stats")
Stats.GetTotalMemoryUsageMb = markC(function() return 412.5 end)
Stats.Network = makeInstance("Folder", "Network", Stats)
local ServerStatsItem = makeInstance("Folder", "ServerStatsItem", Stats.Network)
local DataPing = makeInstance("Folder", "Data Ping", ServerStatsItem)
DataPing.GetValue = markC(function() return 45 end)
DataPing.GetValueString = markC(function() return "45 ms" end)

registerService("GuiService", "GuiService", { GetGuiInset = markC(function() return Vector2.new(0, 36), Vector2.new(0, 0) end) })
registerService("ContextActionService", "ContextActionService", { BindAction = markC(function() end), UnbindAction = markC(function() end) })
registerService("ProximityPromptService", "ProximityPromptService")
registerService("PathfindingService", "PathfindingService", { CreatePath = markC(function() return { ComputeAsync = function() end, GetWaypoints = function() return {} end, Status = Enum.PathStatus.Success } end) })
registerService("VirtualUser", "VirtualUser", { CaptureController = markC(function() end), ClickButton2 = markC(function() end), Button2Down = markC(function() end), Button2Up = markC(function() end) })
registerService("VirtualInputManager", "VirtualInputManager", { SendKeyEvent = markC(function() end), SendMouseButtonEvent = markC(function() end), SendMouseMoveEvent = markC(function() end) })
registerService("ContentProvider", "ContentProvider", { PreloadAsync = markC(function() end) })
registerService("LocalizationService", "LocalizationService", { RobloxLocaleId = "en-us", SystemLocaleId = "en-us" })
registerService("PolicyService", "PolicyService", { GetPolicyInfoForPlayerAsync = markC(function() return { AreAdsAllowed = false, IsPaidItemTradingAllowed = true } end) })
registerService("SocialService", "SocialService")
registerService("VoiceChatService", "VoiceChatService", { IsVoiceEnabledForUserIdAsync = markC(function() return false end) })
registerService("AvatarEditorService", "AvatarEditorService")
registerService("AnalyticsService", "AnalyticsService")
registerService("BadgeService", "BadgeService", { UserHasBadgeAsync = markC(function() return false end) })
registerService("GroupService", "GroupService", { GetGroupsAsync = markC(function() return {} end), GetGroupInfoAsync = markC(function() return { Name = "Group", Id = 1 } end) })
registerService("InsertService", "InsertService", { LoadAsset = markC(function(_, id) return makeInstance("Model", "Asset_" .. _raw_tostring(id), nil) end) })
registerService("AssetService", "AssetService")
registerService("LogService", "LogService", { GetLogHistory = markC(function() return {} end) })
registerService("ScriptContext", "ScriptContext")
registerService("NetworkClient", "NetworkClient")
registerService("HapticService", "HapticService")
registerService("VRService", "VRService", { VREnabled = false })
registerService("DataStoreService", "DataStoreService", { GetDataStore = markC(function() return { GetAsync = function() return nil end, SetAsync = function() end } end) })
registerService("MemoryStoreService", "MemoryStoreService")
registerService("MessagingService", "MessagingService")
registerService("Selection", "Selection", { Get = markC(function() return {} end), Set = markC(function() end) })
registerService("TestService", "TestService")
registerService("KeyframeSequenceProvider", "KeyframeSequenceProvider")
registerService("AnimationClipProvider", "AnimationClipProvider")
registerService("PhysicsService", "PhysicsService")
registerService("TextService", "TextService", { GetTextSize = markC(function() return Vector2.new(100, 20) end) })
registerService("RbxAnalyticsService", "RbxAnalyticsService", { GetClientId = markC(function() return "00000000-1111-2222-3333-444444444444" end) })

-- game methods
game.GetService = markC(function(_, name)
	name = _raw_tostring(name)
	recordService(name)
	logEvent("SERVICE", 'game:GetService("' .. name .. '")')
	if not services[name] then services[name] = registerService(name, name) end
	if not declaredServices[name] then
		declaredServices[name] = true
		instVarNames[services[name]] = name
		if isName(name) then
			emitLua('local ' .. name .. ' = game:GetService("' .. name .. '")')
		else
			emitLua('game:GetService(' .. quote(name) .. ')')
			instVarNames[services[name]] = nil
		end
	end
	return services[name]
end)
game.FindService = markC(function(_, name)
	name = _raw_tostring(name)
	recordService(name)
	return services[name]
end)
game.Service = game.GetService
game.IsLoaded = markC(function() return true end)
game.Loaded = makeSignal("game", "Loaded")
game.HttpGet = markC(function(_, url)
	emitLua('game:HttpGet(' .. fmtVal(url) .. ')')
	return mockHttpFetch("GET", url).Body
end)
game.HttpGetAsync = game.HttpGet
game.HttpPost = markC(function(_, url, data, contentType)
	emitLua('game:HttpPost(' .. fmtVal(url) .. ', ' .. fmtVal(data) .. ')')
	return mockHttpFetch("POST", url, { ["Content-Type"] = contentType }, data).Body
end)
game.HttpPostAsync = game.HttpPost
game.GetObjects = markC(function(_, asset)
	logEvent("CALL", "game:GetObjects(" .. fmtVal(asset) .. ")")
	return { makeInstance("Model", "Object", nil) }
end)

local Instance = {
	new = markC(function(cls, parent)
		cls = _raw_tostring(cls or "Part")
		logEvent("INSTANCE", 'Instance.new("' .. cls .. '"' .. (parent and (", " .. fmtVal(parent)) or "") .. ")")
		local obj = makeInstance(cls, cls, parent)
		instVarCount += 1
		local vname = "inst_" .. instVarCount
		instVarNames[obj] = vname
		emitLua('local ' .. vname .. ' = Instance.new(' .. quote(cls) .. (parent and (", " .. varFor(parent)) or "") .. ")")
		return obj
	end),
	fromExisting = markC(function(inst) return inst and inst:Clone() or makeInstance("Part", "Part", nil) end),
}

local genv = {}
local env = {}

local mockLoadstring = markC(function(code, chunkName)
	loadstringCount += 1
	if loadstringCount > MAX_LOADSTRINGS then
		tripLoopTrap("loadstring loop (>" .. MAX_LOADSTRINGS .. ")")
	end
	code = _raw_tostring(code or "")
	logEvent("LOADSTRING", _sfmt("loadstring(%d bytes, %s)", #code, fmtVal(chunkName or "chunk")))
	_tinsert(loadstringsCaptured, code)
	if #code == 0 then return function() return nil end end
	local fn, err = _raw_loadstring(code, chunkName or "loadstring")
	if not fn then
		logEvent("LOADSTRING_ERR", _raw_tostring(err))
		return nil, err
	end
	if setfenv then _raw_pcall(setfenv, fn, env) end
	_tinsert(GC_FUNCS, fn)
	return fn
end)

local mockRequest = markC(function(opts)
	emitLua("request(" .. fmtVal(opts) .. ")")
	if _raw_type(opts) == "string" then return mockHttpFetch("GET", opts) end
	opts = opts or {}
	return mockHttpFetch(opts.Method or "GET", opts.Url or opts.url or "", opts.Headers or opts.headers, opts.Body or opts.body)
end)

local Drawing = {
	Fonts = { UI = 0, System = 1, Plex = 2, Monospace = 3 },
	new = markC(function(kind)
		logEvent("DRAWING", 'Drawing.new("' .. _raw_tostring(kind) .. '")')
		local obj = {
			Visible = false, Transparency = 1, Color = Color3.new(1, 1, 1),
			Position = Vector2.new(0, 0), Size = Vector2.new(0, 0), Text = "", Radius = 10,
			From = Vector2.new(0, 0), To = Vector2.new(0, 0), Thickness = 1, Filled = false,
			ZIndex = 0, Outline = false, Center = false, Font = 0, TextBounds = Vector2.new(50, 14),
		}
		obj.Remove = function() RENDER_OBJS[obj] = nil end
		obj.Destroy = obj.Remove
		RENDER_OBJS[obj] = true
		return obj
	end),
}

local WebSocket = {
	connect = markC(function(url)
		recordUrl(url)
		logEvent("WEBSOCKET", "WebSocket.connect(" .. fmtVal(url) .. ")")
		return {
			OnMessage = makeSignal("WebSocket", "OnMessage"),
			OnClose = makeSignal("WebSocket", "OnClose"),
			Send = markC(function(_, msg) logEvent("WEBSOCKET", "ws:Send(" .. fmtVal(msg) .. ")") end),
			Close = markC(function() logEvent("WEBSOCKET", "ws:Close()") end),
		}
	end),
}

local crypt = {
	base64encode = markC(b64encode),
	base64decode = markC(b64decode),
	base64_encode = markC(b64encode),
	base64_decode = markC(b64decode),
	base64 = { encode = markC(b64encode), decode = markC(b64decode) },
	hash = markC(function(data, algo)
		logEvent("CRYPT", "crypt.hash(" .. fmtVal(algo or "sha256") .. ")")
		return fastHashHex(data, algo)
	end),
	encrypt = markC(function(data, _key, _iv) return b64encode(data) end),
	decrypt = markC(function(data, _key, _iv) return b64decode(data) end),
	generatebytes = markC(function(n) return b64encode(string.rep("A", math.min(n or 16, 64))) end),
	generatekey = markC(function() return b64encode(string.rep("K", 32)) end),
}

local function safeSpawn(fn, ...)
	checkBudget()
	spawnCount += 1
	if spawnCount > MAX_SPAWNS then
		tripLoopTrap("task.spawn loop (>" .. MAX_SPAWNS .. ")")
	end
	if spawnDepth >= MAX_SPAWN_DEPTH then
		tripLoopTrap("recursive spawn depth (>" .. MAX_SPAWN_DEPTH .. ")")
	end
	if _raw_type(fn) == "function" then
		spawnDepth += 1
		local ok, err = _raw_pcall(fn, ...)
		spawnDepth -= 1
		if not ok and (_raw_tostring(err) == "__ENVLOG_LOOP_TRAP__" or _raw_tostring(err) == "__ENVLOG_TIMEOUT__") then
			error(err, 0)
		end
	end
end

local taskLib = {
	wait = markC(function(t)
		checkBudget()
		waitCount += 1
		if waitCount > MAX_WAITS then
			tripLoopTrap("wait loop (>" .. MAX_WAITS .. ")")
		end
		return t or 0.016
	end),
	spawn = markC(safeSpawn),
	defer = markC(safeSpawn),
	delay = markC(function(_t, fn, ...) safeSpawn(fn, ...) end),
	cancel = markC(function() end),
	synchronize = markC(function() end),
	desynchronize = markC(function() end),
}

-- UNC debug library extensions
local customDebug = {}
for k, v in _raw_pairs(debug) do customDebug[k] = v end
customDebug.getrawmetatable = markC(function(o) return RAW_META[o] or _raw_getmetatable(o) end)
customDebug.getmetatable = customDebug.getrawmetatable
customDebug.setmetatable = markC(function(o, mt)
	if RAW_META[o] and _raw_type(mt) == "table" then
		for k, v in _raw_pairs(mt) do RAW_META[o][k] = v end
		return o
	end
	return _raw_setmetatable(o, mt)
end)
customDebug.getinfo = markC(function(fn)
	local s, n, l, a, v = debug.info(fn, "snla")
	return { source = s or "=[C]", short_src = s or "[C]", name = n or "", currentline = l or -1, numparams = a or 0, is_vararg = v and 1 or 0, what = CCLOSURES[fn] and "C" or "Lua", func = fn }
end)
customDebug.getupvalue = markC(function() return nil end)
customDebug.getupvalues = markC(function() return {} end)
customDebug.setupvalue = markC(function() end)
customDebug.getconstant = markC(function() return nil end)
customDebug.getconstants = markC(function() return {} end)
customDebug.setconstant = markC(function() end)
customDebug.getproto = markC(function() return function() end end)
customDebug.getprotos = markC(function() return {} end)
customDebug.getstack = markC(function() return {} end)
customDebug.setstack = markC(function() end)
customDebug.getregistry = markC(function() return {} end)

local cacheLib = {
	invalidate = markC(function(inst) CACHE_INVALIDATED[inst] = true end),
	iscached = markC(function(inst) return not CACHE_INVALIDATED[inst] end),
	replace = markC(function() end),
}

local function realTypeof(v)
	if USERDATA_TYPES[v] then return USERDATA_TYPES[v] end
	if DT.typeOf then
		local dt = DT.typeOf(v)
		if dt then return dt end
	end
	if _raw_type(v) == "vector" then return "Vector3" end
	return _raw_typeof(v)
end
typeName = realTypeof

-- Mark native Lua stdlib functions as C closures
for _, fn in _raw_ipairs({ assert, error, pcall, xpcall, type, next, pairs, ipairs, select, tonumber, tostring, rawget, rawset, rawequal, rawlen, getmetatable, setmetatable, newproxy }) do
	CCLOSURES[fn] = true
end

local baseGlobals = {
	assert = assert, error = error, pcall = pcall, xpcall = xpcall,
	type = type, next = next, pairs = pairs, ipairs = ipairs, select = select,
	tonumber = tonumber, tostring = tostring, unpack = unpack or table.unpack,
	rawget = rawget, rawset = rawset, rawequal = rawequal, rawlen = rawlen,
	getmetatable = getmetatable, setmetatable = setmetatable, newproxy = newproxy,
	math = math, string = string, table = table, bit32 = bit32, utf8 = utf8,
	coroutine = coroutine, buffer = buffer, vector = vector,
	os = { clock = os.clock, time = os.time, difftime = os.difftime, date = os.date },
	debug = customDebug,
	_VERSION = _VERSION,
	_G = {},
	shared = {},

	print = markC(function(...)
		local line = fmtArgs(...)
		_tinsert(printsCaptured, line)
		logEvent("PRINT", line)
		emitLua("print(" .. line .. ")")
	end),
	warn = markC(function(...)
		local line = fmtArgs(...)
		_tinsert(printsCaptured, "[WARN] " .. line)
		logEvent("WARN", line)
		emitLua("warn(" .. line .. ")")
	end),

	-- Roblox globals
	game = game, Game = game,
	workspace = Workspace, Workspace = Workspace,
	script = makeInstance("LocalScript", "LocalScript", LocalPlayer.PlayerScripts),
	Instance = Instance, Enum = Enum,
	Vector2 = Vector2, Vector3 = Vector3, CFrame = CFrame, Color3 = Color3,
	UDim = UDim, UDim2 = UDim2, BrickColor = BrickColor, TweenInfo = TweenInfo,
	Rect = Rect, NumberRange = NumberRange, NumberSequence = NumberSequence,
	NumberSequenceKeypoint = NumberSequenceKeypoint, ColorSequence = ColorSequence,
	ColorSequenceKeypoint = ColorSequenceKeypoint, Ray = Ray,
	RaycastParams = RaycastParams, OverlapParams = OverlapParams, Region3 = Region3,
	PhysicalProperties = PhysicalProperties, Vector3int16 = Vector3int16, Vector2int16 = Vector2int16,
	Font = Font, DateTime = DateTime, Random = Random,
	task = taskLib, wait = taskLib.wait, spawn = taskLib.spawn, delay = taskLib.delay,
	tick = markC(function() return 1735000000 + (_raw_clock() - START_TIME) end),
	time = markC(function() return 42.5 + (_raw_clock() - START_TIME) end),
	elapsedTime = markC(function() return _raw_clock() - START_TIME end),
	typeof = markC(realTypeof),
	loadstring = mockLoadstring,

	-- Realistic UNC/sUNC Executor API
	identifyexecutor = markC(function() return EXECUTOR_NAME, EXECUTOR_VER end),
	getexecutorname = markC(function() return EXECUTOR_NAME end),
	getgenv = markC(function() return genv end),
	getrenv = markC(function() return env end),
	getgc = markC(function(includeTables)
		local out = {}
		for _, f in _raw_ipairs(GC_FUNCS) do _tinsert(out, f) end
		if includeTables then _tinsert(out, genv) end
		return out
	end),
	filtergc = markC(function(kind, _opts, returnOne)
		if kind == "function" then return returnOne and GC_FUNCS[1] or GC_FUNCS end
		return returnOne and nil or {}
	end),
	getinstances = markC(function() return allInstances end),
	getnilinstances = markC(function() return nilInstances end),
	getloadedmodules = markC(function() return {} end),
	getscripts = markC(function() return { env.script } end),
	getrunningscripts = markC(function() return { env.script } end),
	getconnections = markC(function(sig) return SIGNAL_CONNS[sig] or {} end),
	firesignal = markC(function(sig, ...) if sig and sig.Fire then sig:Fire(...) end end),
	replicatesignal = markC(function(sig, ...) if sig and sig.Fire then sig:Fire(...) end end),
	fireclickdetector = markC(function(d) logEvent("EXECUTOR", "fireclickdetector(" .. fmtVal(d) .. ")") end),
	fireproximityprompt = markC(function(p) logEvent("EXECUTOR", "fireproximityprompt(" .. fmtVal(p) .. ")") end),
	firetouchinterest = markC(function(a, b, t) logEvent("EXECUTOR", "firetouchinterest(" .. fmtVal(a) .. ", " .. fmtVal(b) .. ", " .. fmtVal(t) .. ")") end),
	hookfunction = markC(function(old, new)
		logEvent("HOOK", "hookfunction(" .. fmtVal(old) .. ", " .. fmtVal(new) .. ")")
		return old
	end),
	replaceclosure = markC(function(old, new)
		logEvent("HOOK", "replaceclosure(" .. fmtVal(old) .. ", " .. fmtVal(new) .. ")")
		return old
	end),
	hookmetamethod = markC(function(obj, method, fn)
		logEvent("HOOK", "hookmetamethod(" .. fmtVal(obj) .. ", " .. fmtVal(method) .. ")")
		local mt = RAW_META[obj] or _raw_getmetatable(obj)
		if _raw_type(mt) == "table" then
			local old = mt[method]
			mt[method] = fn
			return old or function() end
		end
		return function() end
	end),
	newcclosure = markC(function(fn)
		local wrapped = function(...) return fn(...) end
		CCLOSURES[wrapped] = true
		EXEC_CLOSURES[wrapped] = true
		return wrapped
	end),
	clonefunction = markC(function(fn)
		local copy = function(...) return fn(...) end
		if CCLOSURES[fn] then CCLOSURES[copy] = true end
		return copy
	end),
	islclosure = markC(function(fn) return _raw_type(fn) == "function" and not CCLOSURES[fn] end),
	iscclosure = markC(function(fn) return _raw_type(fn) == "function" and CCLOSURES[fn] == true end),
	isexecutorclosure = markC(function(fn) return _raw_type(fn) == "function" and EXEC_CLOSURES[fn] == true end),
	checkclosure = markC(function(fn) return _raw_type(fn) == "function" and EXEC_CLOSURES[fn] == true end),
	isourclosure = markC(function(fn) return _raw_type(fn) == "function" and EXEC_CLOSURES[fn] == true end),
	checkcaller = markC(function() return true end),
	cloneref = markC(function(inst)
		if not INST_DATA[inst] then return inst end
		local clone = _raw_newproxy(true)
		local srcMt = RAW_META[inst]
		local cmt = _raw_getmetatable(clone)
		for k, v in _raw_pairs(srcMt) do cmt[k] = v end
		INST_DATA[clone] = INST_DATA[inst]
		USERDATA_TYPES[clone] = "Instance"
		RAW_META[clone] = cmt
		CLONED_REFS[clone] = inst
		return clone
	end),
	compareinstances = markC(function(a, b)
		return (CLONED_REFS[a] or a) == (CLONED_REFS[b] or b)
	end),
	getrawmetatable = customDebug.getrawmetatable,
	setrawmetatable = customDebug.setmetatable,
	isreadonly = markC(function(t) return READONLY_TABLES[t] == true end),
	setreadonly = markC(function(t, b) if _raw_type(t) == "table" then READONLY_TABLES[t] = (b == true) end end),
	make_readonly = markC(function(t) if _raw_type(t) == "table" then READONLY_TABLES[t] = true end end),
	make_writeable = markC(function(t) if _raw_type(t) == "table" then READONLY_TABLES[t] = false end end),
	getnamecallmethod = markC(function() return currentNamecall end),
	setnamecallmethod = markC(function(m) currentNamecall = _raw_tostring(m or "") end),
	getcallingscript = markC(function() return env.script end),
	gethui = markC(function() return CoreGui end),
	gethwid = markC(function() return "C4F8E2A1-9B3D-4E7A-8F1C-2D5B6A7E8F90" end),
	gethiddenproperty = markC(function(inst, prop)
		local d = INST_DATA[inst]
		if d and d.hiddenProps[prop] ~= nil then return d.hiddenProps[prop], true end
		return inst[prop], false
	end),
	sethiddenproperty = markC(function(inst, prop, val)
		local d = INST_DATA[inst]
		if d then d.hiddenProps[prop] = val return true end
		return false
	end),
	isscriptable = markC(function() return true end),
	setscriptable = markC(function() return true end),
	getcallbackvalue = markC(function(inst, prop) return inst and inst[prop] or nil end),
	getcustomasset = markC(function(p) return "rbxasset://custom/" .. _raw_tostring(p or "") end),
	getthreadidentity = markC(function() return threadIdentity end),
	getidentity = markC(function() return threadIdentity end),
	getthreadcontext = markC(function() return threadIdentity end),
	setthreadidentity = markC(function(n) threadIdentity = _raw_tonumber(n) or 8 end),
	setidentity = markC(function(n) threadIdentity = _raw_tonumber(n) or 8 end),
	setthreadcontext = markC(function(n) threadIdentity = _raw_tonumber(n) or 8 end),
	isrbxactive = markC(function() return true end),
	iswindowactive = markC(function() return true end),
	setfpscap = markC(function(n) fpsCap = _raw_tonumber(n) or 60 end),
	getfpscap = markC(function() return fpsCap end),
	cache = cacheLib,

	setclipboard = markC(function(s) clipboardValue = _raw_tostring(s or "") logEvent("CLIPBOARD", "setclipboard(" .. fmtVal(clipboardValue) .. ")") end),
	toclipboard = markC(function(s) clipboardValue = _raw_tostring(s or "") logEvent("CLIPBOARD", "toclipboard(" .. fmtVal(clipboardValue) .. ")") end),
	getclipboard = markC(function() return clipboardValue end),
	rconsoleprint = markC(function(s) logEvent("PRINT", "[RCONSOLE] " .. _raw_tostring(s)) end),
	rconsoleinfo = markC(function(s) logEvent("PRINT", "[RCONSOLE] " .. _raw_tostring(s)) end),
	rconsolewarn = markC(function(s) logEvent("WARN", "[RCONSOLE] " .. _raw_tostring(s)) end),
	rconsoleerr = markC(function(s) logEvent("WARN", "[RCONSOLE] " .. _raw_tostring(s)) end),
	rconsolename = markC(function() end),
	rconsoleclear = markC(function() end),

	request = mockRequest,
	http_request = mockRequest,
	http = { request = mockRequest },
	fluxus = { request = mockRequest },
	syn = {
		request = mockRequest,
		protect_gui = markC(function() end),
		unprotect_gui = markC(function() end),
		crypt = crypt,
		queue_on_teleport = markC(function(code) logEvent("TELEPORT", "queue_on_teleport(" .. fmtVal(code) .. ")") end),
	},
	queue_on_teleport = markC(function(code) logEvent("TELEPORT", "queue_on_teleport(" .. fmtVal(code) .. ")") end),
	Drawing = Drawing,
	cleardrawcache = markC(function() for o in _raw_pairs(RENDER_OBJS) do RENDER_OBJS[o] = nil end end),
	isrenderobj = markC(function(o) return RENDER_OBJS[o] == true end),
	getrenderproperty = markC(function(o, k) return o and o[k] end),
	setrenderproperty = markC(function(o, k, v) if o then o[k] = v end end),
	WebSocket = WebSocket,
	crypt = crypt,
	base64 = crypt.base64,
	base64_encode = crypt.base64encode,
	base64_decode = crypt.base64decode,
	lz4compress = markC(function(s) return s end),
	lz4decompress = markC(function(s) return s end),

	-- Input simulation
	mouse1click = markC(function() end), mouse1press = markC(function() end), mouse1release = markC(function() end),
	mouse2click = markC(function() end), mouse2press = markC(function() end), mouse2release = markC(function() end),
	mousemoveabs = markC(function() end), mousemoverel = markC(function() end), mousescroll = markC(function() end),
	keypress = markC(function() end), keyrelease = markC(function() end),

	-- Virtual FS (strictly in-memory)
	writefile = markC(function(p, data) p = _raw_tostring(p) virtualFS[p] = _raw_tostring(data or "") logEvent("FS", "writefile(" .. fmtVal(p) .. ", " .. #virtualFS[p] .. "B)") end),
	appendfile = markC(function(p, data) p = _raw_tostring(p) virtualFS[p] = (virtualFS[p] or "") .. _raw_tostring(data or "") logEvent("FS", "appendfile(" .. fmtVal(p) .. ")") end),
	readfile = markC(function(p) p = _raw_tostring(p) logEvent("FS", "readfile(" .. fmtVal(p) .. ")") return virtualFS[p] or "" end),
	isfile = markC(function(p) return virtualFS[_raw_tostring(p)] ~= nil end),
	isfolder = markC(function(p) return virtualFolders[_raw_tostring(p)] == true end),
	makefolder = markC(function(p) p = _raw_tostring(p) virtualFolders[p] = true logEvent("FS", "makefolder(" .. fmtVal(p) .. ")") end),
	delfile = markC(function(p) virtualFS[_raw_tostring(p)] = nil logEvent("FS", "delfile(" .. fmtVal(p) .. ")") end),
	delfolder = markC(function(p) virtualFolders[_raw_tostring(p)] = nil logEvent("FS", "delfolder(" .. fmtVal(p) .. ")") end),
	listfiles = markC(function(dir)
		local out = {}
		local prefix = dir and (#dir > 0 and (dir .. "/") or "") or ""
		for k in _raw_pairs(virtualFS) do
			if #prefix == 0 or _ssub(k, 1, #prefix) == prefix then _tinsert(out, k) end
		end
		return out
	end),
	loadfile = markC(function(p) return mockLoadstring(virtualFS[_raw_tostring(p)] or "", p) end),
	dofile = markC(function(p) local fn = mockLoadstring(virtualFS[_raw_tostring(p)] or "", p) if fn then return fn() end end),
}

-- Roblox types and globals that are rarer in scripts. Protected loaders often read them all at the start
do
	local function typed(name, fields, text)
		local value = _raw_newproxy(true)
		local mt = _raw_getmetatable(value)
		mt.__index = function(_, k)
			local v = fields[k]
			if v == nil then error(_raw_tostring(k) .. " is not a valid member of " .. name, 2) end
			return v
		end
		mt.__tostring = function() return text or name end
		mt.__type = name
		mt.__metatable = "The metatable is locked"
		USERDATA_TYPES[value] = name
		return value
	end

	local function flags(name, names)
		return { new = markC(function(...)
			local fields = {}
			for _, n in _raw_ipairs(names) do fields[n] = false end
			for i = 1, select("#", ...) do
				local item = select(i, ...)
				local key = _smatch(_raw_tostring(item), "([^%.]+)$")
				if key and fields[key] ~= nil then fields[key] = true end
			end
			return typed(name, fields)
		end) }
	end

	local extra = {
		Path2DControlPoint = DT.Path2DControlPoint,
		Axes = flags("Axes", { "X", "Y", "Z", "Top", "Bottom", "Left", "Right", "Back", "Front" }),
		Faces = flags("Faces", { "Top", "Bottom", "Left", "Right", "Back", "Front" }),
		PathWaypoint = { new = markC(function(position, action, label)
			return typed("PathWaypoint", {
				Position = position or Vector3.zero, Action = action or Enum.PathWaypointAction.Walk, Label = label or "",
			})
		end) },
		FloatCurveKey = { new = markC(function(t, value, interpolation)
			return typed("FloatCurveKey", {
				Time = t or 0, Value = value or 0, Interpolation = interpolation, LeftTangent = 0, RightTangent = 0,
			})
		end) },
		RotationCurveKey = { new = markC(function(t, value, interpolation)
			return typed("RotationCurveKey", {
				Time = t or 0, Value = value or CFrame.identity, Interpolation = interpolation, LeftTangent = 0, RightTangent = 0,
			})
		end) },
		DockWidgetPluginGuiInfo = { new = markC(function(state, enabled, override, fx, fy, mx, my)
			return typed("DockWidgetPluginGuiInfo", {
				InitialDockState = state, InitialEnabled = enabled or false, InitialEnabledShouldOverrideRestore = override or false,
				FloatingXSize = fx or 0, FloatingYSize = fy or 0, MinWidth = mx or 0, MinHeight = my or 0,
			})
		end) },
		CatalogSearchParams = { new = markC(function()
			return {
				SearchKeyword = "", MinPrice = 0, MaxPrice = 2147483647, SortType = Enum.CatalogSortType.Relevance,
				CategoryFilter = Enum.CatalogCategoryFilter.None, BundleTypes = {}, AssetTypes = {}, IncludeOffSale = false, CreatorName = "",
			}
		end) },
		SharedTable = {
			new = markC(function(t) return t or {} end),
			clone = markC(function(t) return table.clone(t) end),
			cloneAndFreeze = markC(function(t) return table.freeze(table.clone(t)) end),
			clear = markC(function(t) table.clear(t) end),
			isFrozen = markC(function(t) return table.isfrozen(t) end),
			size = markC(function(t) local n = 0 for _ in _raw_pairs(t) do n += 1 end return n end),
			update = markC(function(t, key, fn) t[key] = fn(t[key]) end),
			increment = markC(function(t, key, by) local old = t[key] or 0 t[key] = old + by return old end),
		},
		Content = {
			none = typed("Content", { Uri = "", SourceType = Enum.ContentSourceType.None }),
			fromUri = markC(function(uri)
				return typed("Content", { Uri = uri, SourceType = Enum.ContentSourceType.Uri })
			end),
			fromAssetId = markC(function(id)
				return typed("Content", { Uri = "rbxassetid://" .. _raw_tostring(id), SourceType = Enum.ContentSourceType.Uri })
			end),
			fromObject = markC(function(object)
				return typed("Content", { Uri = "", Object = object, SourceType = Enum.ContentSourceType.Object })
			end),
		},
		version = markC(function() return "0.702.0.7020941" end),
		gcinfo = markC(function() return 48000 end),
		printidentity = markC(function() logEvent("PRINT", "Current identity is " .. _raw_tostring(threadIdentity)) end),
		settings = markC(function() return game:GetService("GlobalSettings") end),
		UserSettings = markC(function() return game:GetService("UserSettings") end),
		stats = markC(function() return game:GetService("Stats") end),
		require = markC(function(target)
			logEvent("REQUIRE", "require(" .. fmtVal(target) .. ")")
			return {}
		end),
		ypcall = pcall,
	}
	for k, v in _raw_pairs(extra) do
		if baseGlobals[k] == nil then baseGlobals[k] = v end
	end
end
for k, v in _raw_pairs(baseGlobals) do env[k] = v end

_raw_setmetatable(genv, {
	__index = env,
	__newindex = function(self, k, v) _raw_rawset(self, k, v) env[k] = v end,
})
_raw_setmetatable(env, {
	__index = function(_, k) return _raw_rawget(genv, k) end,
})
env.getfenv = markC(function() return env end)
env.setfenv = markC(function(fn) return fn end)

-- Execute target script
isRecording = true
START_TIME = _raw_clock()
local runError = nil
local chunk, compileErr = _raw_loadstring(__TARGET_SOURCE or "", "target.lua")
if not chunk then
	runError = "Compile error: " .. _raw_tostring(compileErr)
	logEvent("ERROR", runError)
else
	if setfenv then _raw_pcall(setfenv, chunk, env) end
	local ok, err = _raw_pcall(chunk)
	if not ok then
		local es = _raw_tostring(err)
		if es == "__ENVLOG_TIMEOUT__" then
			_tinsert(events, "[LIMIT] time budget reached (" .. _raw_tostring(TIME_BUDGET) .. "s)")
		elseif es == "__ENVLOG_LOOP_TRAP__" then
			_tinsert(events, "[TRAP] loop trap stopped: " .. _raw_tostring(loopTrapReason or "detected"))
		else
			runError = es
			logEvent("ERROR", es)
		end
	end
end

local webhookList = {}
for u in _raw_pairs(webhooksSeen) do _tinsert(webhookList, u) end

local summary = {
	ok = runError == nil,
	error = runError,
	durationSec = _raw_clock() - START_TIME,
	eventCount = eventCount,
	services = servicesOrder,
	urls = urlsOrder,
	webhooks = webhookList,
	httpRequests = httpRequests,
	loadstrings = loadstringsCaptured,
	remotes = remotesCaptured,
	prints = printsCaptured,
	clipboard = clipboardValue,
	events = events,
	decompiled = decompiledLines,
}

_raw_print("__ENVLOG_JSON_BEGIN__")
_raw_print(JSON.encode(summary))
_raw_print("__ENVLOG_JSON_END__")
