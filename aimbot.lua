--[[
aimbot.lua（重構版，依 功能與實現.md 架構）
Q 自動射擊（按住 E 才射、開鏡 0.5 秒）／E 按住瞄準／Z 透視（頭上只顯示血量+武器）／X 畫線
F 快速近戰（卡塔納類，再按切回原武器）／V Fly／B 穿牆／N 緊急隱藏／. 重置
U 遠模型藏載（預設開）／P 面板
顏色：紅看得見我／黃移動20步看得見／綠看不見／藍隊友
架構：Config → State → Cache → Weapon → Team → Entity → Visibility
      → UI → Input → Render(Aim/ESP/Lines) → Perf → MainLoop
2026-12-29 每日優化：瞄準部位短快取（每幀只驗 1 次 LOS、被擋即重選）
      ＋準心射線參數重用，減少瞄準/自動射擊熱路徑的射線與配置。未實測。
2026-12-30 每日優化（查別人做法）：ESP 實例池化重用——Highlight/頭上標籤
      不再 Destroy 又重建，改 Enabled 開關重用（官方：增刪 Highlight 會
      幾何重建、改屬性輕量）；TextLabel/Humanoid 引用快取，不每幀找子物件；
      沒按 E 不做目標選擇。未實測。
2026-12-31 每日新功能：左下狀態列尾端加 FPS 數字（用既有 frameAvg，
      0.25 秒更新一次、零額外每幀成本，方便分辨卡頓是腳本還是硬體，
      配合 N 緊急隱藏前後對照）；自己血量 <=35 時狀態列變紅提醒
      （該找掩體/用 medkit），血量只在狀態列更新時檢查。未實測。
2027-01-01 每日優化：顏色重算分攤多幀——原本所有敵人的顏色快取同幀
      建立、同幀過期，每 0.1 秒有一幀重算全部人的 LOS（非紅還連帶
      BFS 預瞄），形成週期性尖峰幀；改每幀最多重算 A0=6／A1=4／
      A2=3 個，其餘先用舊顏色下一幀再算，過期時間自然錯開。
      新出現的敵人（無快取）不受限直接算，不會沒顏色。未實測。
]]

-- ===== Config =====
local Config = {
	maxDistance = 1500,
	preaimSteps = 20,
	scopeTime = 0.5,
	intervals = {entity = 0.25, color = 0.1, preaim = 0.5, farScan = 5, text = 0.25, cleanup = 5},
	colors = {
		red = Color3.fromRGB(255, 60, 60),
		yellow = Color3.fromRGB(255, 220, 0),
		green = Color3.fromRGB(60, 220, 80),
		team = Color3.fromRGB(60, 120, 255),
	},
}

-- ===== Services / State =====
local Players = game:GetService("Players")
local UserInputService = game:GetService("UserInputService")
local RunService = game:GetService("RunService")
local VirtualInputManager = game:GetService("VirtualInputManager")
local Player = Players.LocalPlayer

local State = {
	box = false, lines = false, autoShoot = false, farModels = true,
	fly = false, noclip = false, hidden = false, lowHp = false, flyVel = nil, flyGyro = nil, prevTool = nil, aimRange = 1,
	locked = nil, aimStartAt = nil, lastShot = 0,
	quality = 0, frameAvg = 1 / 30, bfsStep = 10,
	savedMouseBehavior = nil, savedMouseIcon = nil,
}
local Timers = {entity = 0, team = 0, farScan = 0, cleanup = 0, quality = 0,
	label = 0, idleLabel = 0, espText = 0, rebuild = 0, noclip = 0}
local Cache = {entities = nil, color = {}, preaim = {}, katanaSeen = {}, katanaCd = {}, aimPart = nil}
local markedTeammates = {}
local highlights, espLabels, farHidden = {}, {}, {}
local errorState = {untilAt = 0, lastAt = 0, count = 0, lastText = "", backoffUntil = 0, sameCount = 0}

-- 連線生命週期：重跑先斷舊版
_G.AimbotRunId = (_G.AimbotRunId or 0) + 1
local myRunId = _G.AimbotRunId
if _G.AimbotConnections then
	for _, c in ipairs(_G.AimbotConnections) do pcall(function() c:Disconnect() end) end
end
_G.AimbotConnections = {}
local connections, guiConnections = _G.AimbotConnections, {}
pcall(function() RunService:UnbindFromRenderStep("Aimbot") end)

-- ===== Weapon =====
local Weapon = {name = "", profile = {speed = 0, gravity = 0, interval = 0.12, part = "head"}, cache = {}}
-- 武器大全（55 把，Season 4；間隔依 wiki 統計，投射物速度為估計）
local WEAPON_PROFILES = {
	-- Primary
	{"assault rifle", 0, 0, 0.10, "head"}, {"bow", 200, 1, 0.25, "head"},
	{"shotgun", 0, 0, 0.70, "body"}, {"burst rifle", 0, 0, 0.60, "head"},
	{"rpg", 150, 1, 0.25, "body"}, {"wildcat", 0, 0, 0.06, "head"},
	{"crossbow", 250, 0.7, 1.00, "head"}, {"gunblade", 0, 0, 0.75, "body"},
	{"sniper", 0, 0, 1.50, "head"}, {"flamethrower", 0, 0, 0.05, "body"},
	{"energy rifle", 0, 0, 0.30, "head"}, {"grenade launcher", 120, 1, 0.60, "body"},
	{"minigun", 0, 0, 0.05, "body"}, {"paintball", 200, 0.5, 0.15, "head"},
	{"permafrost", 0, 0, 0.15, "head"}, {"distortion", 140, 0.5, 0.70, "body"},
	{"scepter", 120, 0.5, 0.50, "body"},
	-- Secondary
	{"handgun", 0, 0, 0.13, "head"}, {"flare", 140, 1, 0.25, "body"},
	{"shorty", 0, 0, 0.12, "body"}, {"uzi", 0, 0, 0.07, "head"},
	{"revolver", 0, 0, 0.40, "head"}, {"daggers", 220, 0.5, 0.60, "head"},
	{"energy pistols", 0, 0, 0.03, "head"}, {"slingshot", 180, 1, 0.10, "head"},
	{"spray", 0, 0, 0.08, "body"}, {"exogun", 160, 0.5, 0.60, "body"},
	{"warper", 140, 0.5, 0.50, "body"}, {"glass cannon", 0, 0, 1.00, "head"},
	-- Melee（不自動射）
	{"fists", 0, 0, 999, "body"}, {"chainsaw", 0, 0, 999, "body"},
	{"knife", 0, 0, 999, "body"}, {"katana", 0, 0, 999, "body"},
	{"battle axe", 0, 0, 999, "body"}, {"scythe", 0, 0, 999, "body"},
	{"spear", 0, 0, 999, "body"}, {"riot shield", 0, 0, 999, "body"},
	{"trowel", 0, 0, 999, "body"}, {"maul", 0, 0, 999, "body"},
	{"glast shard", 0, 0, 999, "body"},
	-- Utility（不自動射）
	{"grenade", 0, 0, 999, "body"}, {"smoke", 0, 0, 999, "body"},
	{"flashbang", 0, 0, 999, "body"}, {"freeze ray", 0, 0, 999, "body"},
	{"molotov", 0, 0, 999, "body"}, {"medkit", 0, 0, 999, "body"},
	{"holodome", 0, 0, 999, "body"}, {"jump pad", 0, 0, 999, "body"},
	{"satchel", 0, 0, 999, "body"}, {"subspace tripmine", 0, 0, 999, "body"},
	{"war horn", 0, 0, 999, "body"}, {"warpstone", 0, 0, 999, "body"},
	{"grappler", 0, 0, 999, "body"}, {"elixir", 0, 0, 999, "body"},
	{"rng dice", 0, 0, 999, "body"},
}
local DEFAULT_PROFILE = Weapon.profile
local ALT_AIM_WORDS = {"bow", "crossbow", "slingshot"}
function Weapon.altAim()
	for _, w in ipairs(ALT_AIM_WORDS) do
		if string.find(Weapon.name, w, 1, true) then return true end
	end
	return false
