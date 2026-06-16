-- ============================================================
-- CivAdvisor_Reader.lua  (UI 上下文 / 全程只读 / 本地运行)
-- 全 DLC + 全游戏模式 + 多人兼容（所有人加载，只读=零 desync）
-- 不考虑公平性：移除所有可见性/迷雾门控，输出客户端内存中的全部真实数据
-- 分片输出，绕开 Civ6 单行日志长度上限
-- ============================================================

-- ---------- 工具：JSON 编码 ----------
local function jsonEscape(s)
    return (tostring(s):gsub('[%z\1-\31\\"]', function(c)
        local m = {['\\']='\\\\', ['"']='\\"', ['\n']='\\n', ['\r']='\\r', ['\t']='\\t'}
        return m[c] or string.format('\\u%04x', c:byte())
    end))
end

local function toJSON(v)
    local t = type(v)
    if t == "table" then
        local isArray, n = true, 0
        for k in pairs(v) do n = n + 1; if type(k) ~= "number" then isArray = false end end
        local parts = {}
        if isArray and n > 0 then
            for _, item in ipairs(v) do parts[#parts+1] = toJSON(item) end
            return "[" .. table.concat(parts, ",") .. "]"
        else
            for k, val in pairs(v) do parts[#parts+1] = '"'..jsonEscape(k)..'":'..toJSON(val) end
            return "{" .. table.concat(parts, ",") .. "}"
        end
    elseif t == "number"  then return tostring(v)
    elseif t == "boolean" then return tostring(v)
    elseif v == nil       then return "null"
    else                       return '"' .. jsonEscape(v) .. '"' end
end

local function safe(fn, default)
    local ok, res = pcall(fn)
    if ok and res ~= nil then return res end
    return default
end

-- 归属描述：把地块 owner 的玩家ID 转成可读类别，供 AI 正确判断
local function ownerTag(oid, pid)
    if oid == nil or oid < 0 then return "无主" end
    if oid == pid then return "自己" end
    local o = Players[oid]
    if o == nil then return "其他" end
    if safe(function() return o:IsBarbarian() end, false)  then return "蛮族" end
    if safe(function() return o:IsFreeCities() end, false)  then return "自由城市" end
    if safe(function() return o:IsMinor() end, false)       then return "城邦" .. oid end
    if safe(function() return o:IsMajor() end, false)       then return "文明" .. oid end
    return "玩家" .. oid
end

local function EmitChunked(prefix, json)
    local CHUNK = 400
    local total = math.ceil(#json / CHUNK)
    print(prefix .. "BEGIN:" .. total)
    local part, idx = 1, 1
    while idx <= #json do
        print(prefix .. "PART:" .. part .. ":" .. string.sub(json, idx, idx + CHUNK - 1))
        idx  = idx + CHUNK
        part = part + 1
    end
    print(prefix .. "END")
end

-- ============================================================
-- 1) 对局设置 / 规则集 / 已启用游戏模式
-- ============================================================
local function DetectConfig(pPlayer)
    local cfg = {}
    local rsVal = safe(function() return GameConfiguration.GetValue("RULESET") end, nil)
    local function rsIs(name)
        if rsVal == nil then return false end
        if rsVal == name then return true end
        local h = safe(function() return DB.MakeHash(name) end, nil)
        return h ~= nil and rsVal == h
    end
    local isGS = rsIs("RULESET_EXPANSION_2")
    local isRF = rsIs("RULESET_EXPANSION_1")
    local climateObj = safe(function() return Game.GetClimate() end, nil)
    if climateObj ~= nil then isGS = true end
    local loyaltyWorks = false
    local cities = safe(function() return pPlayer:GetCities() end, nil)
    if cities then
        for _, c in cities:Members() do
            if safe(function() return c:GetCulturalIdentity():GetLoyalty() end, nil) ~= nil then loyaltyWorks = true end
            break
        end
    end
    if isGS then isRF = true end
    cfg.ruleset = isGS and "GATHERING_STORM" or (isRF and "RISE_AND_FALL" or "STANDARD")

    local KNOWN = {
        "GAMEMODE_SECRETSOCIETIES","GAMEMODE_HEROES","GAMEMODE_MONOPOLIES",
        "GAMEMODE_APOCALYPSE","GAMEMODE_DRAMATIC_AGES","GAMEMODE_BARBARIAN_CLANS",
        "GAMEMODE_TECH_SHUFFLE","GAMEMODE_ZOMBIES",
    }
    cfg.gameModes = {}
    local on = {}
    local enabled = safe(function() return GameConfiguration.GetEnabledGameModes() end, nil)
    if type(enabled) == "table" then
        for _, h in ipairs(enabled) do
            for _, name in ipairs(KNOWN) do
                local nh = safe(function() return DB.MakeHash(name) end, nil)
                if nh ~= nil and h == nh then cfg.gameModes[#cfg.gameModes+1] = name; on[name] = true end
            end
        end
    end

    cfg.gameSpeed = safe(function() return GameInfo.GameSpeeds[GameConfiguration.GetGameSpeedType()].GameSpeedType end, "UNKNOWN")
    cfg.maxTurns  = safe(function() return GameConfiguration.GetMaxTurns() end, 0)
    cfg.startEra  = safe(function() return GameInfo.Eras[GameConfiguration.GetStartEra()].EraType end, nil)
    cfg.systems = {
        risefall_ages_loyalty_governors = isRF or isGS or loyaltyWorks,
        gs_climate            = isGS or (climateObj ~= nil),
        gs_power              = isGS,
        gs_consumable_resources = isGS,
        gs_world_congress     = isGS,
        gs_diplomatic_victory = isGS,
        mode_secret_societies = on["GAMEMODE_SECRETSOCIETIES"] == true,
        mode_heroes           = on["GAMEMODE_HEROES"] == true,
        mode_monopolies       = on["GAMEMODE_MONOPOLIES"] == true,
        mode_apocalypse       = on["GAMEMODE_APOCALYPSE"] == true,
        mode_dramatic_ages    = on["GAMEMODE_DRAMATIC_AGES"] == true,
        mode_barbarian_clans  = on["GAMEMODE_BARBARIAN_CLANS"] == true,
        mode_tech_shuffle     = on["GAMEMODE_TECH_SHUFFLE"] == true,
        mode_zombies          = on["GAMEMODE_ZOMBIES"] == true,
    }
    return cfg, isRF, isGS
end

-- ============================================================
-- 2) 首都周边详查（半径3）：资源利用情况(改良/工作市民/工作范围)
--    这是“我方已开发情况”的细粒度视图，与全图扫描职责不同
-- ============================================================
local function ScanStartArea(pPlayer, radius)
    local result = { resources = {}, terrainCounts = {}, featureCounts = {} }
    local cityCoords = {}
    local cs = safe(function() return pPlayer:GetCities() end, nil)
    if cs then for _, c in cs:Members() do cityCoords[#cityCoords+1] = {x=c:GetX(), y=c:GetY()} end end
    local function inWorkRange(x, y)
        for _, cc in ipairs(cityCoords) do
            if Map.GetPlotDistance(cc.x, cc.y, x, y) <= 3 then return true end
        end
        return false
    end
    local cx, cy
    local capital = safe(function() return pPlayer:GetCities():GetCapitalCity() end, nil)
    if capital then cx, cy = capital:GetX(), capital:GetY()
    else
        local units = safe(function() return pPlayer:GetUnits() end, nil)
        if units then for _, u in units:Members() do cx, cy = u:GetX(), u:GetY(); break end end
    end
    if cx == nil then return result end
    result.center = { x = cx, y = cy }
    for dx = -radius, radius do
        for dy = -radius, radius do
            local x, y = cx + dx, cy + dy
            if Map.GetPlotDistance(cx, cy, x, y) <= radius then
                local plot = safe(function() return Map.GetPlot(x, y) end, nil)
                if plot then
                    local terr = safe(function() return GameInfo.Terrains[plot:GetTerrainType()].TerrainType end, nil)
                    if terr then result.terrainCounts[terr] = (result.terrainCounts[terr] or 0) + 1 end
                    local feat = safe(function()
                        local f = plot:GetFeatureType(); return f >= 0 and GameInfo.Features[f].FeatureType or nil end, nil)
                    if feat then result.featureCounts[feat] = (result.featureCounts[feat] or 0) + 1 end
                    local res = safe(function()
                        local r = plot:GetResourceType(); return r >= 0 and GameInfo.Resources[r].ResourceType or nil end, nil)
                    if res then
                        local imp = safe(function()
                            local i = plot:GetImprovementType()
                            return i >= 0 and GameInfo.Improvements[i].ImprovementType or nil end, nil)
                        result.resources[#result.resources+1] = {
                            res = res, x = x, y = y, imp = imp,
                            owner = safe(function() return plot:GetOwner() end, -1),
                            workers = safe(function() return plot:GetWorkerCount() end, nil),
                            inWorkRange = inWorkRange(x, y),
                        }
                    end
                end
            end
        end
    end
    return result
end

-- ============================================================
-- 3) 城市（城防/忠诚/产出明细）
-- ============================================================
local function CollectCities(pPlayer)
    local out = {}
    local cities = safe(function() return pPlayer:GetCities() end, nil)
    if not cities then return out end
    local function cityYield(city, ytype)
        return safe(function() return city:GetYield(GameInfo.Yields[ytype].Index) end, nil)
    end
    for _, city in cities:Members() do
        local c = {
            name = safe(function() return Locale.Lookup(city:GetName()) end, "City"),
            x = city:GetX(), y = city:GetY(),
            pop = safe(function() return city:GetPopulation() end, 0),
            isCapital = safe(function() return city:IsCapital() end, false),
        }
        c.defenseStrength = safe(function() return city:GetDefenseStrength() end, nil)
        c.outerHP = safe(function()
            return city:GetMaxDamage(DefenseTypes.DISTRICT_OUTER) - city:GetDamage(DefenseTypes.DISTRICT_OUTER) end, nil)
        c.garrisonHP = safe(function()
            return city:GetMaxDamage(DefenseTypes.DISTRICT_GARRISON) - city:GetDamage(DefenseTypes.DISTRICT_GARRISON) end, nil)
        c.underSiege = safe(function() return city:IsUnderSiege() end, nil)
        c.loyalty = safe(function() return city:GetCulturalIdentity():GetLoyalty() end, nil)
        c.loyaltyPerTurn = safe(function() return city:GetCulturalIdentity():GetLoyaltyPerTurn() end, nil)
        c.poweredFully = safe(function() return city:GetPower():IsFullyPowered() end, nil)
        c.producing = safe(function() return city:GetBuildQueue():GetCurrentProductionTypeName() end, nil)
        c.yields = {
            food       = cityYield(city, "YIELD_FOOD"),
            production = cityYield(city, "YIELD_PRODUCTION"),
            gold       = cityYield(city, "YIELD_GOLD"),
            science    = cityYield(city, "YIELD_SCIENCE"),
            culture    = cityYield(city, "YIELD_CULTURE"),
            faith      = cityYield(city, "YIELD_FAITH"),
        }
        c.foodSurplus = safe(function() return city:GetGrowth():GetFoodSurplus() end, nil)
        out[#out+1] = c
    end
    return out
end

-- ============================================================
-- 4) 己方单位
-- ============================================================
local function CollectUnits(pPlayer)
    local out, dmg = {}, {}
    local units = safe(function() return pPlayer:GetUnits() end, nil)
    if not units then return out, dmg end
    for _, unit in units:Members() do
        local u = {
            type = safe(function() return GameInfo.Units[unit:GetType()].UnitType end, "UNKNOWN"),
            x = unit:GetX(), y = unit:GetY(),
            hp = safe(function() return unit:GetMaxDamage() - unit:GetDamage() end, 100),
            moves = safe(function() return unit:GetMovesRemaining() end, 0),
            combat = safe(function() return unit:GetCombat() end, 0),
            ranged = safe(function() return unit:GetRangedCombat() end, 0),
        }
        out[#out+1] = u
        if u.hp < 100 then dmg[#dmg+1] = { type = u.type, hp = u.hp, x = u.x, y = u.y } end
    end
    return out, dmg
end

-- ============================================================
-- 5) 军事威胁探测（半径7，不再做可见性门控=连迷雾里的敌军也报）
-- ============================================================
local function CollectThreats(pPlayer, radius)
    local pid = pPlayer:GetID()
    local myDiplo = safe(function() return pPlayer:GetDiplomacy() end, nil)
    local anchors = {}
    local cities = safe(function() return pPlayer:GetCities() end, nil)
    if cities then for _, c in cities:Members() do anchors[#anchors+1] = {x=c:GetX(), y=c:GetY()} end end
    if #anchors == 0 then
        local units = safe(function() return pPlayer:GetUnits() end, nil)
        if units then for _, u in units:Members() do anchors[#anchors+1] = {x=u:GetX(), y=u:GetY()} end end
    end
    local function minDist(x, y)
        local best = 999
        for _, a in ipairs(anchors) do
            local d = Map.GetPlotDistance(a.x, a.y, x, y); if d < best then best = d end
        end
        return best
    end
    local threat = { enemyUnits = {}, borderBuildup = 0, barbCamps = {} }
    for oid = 0, 63 do
        local owner = Players[oid]
        if owner ~= nil and oid ~= pid and safe(function() return owner:IsAlive() end, false) then
            local isBarb = safe(function() return owner:IsBarbarian() end, false)
            local isMinor = safe(function() return owner:IsMinor() end, false)
            local isFree = safe(function() return owner:IsFreeCities() end, false)
            local atWar = myDiplo and safe(function() return myDiplo:IsAtWarWith(oid) end, false)
            local relation = isBarb and "BARBARIAN" or isFree and "FREE_CITY"
                or isMinor and "CITY_STATE" or atWar and "AT_WAR" or "MAJOR_PEACE"
            local ounits = safe(function() return owner:GetUnits() end, nil)
            if ounits then
                for _, u in ounits:Members() do
                    local ux, uy = u:GetX(), u:GetY()
                    local d = minDist(ux, uy)
                    if d <= radius then
                        local isThreat = (relation == "BARBARIAN" or relation == "AT_WAR")
                        if isThreat and #threat.enemyUnits < 50 then
                            threat.enemyUnits[#threat.enemyUnits+1] = {
                                type = safe(function() return GameInfo.Units[u:GetType()].UnitType end, "UNKNOWN"),
                                relation = relation, owner = oid, x = ux, y = uy, distToCity = d,
                                hp = safe(function() return u:GetMaxDamage() - u:GetDamage() end, 100),
                                combat = safe(function() return u:GetCombat() end, 0),
                                ranged = safe(function() return u:GetRangedCombat() end, 0),
                            }
                        elseif relation == "MAJOR_PEACE" and d <= 4 then
                            local mil = safe(function() return u:GetCombat() end, 0)
                            if mil > 0 then threat.borderBuildup = threat.borderBuildup + 1 end
                        end
                    end
                end
            end
        end
    end
    for _, a in ipairs(anchors) do
        for dx = -5, 5 do for dy = -5, 5 do
            local x, y = a.x + dx, a.y + dy
            if Map.GetPlotDistance(a.x, a.y, x, y) <= 5 then
                local plot = safe(function() return Map.GetPlot(x, y) end, nil)
                if plot then
                    local imp = safe(function()
                        local i = plot:GetImprovementType()
                        return i >= 0 and GameInfo.Improvements[i].ImprovementType or nil end, nil)
                    if imp == "IMPROVEMENT_BARBARIAN_CAMP" then
                        threat.barbCamps[#threat.barbCamps+1] = { x = x, y = y }
                    end
                end
            end
        end end
    end
    return threat
end

-- ============================================================
-- 6) 外交
-- ============================================================
local function CollectDiplomacy(pPlayer)
    local pid = pPlayer:GetID()
    local myDiplo = safe(function() return pPlayer:GetDiplomacy() end, nil)
    local out = { majors = {}, cityStates = {} }
    for oid = 0, 63 do
        local o = Players[oid]
        if o ~= nil and oid ~= pid and safe(function() return o:IsAlive() end, false) then
            if safe(function() return o:IsMajor() end, false) then
                out.majors[#out.majors+1] = {
                    id = oid,
                    met = myDiplo and safe(function() return myDiplo:HasMet(oid) end, false) or false,
                    atWar = safe(function() return myDiplo:IsAtWarWith(oid) end, false),
                    grievancesAgainstThem = safe(function() return myDiplo:GetGrievancesAgainst(oid) end, nil),
                    grievancesFromThem = safe(function() return myDiplo:GetGrievancesFrom(oid) end, nil),
                }
            elseif safe(function() return o:IsMinor() end, false) then
                local suz = safe(function() return o:GetInfluence():GetSuzerain() end, -1)
                out.cityStates[#out.cityStates+1] = {
                    id = oid, suzerain = suz, iAmSuzerain = (suz == pid),
                    myEnvoys = safe(function() return o:GetInfluence():GetTokensReceived(pid) end, nil),
                }
            end
        end
    end
    return out
end

-- ============================================================
-- 7) 科技树 / 市政树（计数 + 前沿 + 加成；* = 加成已触发）
-- ============================================================
local function CollectTrees(pPlayer)
    local out = { techsDone = 0, civicsDone = 0, techNext = {}, civicNext = {},
                  techBoostLocked = {}, civicBoostLocked = {} }
    local pT = safe(function() return pPlayer:GetTechs() end, nil)
    if pT then
        for tech in GameInfo.Technologies() do
            local idx = tech.Index
            if safe(function() return pT:HasTech(idx) end, false) then out.techsDone = out.techsDone + 1
            else
                local boosted = safe(function() return pT:HasBoostBeenTriggered(idx) end, false)
                local short = (tech.TechnologyType:gsub("^TECH_", ""))
                if safe(function() return pT:CanResearch(idx) end, false) then
                    out.techNext[#out.techNext+1] = boosted and (short.."*") or short
                elseif boosted then out.techBoostLocked[#out.techBoostLocked+1] = short end
            end
        end
    end
    local pC = safe(function() return pPlayer:GetCulture() end, nil)
    if pC then
        for civic in GameInfo.Civics() do
            local idx = civic.Index
            if safe(function() return pC:HasCivic(idx) end, false) then out.civicsDone = out.civicsDone + 1
            else
                local boosted = safe(function() return pC:HasBoostBeenTriggered(idx) end, false)
                local short = (civic.CivicType:gsub("^CIVIC_", ""))
                if safe(function() return pC:CanProgress(idx) end, false) then
                    out.civicNext[#out.civicNext+1] = boosted and (short.."*") or short
                elseif boosted then out.civicBoostLocked[#out.civicBoostLocked+1] = short end
            end
        end
    end
    out.techNext         = table.concat(out.techNext, ",")
    out.civicNext        = table.concat(out.civicNext, ",")
    out.techBoostLocked  = table.concat(out.techBoostLocked, ",")
    out.civicBoostLocked = table.concat(out.civicBoostLocked, ",")
    return out
end

-- ============================================================
-- 8) 扩张分析：候选建城点 / 邻居占地 / 开拓者位置
--    (区域资源已并入“全图资源扫描”，此处不再重复输出 regionResources)
--    不做可见性门控：候选点与邻居城市连迷雾里的也算
-- ============================================================
local function CollectExpansion(pPlayer, radius)
    local pid = pPlayer:GetID()
    local anchors, settlers = {}, {}
    local cs = safe(function() return pPlayer:GetCities() end, nil)
    if cs then for _, c in cs:Members() do anchors[#anchors+1] = {x=c:GetX(), y=c:GetY()} end end
    local us = safe(function() return pPlayer:GetUnits() end, nil)
    if us then
        for _, u in us:Members() do
            local t = safe(function() return GameInfo.Units[u:GetType()].UnitType end, "")
            if t == "UNIT_SETTLER" then
                settlers[#settlers+1] = {x=u:GetX(), y=u:GetY()}
                anchors[#anchors+1]   = {x=u:GetX(), y=u:GetY()}
            end
        end
    end

    -- 收集所有玩家(含城邦/自由城市/迷雾中)的城市，用于精确的建城间距判断
    local knownCities, neighbors = {}, {}
    for oid = 0, 63 do
        local o = Players[oid]
        if o and safe(function() return o:IsAlive() end, false) then
            local ocs = safe(function() return o:GetCities() end, nil)
            if ocs then
                for _, c in ocs:Members() do
                    knownCities[#knownCities+1] = {x=c:GetX(), y=c:GetY()}
                    if oid ~= pid then
                        neighbors[#neighbors+1] = {
                            owner = ownerTag(oid, pid), x = c:GetX(), y = c:GetY(),
                        }
                    end
                end
            end
        end
    end
    local function minCityDist(x, y)
        local best = 999
        for _, c in ipairs(knownCities) do
            local d = Map.GetPlotDistance(c.x, c.y, x, y); if d < best then best = d end
        end
        return best
    end
    local function minOwnDist(x, y)
        local best = 999
        for _, a in ipairs(anchors) do
            local d = Map.GetPlotDistance(a.x, a.y, x, y); if d < best then best = d end
        end
        return best
    end

    -- 建城最小间距：读游戏参数 CITY_MIN_RANGE(默认3)，取保守值=与所有城市距离 > minRange
    local minRange = 3
    local gp = safe(function() return GameInfo.GlobalParameters["CITY_MIN_RANGE"] end, nil)
    if gp and gp.Value then minRange = tonumber(gp.Value) or 3 end

    local seen, candidates = {}, {}
    for _, a in ipairs(anchors) do
        for dx = -radius, radius do for dy = -radius, radius do
            local x, y = a.x + dx, a.y + dy
            if Map.GetPlotDistance(a.x, a.y, x, y) <= radius then
                local plot = safe(function() return Map.GetPlot(x, y) end, nil)
                if plot then
                    local key = safe(function() return plot:GetIndex() end, x * 100000 + y)
                    if not seen[key] then
                        seen[key] = true
                        -- ===== 硬性合法判定（全部在 Lua 算好，AI 只拿到合法点）=====
                        local water   = safe(function() return plot:IsWater() end, false)
                        local mtn     = safe(function() return plot:IsMountain() end, false)
                        local impass  = safe(function() return plot:IsImpassable() end, false)
                        local wonder  = safe(function() return plot:IsNaturalWonder() end, false)
                        local isCity  = safe(function() return plot:IsCity() end, false)
                        local distr   = safe(function() return plot:GetDistrictType() end, -1)
                        local oid     = safe(function() return plot:GetOwner() end, -1)
                        local ownOK   = (oid < 0) or (oid == pid)          -- 不能建在他国/城邦领土
                        local dCity   = minCityDist(x, y)
                        local legal = (not water) and (not mtn) and (not impass)
                                  and (not wonder) and (not isCity)
                                  and (distr == nil or distr < 0)
                                  and ownOK and (dCity > minRange)
                        if legal then
                            -- 中心格属性
                            local fresh = safe(function() return plot:IsFreshWater() end, false)
                                       or safe(function() return plot:IsRiver() end, false)
                            local onHill = safe(function() return plot:IsHills() end, false)
                            -- 周边工作圈(半径3)内的真实资源清单 + 临海判断
                            local nearbyRes = {}
                            local coast, hills, woods = false, 0, 0
                            for bx = -3, 3 do for by = -3, 3 do
                                local nx, ny = x + bx, y + by
                                local nd = Map.GetPlotDistance(x, y, nx, ny)
                                if nd <= 3 then
                                    local np = safe(function() return Map.GetPlot(nx, ny) end, nil)
                                    if np then
                                        if nd == 1 and safe(function() return np:IsWater() end, false) then coast = true end
                                        if safe(function() return np:IsHills() end, false) then hills = hills + 1 end
                                        local feat = safe(function()
                                            local f = np:GetFeatureType()
                                            return f >= 0 and GameInfo.Features[f].FeatureType or nil end, nil)
                                        if feat == "FEATURE_FOREST" or feat == "FEATURE_JUNGLE" then woods = woods + 1 end
                                        local rr = safe(function() return np:GetResourceType() end, -1)
                                        if rr and rr >= 0 then
                                            local row = safe(function() return GameInfo.Resources[rr] end, nil)
                                            if row then
                                                local cls = row.ResourceClassType or ""
                                                local cl = (cls == "RESOURCECLASS_LUXURY") and "L"
                                                        or (cls == "RESOURCECLASS_STRATEGIC") and "S"
                                                        or (cls == "RESOURCECLASS_BONUS") and "B" or "?"
                                                if #nearbyRes < 14 then
                                                    nearbyRes[#nearbyRes+1] = {
                                                        res = row.ResourceType:gsub("^RESOURCE_", ""),
                                                        x = nx, y = ny, cls = cl,
                                                        own = ownerTag(safe(function() return np:GetOwner() end, -1), pid),
                                                    }
                                                end
                                            end
                                        end
                                    end
                                end
                            end end
                            local nLux, nStr = 0, 0
                            for _, r in ipairs(nearbyRes) do
                                if r.cls == "L" then nLux = nLux + 1 elseif r.cls == "S" then nStr = nStr + 1 end
                            end
                            local score = nLux*4 + nStr*3 + hills + math.floor(woods/2)
                                        + (fresh and 4 or 0) + (coast and 2 or 0) + (onHill and 1 or 0)
                            candidates[#candidates+1] = {
                                x = x, y = y, score = score,
                                freshWater = fresh, coast = coast, onHill = onHill,
                                distCity = dCity, distFromMyNearest = minOwnDist(x, y),
                                owner = ownerTag(oid, pid),         -- 只会是 "无主" 或 "自己"
                                hills = hills, woods = woods,
                                nearbyRes = nearbyRes,
                            }
                        end
                    end
                end
            end
        end end
    end

    table.sort(candidates, function(p, q) return p.score > q.score end)
    local top = {}
    for i = 1, math.min(15, #candidates) do top[i] = candidates[i] end
    return {
        settlers = settlers,
        candidates = top,
        candidateNote = "candidates 已由 Lua 校验为合法可建城点(非水/非山/非不可通行/非自然奇观/非他国领土/与所有城市间距>" .. minRange .. ")，AI 只能从中选择，坐标原样照抄",
        neighbors = neighbors,
    }
end

-- ============================================================
-- 9) GS 战略资源 / 气候 / 时代 / 总督 / 科研市政
--    注意：climate / governors / difficulty 的部分方法名在不同补丁下可能取不到，
--    取不到即为 null/空对象，待实测校正（见随附说明）
-- ============================================================
local function CollectGSandProgress(pPlayer, isRF, isGS)
    local pid = pPlayer:GetID()
    local data = {}
    if isGS then
        data.strategicResources = {}
        local res = safe(function() return pPlayer:GetResources() end, nil)
        if res then
            pcall(function()
                for row in GameInfo.Resources() do
                    if row.ResourceClassType == "RESOURCECLASS_STRATEGIC" then
                        local h = row.Hash
                        local amt = safe(function() return res:GetResourceAmount(h) end, 0)
                        local cap = safe(function() return res:GetResourceStockpileCap(h) end, 0)
                        local per = safe(function() return res:GetResourceAccumulationPerTurn(h) end, 0)
                        if amt > 0 or per ~= 0 then
                            data.strategicResources[#data.strategicResources+1] =
                                { res = row.ResourceType, amount = amt, cap = cap, perTurn = per }
                        end
                    end
                end
            end)
        end
        data.climate = {
            co2 = safe(function() return Game.GetClimate():GetCO2Level() end, nil),
            climateChangeLevel = safe(function() return Game.GetClimate():GetClimateChangeLevel() end, nil),
            temperatureLevel = safe(function() return Game.GetClimate():GetTemperatureLevel() end, nil),
            myCO2 = safe(function() return Game.GetClimate():GetPlayerCO2Footprint(pid, false) end, nil),
        }
        data.diplomaticVictoryPoints = safe(function() return pPlayer:GetStats():GetDiplomaticVictoryPoints() end, nil)
        data.favor = safe(function() return pPlayer:GetFavor() end, nil)
    end
    if isRF or isGS then
        local eras = safe(function() return Game.GetEras() end, nil)
        if eras then
            data.age = {
                eraScore = safe(function() return eras:GetPlayerCurrentScore(pid) end, nil),
                darkThreshold = safe(function() return eras:GetPlayerDarkAgeThreshold(pid) end, nil),
                goldenThreshold = safe(function() return eras:GetPlayerGoldenAgeThreshold(pid) end, nil),
                hasGolden = safe(function() return eras:HasGoldenAge(pid) end, nil),
                hasDark = safe(function() return eras:HasDarkAge(pid) end, nil),
                hasHeroic = safe(function() return eras:HasHeroicGoldenAge(pid) end, nil),
            }
        end
        local gov = safe(function() return pPlayer:GetGovernors() end, nil)
        if gov then
            local available = safe(function() return gov:GetGovernorAvailableTitles() end, nil)
            local spent     = safe(function() return gov:GetGovernorSpentTitles() end, nil)
            if available == nil then
                local total = safe(function() return gov:GetGovernorPoints() end, nil)
                if total ~= nil and spent ~= nil then available = total - spent end
            end
            local appointed = safe(function() return gov:GetNumGovernors() end, nil)
            if appointed == nil then
                local list = safe(function() return gov:GetGovernorList() end, nil)
                if type(list) == "table" then local n = 0; for _ in pairs(list) do n = n + 1 end; appointed = n end
            end
            data.governors = { available = available, spent = spent, appointed = appointed }
        end
    end
    local techs = safe(function() return pPlayer:GetTechs() end, nil)
    local cul = safe(function() return pPlayer:GetCulture() end, nil)
    data.research = {
        tech = safe(function() return GameInfo.Technologies[techs:GetResearchingTech()].TechnologyType end, nil),
        techTurns = safe(function() return techs:GetTurnsLeft() end, nil),
        civic = safe(function() return GameInfo.Civics[cul:GetProgressingCivic()].CivicType end, nil),
        civicTurns = safe(function() return cul:GetTurnsLeftOnCurrentCivic() end, nil),
        government = safe(function() return GameInfo.Governments[cul:GetCurrentGovernment()].GovernmentType end, nil),
    }
    data.tourism = safe(function() return pPlayer:GetCulture():GetTourism() end, nil)
    return data
end

-- ============================================================
-- 10) 全图资源扫描（绕过可见性 + 科技隐藏；每 N 回合）
-- ============================================================
local function FullMapResourceScan(pPlayer)
    local pid = pPlayer:GetID()
    local pVis = safe(function() return PlayersVisibility[pid] end, nil)
    local pTechs = safe(function() return pPlayer:GetTechs() end, nil)
    local function visState(x, y)
        if pVis == nil then return "V" end
        if safe(function() return pVis:IsVisible(x, y) end, false)  then return "V" end
        if safe(function() return pVis:IsRevealed(x, y) end, false) then return "F" end
        return "D"
    end
    local function techKnown(revealTech)
        if revealTech == nil or revealTech == "" then return true end
        if pTechs == nil then return false end
        local techRow = safe(function() return GameInfo.Technologies[revealTech] end, nil)
        if techRow == nil then return true end
        return safe(function() return pTechs:HasTech(techRow.Index) end, false)
    end

    local out  = {}        -- 奢侈/战略资源
    local huts = {}        -- 部落村庄(Goody Huts)
    local count = safe(function() return Map.GetPlotCount() end, 0)
    local useByIndex = count > 0 and safe(function() return Map.GetPlotByIndex(0) end, nil) ~= nil
    local function processPlot(plot)
        if not plot then return end
        local x, y = plot:GetX(), plot:GetY()
        -- 改良设施先取出，部落村庄就是一种改良(IMPROVEMENT_GOODY_HUT)
        local imp = safe(function()
            local ii = plot:GetImprovementType()
            return ii >= 0 and GameInfo.Improvements[ii].ImprovementType or nil end, nil)
        if imp == "IMPROVEMENT_GOODY_HUT" then
            huts[#huts+1] = { x = x, y = y, v = visState(x, y) }
        end
        -- 奢侈/战略资源
        local r = safe(function() return plot:GetResourceType() end, -1)
        if not r or r < 0 then return end
        local resRow = safe(function() return GameInfo.Resources[r] end, nil)
        if not resRow then return end
        local cls = resRow.ResourceClassType or ""
        if cls ~= "RESOURCECLASS_LUXURY" and cls ~= "RESOURCECLASS_STRATEGIC" then return end
        out[#out+1] = {
            r = resRow.ResourceType:gsub("^RESOURCE_", ""),
            x = x, y = y,
            c = (cls == "RESOURCECLASS_LUXURY") and "L" or "S",
            own = ownerTag(safe(function() return plot:GetOwner() end, -1), pid),
            i = imp and imp:gsub("^IMPROVEMENT_", "") or nil,
        }
    end
    if useByIndex then
        for idx = 0, count - 1 do processPlot(safe(function() return Map.GetPlotByIndex(idx) end, nil)) end
    else
        local w = safe(function() return Map.GetGridWidth() end, 0)
        local h = safe(function() return Map.GetGridHeight() end, 0)
        for x = 0, w - 1 do for y = 0, h - 1 do
            processPlot(safe(function() return Map.GetPlot(x, y) end, nil))
        end end
    end
    return out, huts
end

-- ============================================================
-- 主采集（每回合）
-- ============================================================
local function CollectState()
    local pid = Game.GetLocalPlayer()
    if pid == nil or pid == -1 then return nil end
    local pPlayer = Players[pid]
    if pPlayer == nil then return nil end

    local cfg, isRF, isGS = DetectConfig(pPlayer)
    local data = {}
    data.turn     = safe(function() return Game.GetCurrentGameTurn() end, 0)
    data.playerID = pid
    data.config   = cfg

    local pc = PlayerConfigurations[pid]
    data.leader = safe(function() return pc:GetLeaderTypeName() end, "UNKNOWN")
    data.civ    = safe(function() return pc:GetCivilizationTypeName() end, "UNKNOWN")
    data.difficulty = safe(function() return pc:GetHandicapTypeName() end, "UNKNOWN")
    data.era    = safe(function() return GameInfo.Eras[Game.GetEras():GetCurrentEra()].EraType end, "UNKNOWN")

    data.gold        = safe(function() return pPlayer:GetTreasury():GetGoldBalance() end, 0)
    data.goldYield   = safe(function() return pPlayer:GetTreasury():GetGoldYield() end, 0)
    data.maintenance = safe(function() return pPlayer:GetTreasury():GetTotalMaintenance() end, 0)
    data.science     = safe(function() return pPlayer:GetTechs():GetScienceYield() end, 0)
    data.culture     = safe(function() return pPlayer:GetCulture():GetCultureYield() end, 0)
    data.faith       = safe(function() return pPlayer:GetReligion():GetFaithBalance() end, 0)

    data.start = ScanStartArea(pPlayer, 3)
    data.cities = CollectCities(pPlayer)
    local units, damaged = CollectUnits(pPlayer)
    data.units = units
    data.damagedUnits = damaged
    data.threats = CollectThreats(pPlayer, 7)
    data.diplomacy = CollectDiplomacy(pPlayer)
    data.trees = CollectTrees(pPlayer)
    data.expansion = CollectExpansion(pPlayer, 8)

    local extra = CollectGSandProgress(pPlayer, isRF, isGS)
    for k, v in pairs(extra) do data[k] = v end
    return data
end

-- ============================================================
-- 发送逻辑
-- ============================================================
local g_lastEmitTurn  = -1
local g_lastMapTurn   = -999
local MAP_SCAN_EVERY  = 5

local function EmitOnce()
    local t = safe(function() return Game.GetCurrentGameTurn() end, -1)
    if t == g_lastEmitTurn then return end
    g_lastEmitTurn = t
    local state = CollectState()
    if state == nil then return end
    EmitChunked("CIVADV_", toJSON(state))
    if t - g_lastMapTurn >= MAP_SCAN_EVERY then
        g_lastMapTurn = t
        local pid = Game.GetLocalPlayer()
        if pid and pid ~= -1 then
            local pPlayer = Players[pid]
            if pPlayer then
                local resList, hutList = FullMapResourceScan(pPlayer)
                EmitChunked("CIVADV_MAP_", toJSON({ turn = t, resources = resList, goodyHuts = hutList }))
            end
        end
    end
end

Events.LocalPlayerTurnBegin.Add(EmitOnce)
if Events.PlayerTurnActivated then
    Events.PlayerTurnActivated.Add(function(playerID, isFirstTime)
        if playerID == Game.GetLocalPlayer() then EmitOnce() end
    end)
end
if Events.DiplomacyDeclareWar then
    Events.DiplomacyDeclareWar.Add(function()
        local state = CollectState()
        if state then EmitChunked("CIVADV_", toJSON(state)) end
    end)
end

EmitOnce()


-- ============================================================
-- 坐标悬浮显示（输入事件驱动版）
-- 纯 UI 渲染/读取，不写模拟状态：read-only 正确，多人零 desync
-- 依赖 CivAdvisor_Reader.xml 中的 CoordLabel 控件
-- ============================================================
local g_lastCoordKey  = nil
local g_inputReported = false

local function CapitalXY()
    local pid = Game.GetLocalPlayer()
    if pid == nil or pid == -1 then return nil end
    local p = Players[pid]; if p == nil then return nil end
    local cap = safe(function() return p:GetCities():GetCapitalCity() end, nil)
    if cap then return cap:GetX(), cap:GetY() end
    return nil
end

local function SetCoord(x, y)
    if x == nil or y == nil then return end
    if Controls == nil or Controls.CoordLabel == nil then return end
    local key = x .. "," .. y
    if key == g_lastCoordKey then return end
    g_lastCoordKey = key
    local txt = "X:" .. x .. "  Y:" .. y
    local cx, cy = CapitalXY()
    if cx then txt = txt .. "   (首都Δ " .. (x - cx) .. "," .. (y - cy) .. ")" end
    safe(function() Controls.CoordLabel:SetText(txt) end)
end

local function ReadCursorPlot()
    local plot = safe(function() return UI.GetMouseOverPlot() end, nil)
    if plot ~= nil then return plot end
    local idx = safe(function() return UI.GetCursorPlotID() end, -1)
    if idx and idx >= 0 then return safe(function() return Map.GetPlotByIndex(idx) end, nil) end
    return nil
end

-- 输入处理器：鼠标移动时读取当前格并刷新（返回 false 不拦截，保证不影响正常操作）
local function OnInput(pInputStruct)
    local mt = safe(function() return pInputStruct:GetMessageType() end, nil)
    local isMove = (MouseEvents ~= nil) and
                   (mt == MouseEvents.MouseMove or mt == MouseEvents.PointerUpdate)
    if isMove then
        local plot = ReadCursorPlot()
        if plot ~= nil then
            if not g_inputReported then
                g_inputReported = true
                print("CoordDbg: input fired, plot=" .. plot:GetX() .. "," .. plot:GetY())
            end
            SetCoord(plot:GetX(), plot:GetY())
        end
    end
    return false
end

-- SetUpdate 作为备用触发
local function PollHover()
    local plot = ReadCursorPlot()
    if plot ~= nil then SetCoord(plot:GetX(), plot:GetY()) end
end

if Controls and Controls.CoordLabel then
    safe(function() ContextPtr:SetHide(false) end)
    safe(function() Controls.CoordLabel:SetHide(false) end)
    safe(function() Controls.CoordLabel:SetColor(0xFFFFFFFF) end)
    if ContextPtr and ContextPtr.SetInputHandler then
        safe(function() ContextPtr:SetInputHandler(OnInput, true) end)
    end
    if ContextPtr and ContextPtr.SetUpdate then
        ContextPtr:SetUpdate(PollHover)
    end
    print("CoordDbg: ready."
          .. " MouseEvents=" .. tostring(MouseEvents ~= nil)
          .. " InputHandler=" .. tostring(ContextPtr ~= nil and ContextPtr.SetInputHandler ~= nil)
          .. " CursorPlotID=" .. tostring(UI.GetCursorPlotID ~= nil))
else
    print("CoordDbg: CoordLabel control NOT found — 检查 .xml 是否已覆盖。")
end

print("CivAdvisor (full data + full map scan + coord overlay v2) loaded.")