end
function Weapon.update()
	local tool = Player.Character and Player.Character:FindFirstChildOfClass("Tool")
	local name = tool and string.lower(tool.Name) or ""
	if name == Weapon.name then return end
	Weapon.name = name
	local cached = Weapon.cache[name]
	if cached then Weapon.profile = cached return end
	Weapon.profile = DEFAULT_PROFILE
	for _, p in ipairs(WEAPON_PROFILES) do
		if string.find(name, p[1], 1, true) then
			Weapon.profile = {speed = p[2], gravity = p[3], interval = p[4], part = p[5]}
			break
		end
	end
	Weapon.cache[name] = Weapon.profile
end

-- ===== Team =====
local Team = {}
function Team.isTeammate(other)
	local mine, theirs = Player:GetAttribute("TeamID"), other:GetAttribute("TeamID")
	if mine ~= nil and theirs ~= nil then return mine == theirs end
	if markedTeammates[other.UserId] then return true end
	if Player.Team ~= nil and other.Team == Player.Team then return true end
	return Player.TeamColor ~= nil and other.TeamColor == Player.TeamColor
		and Player.TeamColor ~= BrickColor.new("White")
end
function Team.detect()
	local previous = markedTeammates
	markedTeammates = {}
	local root = Player.Character and Player.Character:FindFirstChild("HumanoidRootPart")
	if not root then return end
	local others, total = {}, 1
	for _, other in ipairs(Players:GetPlayers()) do
		if other ~= Player then
			local char = other.Character
			local hum = char and char:FindFirstChildOfClass("Humanoid")
			local oroot = char and char:FindFirstChild("HumanoidRootPart")
			if hum and hum.Health > 0 and oroot then
				local d = (oroot.Position - root.Position).Magnitude
				if d <= Config.maxDistance then
					total += 1
					table.insert(others, {player = other, dist = d})
				end
			end
		end
	end
	table.sort(others, function(a, b) return a.dist < b.dist end)
	local low, high = math.floor(total / 2), math.ceil(total / 2)
	local teammateOthers
	if low == high then
		teammateOthers = low - 1
	else
		local gapLow = (others[low] and others[low].dist or math.huge) - (others[low - 1] and others[low - 1].dist or 0)
		local gapHigh = (others[high] and others[high].dist or math.huge) - (others[high - 1] and others[high - 1].dist or 0)
		teammateOthers = (gapLow >= gapHigh) and (low - 1) or (high - 1)
	end
	local boundaryGap = (others[teammateOthers + 1] and others[teammateOthers + 1].dist or math.huge)
		- (others[teammateOthers] and others[teammateOthers].dist or 0)
	-- 混合/分布不均防誤判：斷層要夠大、且隊友群本身要緊湊，否則不標
	local innerSpread = (others[teammateOthers] and others[teammateOthers].dist or 0)
		- (others[1] and others[1].dist or 0)
	if boundaryGap < 50 or boundaryGap < innerSpread * 0.5 then markedTeammates = previous; return end
	if teammateOthers > 0 and others[teammateOthers].dist > 250 then markedTeammates = previous; return end
	-- 穩定性：同一組結果連續兩次偵測都一樣才真的標，避免分布瞬間變化誤判
	local ids = {}
	for i = 1, math.min(teammateOthers, #others) do ids[#ids + 1] = others[i].player.UserId end
	table.sort(ids)
	local key = table.concat(ids, ",")
	if Team.lastKey == key then
		for _, id in ipairs(ids) do markedTeammates[id] = true end
	else
		Team.lastKey = key
		markedTeammates = Team.confirmed or {}
		return
	end
	Team.confirmed = markedTeammates
end

-- ===== Entity =====
local Entity = {}
local function myRoot()
	return Player.Character and Player.Character:FindFirstChild("HumanoidRootPart")
end
local headCache = {char = nil, head = nil, root = nil}
local function myHeadPos()
	local char = Player.Character
	if headCache.char ~= char then
		headCache = {char = char,
			head = char and char:FindFirstChild("Head"),
			root = char and char:FindFirstChild("HumanoidRootPart")}
	end
	if headCache.head and headCache.head.Parent then return headCache.head.Position end
	return headCache.root and headCache.root.Parent and headCache.root.Position or nil
end
function Entity.collect()
	local list, root = {}, myRoot()
	if not root then return list end
	for _, other in ipairs(Players:GetPlayers()) do
		if other ~= Player then
			local char = other.Character
			local hum = char and char:FindFirstChildOfClass("Humanoid")
			local oroot = char and char:FindFirstChild("HumanoidRootPart")
			local head = char and char:FindFirstChild("Head")
			if hum and hum.Health > 0 and oroot
				and (oroot.Position - root.Position).Magnitude <= Config.maxDistance then
				table.insert(list, {character = char, root = oroot, head = head or oroot,
					hum = hum, teammate = Team.isTeammate(other)})
			end
		end
	end
	local entities = workspace:FindFirstChild("ShootingRangeEntities")
	for _, obj in ipairs(entities and entities:GetChildren() or {}) do
		if obj:IsA("Model") and string.find(string.lower(obj.Name), "dummy") then
			local hum = obj:FindFirstChildOfClass("Humanoid")
			local oroot = obj:FindFirstChild("HumanoidRootPart") or obj.PrimaryPart
			if oroot and (not hum or hum.Health > 0)
				and (oroot.Position - root.Position).Magnitude <= Config.maxDistance then
				table.insert(list, {character = obj, root = oroot, hum = hum,
					head = obj:FindFirstChild("Head") or oroot, teammate = false})
			end
		end
	end
	return list
end
function Entity.get(now)
	if not Cache.entities or now - Timers.entity >= Config.intervals.entity then
		Cache.entities, Timers.entity = Entity.collect(), now
	end
	local list = {}
	for _, p in ipairs(Cache.entities) do
		if p.character and p.character.Parent and p.root.Parent
			and not (p.hum and (not p.hum.Parent or p.hum.Health <= 0)) then
			table.insert(list, p)
		end
	end
	return list
end

-- ===== Visibility（紅黃綠）=====
local Visibility = {}
local rayParams = RaycastParams.new()
rayParams.FilterType = Enum.RaycastFilterType.Exclude
local function losToMe(target, fromPos)
	local myPos = myHeadPos()
	if not myPos then return false end
	rayParams.FilterDescendantsInstances = Player.Character
		and {target.character, Player.Character} or {target.character}
	return workspace:Raycast(fromPos, myPos - fromPos, rayParams) == nil
end
local dirsCache = {}
local function bfsPreaim(target, now)
	local cached = Cache.preaim[target.character]
	local ttl = State.quality == 2 and 1 or Config.intervals.preaim
	if cached and now - cached.time < ttl then return cached.result end
	local start, step = target.head.Position, State.bfsStep
	local queue, head, visited, result = {{pos = start, dist = 0}}, 1, {["0,0"] = true}, false
	local dirs = dirsCache[step]
	if not dirs then
		dirs = {Vector3.new(step,0,0), Vector3.new(-step,0,0), Vector3.new(0,0,step), Vector3.new(0,0,-step)}
		dirsCache[step] = dirs
	end
	rayParams.FilterDescendantsInstances = Player.Character
		and {target.character, Player.Character} or {target.character}
	while head <= #queue and not result do
		local node = queue[head]; head += 1
		if node.dist > 0 and losToMe(target, node.pos) then result = true break end
		for _, dir in ipairs(dirs) do
			local nextPos, nextDist = node.pos + dir, node.dist + step
			local off = nextPos - start
			if nextDist <= Config.preaimSteps
				and math.sqrt(off.X^2 + off.Z^2) <= Config.preaimSteps then
				local key = math.round(off.X/step) .. "," .. math.round(off.Z/step)
				if not visited[key] then
					visited[key] = true
					if workspace:Raycast(node.pos, dir, rayParams) == nil then
						table.insert(queue, {pos = nextPos, dist = nextDist})
					end
				end
			end
		end
	end
	Cache.preaim[target.character] = {time = now, result = result}
	return result
end
-- 顏色重算預算（2027-01-01）：所有敵人的顏色快取原本同幀建立、同幀
-- 過期，每 0.1 秒就有一幀要重算全部人的 LOS，非紅的還連帶觸發 BFS
-- 預瞄（0.5 秒 TTL 也同步過期），形成週期性尖峰幀、規律頓一下。
-- 改成每幀最多重算 N 個（FPS 越低 N 越小），其餘先回舊顏色、下一幀
-- 再算；重算過的人 TTL 從那一幀起算，過期時間自然錯開、不會餓死
-- （先算的先過期、排在前面）。新出現的敵人沒有快取可回，不受預算
-- 限制直接算，確保不會沒顏色；隊友藍色不耗預算。
local colorBudget = 0
function Visibility.beginFrame()
	colorBudget = State.quality == 2 and 3 or State.quality == 1 and 4 or 6
end
function Visibility.colorOf(target, now)
	if target.teammate then return Config.colors.team, "team" end
	local cached = Cache.color[target.character]
	local ttl = State.quality == 2 and 0.3 or State.quality == 1 and 0.2 or Config.intervals.color
	if cached and now - cached.time < ttl then return cached.color, cached.kind end
	if cached and colorBudget <= 0 then return cached.color, cached.kind end
	colorBudget -= 1
	local color, kind
	if losToMe(target, target.head.Position) then
		color, kind = Config.colors.red, "red"
	elseif bfsPreaim(target, now) then
		color, kind = Config.colors.yellow, "yellow"
	else
		color, kind = Config.colors.green, "green"
	end
	Cache.color[target.character] = {time = now, color = color, kind = kind}
	return color, kind
end

-- ===== UI =====
local UI = {gui = nil, label = nil, panel = nil, lines = {}, crossH = nil, crossV = nil, rows = {}}
local playerGui = Player:WaitForChild("PlayerGui")
local oldGui = playerGui:FindFirstChild("AimbotStatus")
if oldGui then oldGui:Destroy() end
-- 不清別人角色上的 Highlight（可能是遊戲自己的）；自己的 ESP 池重跑時由新版接管
local function makeLabel(parent, pos, size, text, textSize)
	local l = Instance.new("TextLabel")
	l.Position, l.Size, l.Text, l.TextSize = pos, size, text, textSize
	l.BackgroundTransparency, l.Font, l.ZIndex = 1, Enum.Font.GothamBold, 21
	l.TextColor3 = Color3.fromRGB(255,255,255)
	l.Parent = parent
	return l
end
function UI.build()
	for _, c in ipairs(guiConnections) do pcall(function() c:Disconnect() end) end
	guiConnections, UI.rows, UI.lines, UI.crossH, UI.crossV, UI.panel, UI.label = {}, {}, {}, nil, nil, nil, nil
	if UI.gui then UI.gui:Destroy() end
	if State.savedMouseBehavior then UserInputService.MouseBehavior = State.savedMouseBehavior end
	if State.savedMouseIcon ~= nil then UserInputService.MouseIconEnabled = State.savedMouseIcon end

	local gui = Instance.new("ScreenGui")
	gui.Name, gui.IgnoreGuiInset, gui.ResetOnSpawn, gui.DisplayOrder = "AimbotStatus", true, false, 999
	gui.Parent = playerGui
	UI.gui = gui

	local label = makeLabel(gui, UDim2.new(0,10,1,-110), UDim2.fromOffset(560,22), "", 13)
	label.AnchorPoint, label.TextXAlignment = Vector2.new(0,1), Enum.TextXAlignment.Left
	label.TextStrokeColor3, label.TextStrokeTransparency, label.ZIndex = Color3.new(0,0,0), 0, 10
	label.BackgroundColor3, label.BackgroundTransparency = Color3.new(0,0,0), 0.5
	UI.label = label

	for _, spec in ipairs({{"crossH",18,2},{"crossV",2,18}}) do
		local f = Instance.new("Frame")
		f.AnchorPoint, f.Size = Vector2.new(0.5,0.5), UDim2.fromOffset(spec[2], spec[3])
		f.BackgroundColor3, f.BorderSizePixel, f.ZIndex, f.Visible = Color3.fromRGB(255,0,255), 0, 11, false
		f.Parent = gui
		UI[spec[1]] = f
	end

	local panel = Instance.new("Frame")
	panel.AnchorPoint, panel.Position, panel.Size = Vector2.new(0.5,0.5), UDim2.fromScale(0.5,0.5), UDim2.fromOffset(300,190)
	panel.BackgroundColor3, panel.BackgroundTransparency, panel.BorderSizePixel = Color3.fromRGB(25,25,30), 0.1, 0
	panel.ZIndex, panel.Visible, panel.Parent = 20, false, gui
	Instance.new("UICorner", panel).CornerRadius = UDim.new(0,10)
	UI.panel = panel
	makeLabel(panel, UDim2.fromOffset(0,0), UDim2.new(1,0,0,36), "[SET]", 22)

	local function row(y, name, getText, minus, plus)
		local l = makeLabel(panel, UDim2.fromOffset(12,y), UDim2.fromOffset(170,32), "", 16)
		l.TextXAlignment = Enum.TextXAlignment.Left
		UI.rows[name] = {label = l, getText = getText}
		for _, b in ipairs({{190,"-",minus},{240,"+",plus}}) do
			local btn = Instance.new("TextButton")
			btn.Position, btn.Size, btn.Text, btn.TextSize = UDim2.fromOffset(b[1],y), UDim2.fromOffset(40,32), b[2], 20
			btn.BackgroundColor3, btn.TextColor3, btn.Font = Color3.fromRGB(55,55,65), Color3.new(1,1,1), Enum.Font.GothamBold
			btn.BorderSizePixel, btn.ZIndex, btn.Parent = 0, 21, panel
			Instance.new("UICorner", btn).CornerRadius = UDim.new(0,6)
			table.insert(guiConnections, btn.MouseButton1Click:Connect(b[3]))
		end
	end
	row(48, "preaim", function() return "預瞄步數 ["..Config.preaimSteps.."]" end,
		function() Config.preaimSteps = math.max(0, Config.preaimSteps - 5) end,
		function() Config.preaimSteps += 5 end)
	row(92, "mapDist", function() return "地圖距離 ["..Config.maxDistance.."]" end,
		function() Config.maxDistance = math.max(50, Config.maxDistance - 50) end,
		function() Config.maxDistance += 50 end)
	row(136, "weapon", function() return "武器自動 ["..(Weapon.name ~= "" and Weapon.name or "無").."]" end,
		function() end, function() end)
end
function UI.statusText(aimHeld)
	-- 只在狀態列更新間隔（0.25 秒）被呼叫：FPS 用既有 frameAvg 換算、
	-- 自己血量在這裡順便檢查，兩者都不增加每幀成本。
	local hum = Player.Character and Player.Character:FindFirstChildOfClass("Humanoid")
	State.lowHp = hum ~= nil and hum.Health > 0 and hum.Health <= 35
	local fps = math.min(999, math.floor(1 / math.max(State.frameAvg, 0.001) + 0.5))
	local function tf(v) return v and "T" or "F" end
	return string.format("自動射擊:%s 自動瞄準:%s 透視:%s 畫線:%s Fly:%s 穿牆:%s [A%d]",
		tf(State.autoShoot), tf(aimHeld), tf(State.box), tf(State.lines),
		tf(State.fly), tf(State.noclip), State.quality) .. " Yx" .. State.aimRange
		.. " " .. fps .. "FPS"
end
local function statusColor(aimHeld)
	-- 低血量紅色優先於瞄準綠色：先活下來再瞄
	if State.lowHp then return Color3.fromRGB(255, 80, 80) end
	return aimHeld and Color3.fromRGB(144, 238, 144) or Color3.new(1, 1, 1)
end
function UI.line(i)
	if not UI.lines[i] or not UI.lines[i].Parent then
		local f = Instance.new("Frame")
		f.AnchorPoint, f.BorderSizePixel, f.ZIndex, f.Parent = Vector2.new(0.5,0.5), 0, 5, UI.gui
		UI.lines[i] = f
	end
	return UI.lines[i]
end

-- ===== Far models =====
local FarModels = {}
local function restoreModel(obj, data)
	for part, value in pairs(data.saved) do
		if part.Parent and part.LocalTransparencyModifier == 1 then
			part.LocalTransparencyModifier = value
		end
	end
end
function FarModels.restoreAll()
	for obj, data in pairs(farHidden) do restoreModel(obj, data) end
	farHidden = {}
end
function FarModels.scan(now)
	local hideDistance = State.quality == 2 and 800 or State.quality == 1 and 1100 or Config.maxDistance
	if State.farModels and now - Timers.farScan > Config.intervals.farScan then
		Timers.farScan = now
		local root = myRoot()
		if root then
			for obj, data in pairs(farHidden) do
				for part in pairs(data.saved) do
					if part.Parent and part.LocalTransparencyModifier ~= 1 then
						part.LocalTransparencyModifier = 1
					end
				end
			end
			for _, obj in ipairs(workspace:GetChildren()) do
				if obj:IsA("Model") and obj ~= Player.Character
					and not Players:GetPlayerFromCharacter(obj) and not farHidden[obj] then
					local pivot = obj:GetPivot()
					if (pivot.Position - root.Position).Magnitude > hideDistance then
						local saved = {}
						for _, part in ipairs(obj:GetDescendants()) do
							if part:IsA("BasePart") then
								saved[part] = part.LocalTransparencyModifier
								part.LocalTransparencyModifier = 1
							end
						end
						farHidden[obj] = {pos = pivot.Position, saved = saved}
					end
				end
			end
			for obj, data in pairs(farHidden) do
				if (data.pos - root.Position).Magnitude <= hideDistance then
					restoreModel(obj, data)
					farHidden[obj] = nil
				end
			end
		end
	end
	if not State.farModels and next(farHidden) ~= nil then FarModels.restoreAll() end
end

-- ===== Aim / Shoot =====
local Aim = {}
local function aimPartOf(target, now)
	-- 部位短快取：選好後 TTL 內每幀只驗這一個部位還看不看得見（1 次射線），
	-- 被擋/換目標/換武器部位類型/TTL 到期才重掃優先序（最多 4 次射線）。
	-- FPS 越低 TTL 越長（A0 0.12s／A1 0.2s／A2 0.3s），代價是更高優先部位
	-- 剛露出來時最多晚 TTL 才切過去；瞄準本身仍是簡單版直接瞄目前位置。
	local ttl = State.quality == 2 and 0.3 or State.quality == 1 and 0.2 or 0.12
	local cached = Cache.aimPart
	if cached and cached.character == target.character
		and cached.profilePart == Weapon.profile.part
		and cached.part.Parent and now - cached.time < ttl
		and losToMe(target, cached.part.Position) then
		return cached.part
	end
	local order = Weapon.profile.part == "body"
		and {"UpperTorso","Torso","HumanoidRootPart","Head"}
		or {"Head","UpperTorso","Torso","HumanoidRootPart"}
	local chosen = target.head
	for _, name in ipairs(order) do
		local part = target.character:FindFirstChild(name)
		if part and losToMe(target, part.Position) then chosen = part break end
	end
	Cache.aimPart = {character = target.character, part = chosen,
		profilePart = Weapon.profile.part, time = now}
	return chosen
end
local function katanaDeflecting(target)
	local tool = target.character and target.character:FindFirstChildOfClass("Tool")
	if not tool or not string.find(string.lower(tool.Name), "katana") then
		Cache.katanaSeen[target.character] = nil
		return false
	end
	local myPos = myHeadPos()
	if myPos then
		local toMe = myPos - target.head.Position
		if toMe.Magnitude > 0.01 and target.head.CFrame.LookVector:Dot(toMe.Unit) <= 0 then
			return false
		end
	end
	local hum = target.character:FindFirstChildOfClass("Humanoid")
	local animator = hum and hum:FindFirstChildOfClass("Animator")
	if animator then
		for _, track in ipairs(animator:GetPlayingAnimationTracks()) do
			local name = string.lower(track.Animation and track.Animation.Name or "")
			if string.find(name, "deflect") or string.find(name, "block") then Cache.katanaCd[target.character] = os.clock(); return true end
		end
	end
	if target.character:GetAttribute("Deflecting") or tool:GetAttribute("Deflecting") then Cache.katanaCd[target.character] = os.clock(); return true end
	local now = os.clock()
	Cache.katanaSeen[target.character] = Cache.katanaSeen[target.character] or now
	return now - Cache.katanaSeen[target.character] < 1
end
local crosshairParams = RaycastParams.new()
crosshairParams.FilterType = Enum.RaycastFilterType.Exclude
local crosshairFilterCamera, crosshairFilterCharacter = nil, nil
local function crosshairOn(camera, target)
	-- 重用同一份 RaycastParams，只在相機/自己角色換了才重設過濾清單，
	-- 不再每幀新建參數物件（自動射擊判定每幀都會走到這裡）。
	if crosshairFilterCamera ~= camera or crosshairFilterCharacter ~= Player.Character then
		crosshairFilterCamera, crosshairFilterCharacter = camera, Player.Character
		crosshairParams.FilterDescendantsInstances =
			Player.Character and {camera, Player.Character} or {camera}
	end
	local hit = workspace:Raycast(camera.CFrame.Position, camera.CFrame.LookVector * Config.maxDistance, crosshairParams)
	return hit ~= nil and hit.Instance:IsDescendantOf(target.character)
end
function Aim.selectTarget(list, camera)
	local target, bestRank, bestScreen = nil, 99, math.huge
	for _, p in ipairs(list) do
		if p.kind == "red" or p.kind == "yellow" then
			-- 紅 > 黃：鎖定的黃也要讓給紅，鎖定只在同色內優先
			local rank = p.kind == "red" and (p.character == State.locked and 0 or 1)
				or (p.character == State.locked and 2 or 3)
			local toEnemy = p.head.Position - camera.CFrame.Position
			local dist = toEnemy.Magnitude
			if dist <= Config.maxDistance then
				local cosA = math.clamp(camera.CFrame.LookVector:Dot(toEnemy.Unit), -1, 1)
				local sinA = math.sqrt(1 - cosA * cosA)
				local pos, onScreen = camera:WorldToViewportPoint(p.head.Position)
				local screenDist = (Vector2.new(pos.X, pos.Y) - camera.ViewportSize / 2).Magnitude
				local autoSin = math.clamp(50 / math.max(dist, 1), 0.25, 1) * State.aimRange
				if cosA > 0 and sinA <= autoSin and onScreen
					and (rank < bestRank or rank == bestRank and screenDist < bestScreen) then
					target, bestRank, bestScreen = p, rank, screenDist
				end
			end
		end
	end
	State.locked = target and target.character or nil
	return target
end
function Aim.apply(camera, target, now)
	local part = aimPartOf(target, now)
	local aimPoint = part.Position
	if Weapon.profile.speed > 0 then
		local travel = (part.Position - camera.CFrame.Position).Magnitude / Weapon.profile.speed
		aimPoint += part.AssemblyLinearVelocity * travel
			+ Vector3.new(0, 0.5 * workspace.Gravity * Weapon.profile.gravity * travel^2, 0)
	end
	camera.CFrame = CFrame.lookAt(camera.CFrame.Position, aimPoint)
	if State.autoShoot and State.aimStartAt and now - State.aimStartAt >= Config.scopeTime
		and not katanaDeflecting(target) and crosshairOn(camera, target)
		and now - State.lastShot >= Weapon.profile.interval * 0.7 then
		State.lastShot = now
		local vp = camera.ViewportSize
		VirtualInputManager:SendMouseButtonEvent(vp.X/2, vp.Y/2, 0, true, game, 0)
		task.delay(0.04, function()
			VirtualInputManager:SendMouseButtonEvent(vp.X/2, vp.Y/2, 0, false, game, 0)
		end)
	end
end

-- ===== Render: ESP + Lines =====
local Render = {}
local seenHl, seenLabel = {}, {}
function Render.esp(list, now)
	-- 實例池化重用（2026-12-30，查官方做法）：增刪 Highlight 會觸發幾何
	-- 重建、可能卡頓，改屬性/Enabled 輕量；所以 Z 開關、敵人離開名單
	-- （死亡/超過 1500/變隊友）都只 Enabled=false 隱藏、保留重用，
	-- 角色本身消失才在 cleanup 真的 Destroy 釋放。
	-- highlights[char]={hl,kind}、espLabels[char]={bb,tl}：kind/TextLabel
	-- 都快取，顏色沒變不重寫屬性、每幀不 FindFirstChildOfClass。
	table.clear(seenHl); table.clear(seenLabel)
	if State.box then
		local updateText = now - Timers.espText > Config.intervals.text
		if updateText then Timers.espText = now end
		for _, p in ipairs(list) do
			seenHl[p.character] = true
			local entry = highlights[p.character]
			if not entry or not entry.hl.Parent then
				local hl = Instance.new("Highlight")
				hl.DepthMode, hl.OutlineTransparency, hl.Parent =
					Enum.HighlightDepthMode.AlwaysOnTop, 0, p.character
				entry = {hl = hl, kind = nil}
				highlights[p.character] = entry
			end
			if not entry.hl.Enabled then entry.hl.Enabled = true end
			if entry.kind ~= p.kind then
				entry.kind = p.kind
				entry.hl.FillColor, entry.hl.OutlineColor = p.color, p.color
				entry.hl.FillTransparency = p.teammate and 0.7 or 0.5
			end
			if not p.teammate then
				seenLabel[p.character] = true
				local label = espLabels[p.character]
				if not label or not label.bb.Parent then
					local bb = Instance.new("BillboardGui")
					bb.Size, bb.StudsOffset, bb.AlwaysOnTop, bb.Parent =
						UDim2.fromOffset(120,30), Vector3.new(0,2.5,0), true, p.head
					local tl = Instance.new("TextLabel")
					tl.Size, tl.BackgroundTransparency, tl.TextSize = UDim2.fromScale(1,1), 1, 13
					tl.Font, tl.TextStrokeTransparency, tl.Parent = Enum.Font.GothamBold, 0, bb
					label = {bb = bb, tl = tl}
					espLabels[p.character] = label
				end
				if not label.bb.Enabled then label.bb.Enabled = true end
				if updateText then
					local tool = p.character:FindFirstChildOfClass("Tool")
					local cd = Cache.katanaCd[p.character]
					local cdText = cd and (4 - (now - cd)) > 0
						and string.format(" 刀CD%.1f", 4 - (now - cd)) or ""
					local text = string.format("%dHP%s%s",
						p.hum and math.floor(p.hum.Health) or 0,
						tool and (" " .. tool.Name) or "", cdText)
					if label.tl.Text ~= text then label.tl.Text = text end
					if label.tl.TextColor3 ~= p.color then label.tl.TextColor3 = p.color end
				end
			end
		end
	end
	for char, entry in pairs(highlights) do
		if not seenHl[char] and entry.hl.Enabled then entry.hl.Enabled = false end
	end
	for char, label in pairs(espLabels) do
		if not seenLabel[char] and label.bb.Enabled then label.bb.Enabled = false end
	end
end
function Render.lines(list, camera, preAimPoint)
	local size, center = UI.gui.AbsoluteSize, UI.gui.AbsoluteSize / 2
	local function toScreen(pos)
		local p = camera:WorldToViewportPoint(pos)
		return Vector2.new(p.X, p.Y), p.Z
	end
	if State.lines then
		local pos, z = toScreen(preAimPoint)
		UI.crossH.Visible, UI.crossV.Visible = z > 0, z > 0
		UI.crossH.Position, UI.crossV.Position = UDim2.fromOffset(pos.X,pos.Y), UDim2.fromOffset(pos.X,pos.Y)
	else
		UI.crossH.Visible, UI.crossV.Visible = false, false
	end
	local used = 0
	if State.lines then
		for _, p in ipairs(list) do
			if not p.teammate then
				local pos, z = toScreen(p.head.Position)
				if z < 0 then pos = center - (pos - center) end
				pos = Vector2.new(math.clamp(pos.X,0,size.X), math.clamp(pos.Y,0,size.Y))
				used += 1
				local diff, f = pos - center, UI.line(used)
				f.Visible, f.BackgroundColor3 = true, p.color
				f.Position = UDim2.fromOffset((center.X+pos.X)/2, (center.Y+pos.Y)/2)
				f.Size = UDim2.fromOffset(diff.Magnitude, 2)
				f.Rotation = math.deg(math.atan2(diff.Y, diff.X))
			end
		end
	end
	for i = used + 1, #UI.lines do UI.lines[i].Visible = false end
end

-- ===== Fly / Noclip =====
local function stopFly()
	if State.flyVel then State.flyVel:Destroy(); State.flyVel = nil end
	if State.flyGyro then State.flyGyro:Destroy(); State.flyGyro = nil end
end
local noclipCache = {char = nil, saved = {}}
local function setNoclip(on)
	local char = Player.Character
	if not char then return end
	if noclipCache.char ~= char then noclipCache = {char = char, saved = {}} end
	if on then
		for _, part in ipairs(char:GetDescendants()) do
			if part:IsA("BasePart") and noclipCache.saved[part] == nil then
				noclipCache.saved[part] = part.CanCollide
				part.CanCollide = false
			end
		end
	else
		-- 只還原我們改過的零件到原本狀態，不把原本不可碰撞的設回 true
		for part, original in pairs(noclipCache.saved) do
			if part.Parent then part.CanCollide = original end
		end
		noclipCache.saved = {}
	end
end
local function updateFly(camera)
	local root = myRoot()
	if not root then return end
	if not State.flyVel or State.flyVel.Parent ~= root then
		stopFly()
		State.flyVel = Instance.new("BodyVelocity")
		State.flyVel.MaxForce = Vector3.new(1e6, 1e6, 1e6)
		State.flyVel.P = 1e4
		State.flyVel.Parent = root
		State.flyGyro = Instance.new("BodyGyro")
		State.flyGyro.MaxTorque = Vector3.new(1e6, 1e6, 1e6)
		State.flyGyro.P = 1e4
		State.flyGyro.Parent = root
	end
	local cf = camera.CFrame
	local move = Vector3.zero
	if UserInputService:IsKeyDown(Enum.KeyCode.W) then move += cf.LookVector end
	if UserInputService:IsKeyDown(Enum.KeyCode.S) then move -= cf.LookVector end
	if UserInputService:IsKeyDown(Enum.KeyCode.D) then move += cf.RightVector end
	if UserInputService:IsKeyDown(Enum.KeyCode.A) then move -= cf.RightVector end
	if UserInputService:IsKeyDown(Enum.KeyCode.Space) then move += Vector3.yAxis end
	if UserInputService:IsKeyDown(Enum.KeyCode.LeftControl) then move -= Vector3.yAxis end
	State.flyVel.Velocity = move.Magnitude > 0 and move.Unit * 50 or Vector3.zero
	State.flyGyro.CFrame = CFrame.lookAt(root.Position, root.Position + cf.LookVector)
end

-- ===== Reset / Input =====
local function hideEsp()
	-- 只隱藏不銷毀，池化重用（見 Render.esp）；角色消失才由 cleanup 釋放
	for _, entry in pairs(highlights) do entry.hl.Enabled = false end
	for _, label in pairs(espLabels) do label.bb.Enabled = false end
end
local function resetAll()
	State.box, State.lines, State.autoShoot, State.locked, State.aimStartAt = false, false, false, nil, nil
	State.fly, State.noclip, State.hidden, State.lowHp = false, false, false, false
	stopFly(); setNoclip(false)
	if UI.gui then UI.gui.Enabled = true end
	State.lastShot, State.quality, State.frameAvg, State.bfsStep = 0, 0, 1/30, 10
	markedTeammates, Cache.color, Cache.preaim, Cache.katanaSeen, Cache.entities, Cache.aimPart = {}, {}, {}, {}, nil, nil
	for k in pairs(Timers) do Timers[k] = 0 end
	errorState = {untilAt = 0, lastAt = 0, count = 0, lastText = "", backoffUntil = 0, sameCount = 0}
	hideEsp()
	FarModels.restoreAll()
	for _, f in ipairs(UI.lines) do f.Visible = false end
	if UI.crossH then UI.crossH.Visible, UI.crossV.Visible = false, false end
	if UI.panel then UI.panel.Visible = false end
	UserInputService.MouseBehavior = State.savedMouseBehavior or Enum.MouseBehavior.LockCenter
	if State.savedMouseIcon ~= nil then UserInputService.MouseIconEnabled = State.savedMouseIcon end
end
-- F 快速近戰：卡塔納/刀/鐮刀/斧/拳歸納一類，自動拿出來揮，再按切回原武器
local MELEE_WORDS = {"katana", "knife", "scythe", "battle axe", "fists", "chainsaw", "spear", "riot shield", "trowel", "maul", "glast shard"}
local function findMeleeTool()
	local char = Player.Character
	local backpack = Player:FindFirstChildOfClass("Backpack")
	for _, container in ipairs({char, backpack}) do
		if container then
			for _, tool in ipairs(container:GetChildren()) do
				if tool:IsA("Tool") then
					local name = string.lower(tool.Name)
					for _, word in ipairs(MELEE_WORDS) do
						if string.find(name, word, 1, true) then return tool end
					end
				end
			end
		end
	end
	return nil
end
local function quickMelee()
	local char = Player.Character
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	if not hum then return end
	local current = char:FindFirstChildOfClass("Tool")
	local melee = findMeleeTool()
	if not melee then return end
	if current == melee then
		if State.prevTool and State.prevTool.Parent then hum:EquipTool(State.prevTool) end
		return
	end
	State.prevTool = current
	hum:EquipTool(melee)
	task.delay(0.05, function()
		if melee.Parent == char then melee:Activate() end
	end)
end

table.insert(connections, Players.PlayerAdded:Connect(function() Cache.entities = nil end))
table.insert(connections, Players.PlayerRemoving:Connect(function() Cache.entities = nil end))
table.insert(connections, UserInputService.InputBegan:Connect(function(input, processed)
	if _G.AimbotRunId ~= myRunId or processed then return end
	local key = input.KeyCode
	if key == Enum.KeyCode.Z then
		State.box = not State.box
		-- 只隱藏自己的 ESP 池，不再銷毀別人角色上的 Highlight（可能誤刪遊戲自己的）
		if not State.box then hideEsp() end
	elseif key == Enum.KeyCode.X then
		State.lines = not State.lines
		if not State.lines then
			for _, f in ipairs(UI.lines) do f.Visible = false end
			if UI.crossH then UI.crossH.Visible, UI.crossV.Visible = false, false end
		end
	elseif key == Enum.KeyCode.U and not Weapon.altAim() then
		State.farModels = not State.farModels
	elseif key == Enum.KeyCode.Q then
		State.autoShoot = not State.autoShoot
	elseif key == Enum.KeyCode.P and UI.panel then
		UI.panel.Visible = not UI.panel.Visible
		if UI.panel.Visible then
			State.savedMouseBehavior, State.savedMouseIcon =
				UserInputService.MouseBehavior, UserInputService.MouseIconEnabled
			UserInputService.MouseBehavior, UserInputService.MouseIconEnabled =
				Enum.MouseBehavior.Default, true
		else
			UserInputService.MouseBehavior = State.savedMouseBehavior or Enum.MouseBehavior.LockCenter
			UserInputService.MouseIconEnabled = State.savedMouseIcon
		end
	elseif key == Enum.KeyCode.V then
		State.fly = not State.fly
		if not State.fly then stopFly() end
	elseif key == Enum.KeyCode.B then
		State.noclip = not State.noclip
		setNoclip(State.noclip)
	elseif key == Enum.KeyCode.N then
		State.hidden = not State.hidden
		if UI.gui then UI.gui.Enabled = not State.hidden end
		if State.hidden then
			hideEsp()
			for _, f in ipairs(UI.lines) do f.Visible = false end
			if State.flyVel then State.flyVel.Velocity = Vector3.zero end
		end
	elseif key == Enum.KeyCode.Y then
		-- Y 循環自瞄範圍倍率：0.5 → 1 → 1.5 → 2 → 0.5
		State.aimRange = State.aimRange >= 2 and 0.5 or State.aimRange + 0.5
	elseif key == Enum.KeyCode.F then
		quickMelee()
	elseif key == Enum.KeyCode.Period then
		resetAll()
	end
end))

-- ===== Perf / MainLoop =====
local function updateQuality(now, deltaTime)
	if deltaTime and deltaTime > 0 then
		State.frameAvg = State.frameAvg * 0.8 + deltaTime * 0.2
	end
	if now - Timers.quality > 2 then
		Timers.quality = now
		local fps = 1 / math.max(State.frameAvg, 0.001)
		State.quality = fps < 15 and 2 or fps < 25 and 1 or 0
		State.bfsStep = State.quality == 2 and 20 or State.quality == 1 and 14 or 10
	end
end
local function cleanup(now)
	if now - Timers.cleanup <= Config.intervals.cleanup then return end
	Timers.cleanup = now
	for char, e in pairs(Cache.color) do
		if not char.Parent or (e.time and now - e.time > 5) then Cache.color[char] = nil end
	end
	for char, e in pairs(Cache.preaim) do
		if not char.Parent or (e.time and now - e.time > 5) then Cache.preaim[char] = nil end
	end
	if Cache.aimPart and not Cache.aimPart.character.Parent then Cache.aimPart = nil end
	for obj in pairs(farHidden) do if not obj.Parent then farHidden[obj] = nil end end
	-- 池化 ESP 只在角色/實例真的消失時才 Destroy 釋放（Enabled=false 仍佔
	-- Highlight 255 上限的名額，1V20 約 20 個遠低於上限，但不能無限累積）
	for char, entry in pairs(highlights) do
		if not char.Parent or not entry.hl.Parent then
			entry.hl:Destroy(); highlights[char] = nil
		end
	end
	for char, label in pairs(espLabels) do
		if not char.Parent or not label.bb.Parent then
			label.bb:Destroy(); espLabels[char] = nil
		end
	end
	-- 池上限保護：超過 100 先釋放已隱藏的（Highlight 上限 255）
	for _, pool in ipairs({highlights, espLabels}) do
		local count = 0
		for _ in pairs(pool) do count += 1 end
		if count > 100 then
			for char, entry in pairs(pool) do
				if count <= 100 then break end
				local inst = entry.hl or entry.bb
				if not inst.Enabled then inst:Destroy(); pool[char] = nil; count -= 1 end
			end
		end
	end
end
-- 自動換彈/切槍：彈藥屬性讀得到才動作（名稱各武器可能不同，逐一試）
local lastReloadAt = 0
local function autoReload(now)
	if now - lastReloadAt < 1 then return end
	local char = Player.Character
	local tool = char and char:FindFirstChildOfClass("Tool")
	if not tool or Weapon.profile.interval >= 999 then return end
	local ammo = tool:GetAttribute("Ammo") or tool:GetAttribute("AmmoCount")
		or tool:GetAttribute("CurrentAmmo") or tool:GetAttribute("Magazine")
	if type(ammo) ~= "number" then return end
	if ammo <= 0 then
		-- 空彈先切副武器（背包第一把非近戰），沒有才換彈
		local backpack = Player:FindFirstChildOfClass("Backpack")
		local hum = char:FindFirstChildOfClass("Humanoid")
		if backpack and hum then
			for _, other in ipairs(backpack:GetChildren()) do
				if other:IsA("Tool") then hum:EquipTool(other); lastReloadAt = now; return end
			end
		end
	end
	if ammo <= 3 then
		lastReloadAt = now
		VirtualInputManager:SendKeyEvent(true, Enum.KeyCode.R, false, game)
		task.delay(0.05, function()
			VirtualInputManager:SendKeyEvent(false, Enum.KeyCode.R, false, game)
		end)
	end
end

local function mainLoop(deltaTime)
	if _G.AimbotRunId ~= myRunId then return end
	local now = os.clock()
	local camera = workspace.CurrentCamera
	if not camera then return end
	if not UI.gui or not UI.gui.Parent then
		if now - Timers.rebuild < 1 then return end
		Timers.rebuild = now
		UI.build()
	end
	if State.hidden then return end
	updateQuality(now, deltaTime)
	cleanup(now)
	FarModels.scan(now)
	Weapon.update()
	autoReload(now)
	local aimHeld = UserInputService:IsKeyDown(Weapon.altAim() and Enum.KeyCode.U or Enum.KeyCode.E)
	if aimHeld and not State.aimStartAt then State.aimStartAt = now
	elseif not aimHeld then State.aimStartAt = nil end
	if UI.panel and UI.panel.Visible then
		UserInputService.MouseBehavior, UserInputService.MouseIconEnabled =
			Enum.MouseBehavior.Default, true
	end
	if State.fly then updateFly(camera) end
	if State.noclip and now - Timers.noclip > 0.5 then Timers.noclip = now; setNoclip(true) end
	local anyOn = State.box or State.lines or aimHeld or State.autoShoot
	if anyOn then
		local interval = next(markedTeammates) ~= nil and 30 or 5
		if now - Timers.team > interval then Timers.team = now; Team.detect() end
	end
	if not anyOn and not (UI.panel and UI.panel.Visible) then
		if now - Timers.idleLabel > Config.intervals.text then
			Timers.idleLabel = now
			local text = UI.statusText(aimHeld)
			if UI.label.Text ~= text then UI.label.Text = text end
			UI.label.TextColor3 = statusColor(aimHeld)
		end
		return
	end
	local list = Entity.get(now)
	Visibility.beginFrame()
	for _, p in ipairs(list) do p.color, p.kind = Visibility.colorOf(p, now) end
	if not aimHeld then State.locked = nil end
	-- 沒按住 E 不選目標：只開透視/畫線時不必每幀算 sin/螢幕距離
	local target = aimHeld and Aim.selectTarget(list, camera) or nil
	local preAimPoint = camera.CFrame.Position + camera.CFrame.LookVector * 50
	if aimHeld and target and not (UI.panel and UI.panel.Visible) then
		Aim.apply(camera, target, now)
	end
	if UI.panel and UI.panel.Visible then
		for _, item in pairs(UI.rows) do
			if item.label.Parent then item.label.Text = item.getText() end
		end
	end
	if now - Timers.label > Config.intervals.text and now > errorState.untilAt then
		Timers.label = now
		local text = UI.statusText(aimHeld)
		if UI.label.Text ~= text then UI.label.Text = text end
	end
	UI.label.TextColor3 = statusColor(aimHeld)
	Render.esp(list, now)
	Render.lines(list, camera, preAimPoint)
end

-- 重生：舊角色狀態清掉，noclip/fly 依開關在新角色重新套用
table.insert(connections, Player.CharacterAdded:Connect(function()
	State.locked, State.prevTool, Cache.aimPart, State.lowHp = nil, nil, nil, false
	stopFly()
	task.defer(function()
		if State.noclip then setNoclip(true) end
	end)
end))
-- 解鎖所有武器（本地嘗試）：武器擁有權在伺服器，本地只能改 UI 標記/複製模板，
-- 不保證能真的開火造成傷害；噴火器正式解鎖 400 Keys。
local ALL_WEAPONS = {"Assault Rifle","Bow","Shotgun","Burst Rifle","RPG","Wildcat","Crossbow","Gunblade","Sniper","Flamethrower","Energy Rifle","Grenade Launcher","Minigun","Paintball Gun","Permafrost","Distortion","Scepter","Handgun","Flare Gun","Shorty","Uzi","Revolver","Daggers","Energy Pistols","Slingshot","Spray","Exogun","Warper","Glass Cannon","Fists","Chainsaw","Knife","Katana","Battle Axe","Scythe","Spear","Riot Shield","Trowel","Maul","Glast Shard","Grenade","Smoke Grenade","Flashbang","Freeze Ray","Molotov","Medkit","Holodome","Jump Pad","Satchel","Subspace Tripmine","War Horn","Warpstone","Grappler","Elixir","RNG Dice"}
local function unlockAllWeapons()
	local wanted = {}
	for _, name in ipairs(ALL_WEAPONS) do wanted[string.lower(name)] = name end
	local backpack = Player:FindFirstChildOfClass("Backpack")
	local have = {}
	if backpack then
		for _, tool in ipairs(backpack:GetChildren()) do have[string.lower(tool.Name)] = true end
	end
	local cloned = 0
	for _, container in ipairs({game:GetService("ReplicatedStorage"), Player:FindFirstChild("PlayerGui")}) do
		if container then
			for _, obj in ipairs(container:GetDescendants()) do
				if obj:IsA("Tool") and wanted[string.lower(obj.Name)]
					and not have[string.lower(obj.Name)] and backpack then
					local copy = obj:Clone()
					copy.Parent = backpack
					have[string.lower(obj.Name)] = true
					cloned += 1
				end
				-- UI 擁有標記：把 Owned/Unlocked 屬性打開（只影響自己畫面）
				for attr in pairs(obj:GetAttributes()) do
					local a = string.lower(attr)
					if a == "owned" or a == "unlocked" then obj:SetAttribute(attr, true) end
				end
			end
		end
	end
	warn("[Rivals] 解鎖嘗試完成，本地複製 " .. cloned .. " 把（伺服器擁有權無法本地改）")
	return cloned
end

task.defer(unlockAllWeapons)
UI.build()
RunService:BindToRenderStep("Aimbot", Enum.RenderPriority.Camera.Value + 1, function(deltaTime)
	if os.clock() < errorState.backoffUntil then return end -- 同錯誤連續失敗先退避，不每幀重跑
	local ok, err = pcall(mainLoop, deltaTime)
	if ok then errorState.sameCount = 0 return end
	if not ok then
		errorState.count += 1
		local errText = tostring(err)
		errorState.sameCount = (errText == errorState.lastText) and errorState.sameCount + 1 or 1
		if errorState.sameCount >= 5 then
			errorState.backoffUntil = os.clock() + 2
			errorState.sameCount = 0
		end
		if errText ~= errorState.lastText or os.clock() - errorState.lastAt > 5 then
			errorState.lastAt, errorState.lastText = os.clock(), errText
			errorState.untilAt = os.clock() + 5
			if UI.label then UI.label.Text = "ERROR x" .. errorState.count .. ": " .. errText end
		end
	end
end)
