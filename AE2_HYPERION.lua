--[[1]]
local component = require("component")
local computer  = require("computer")
local event     = require("event")
local fs        = require("filesystem")
local ser       = require("serialization")
local term      = require("term")
local unicode   = require("unicode")

local gpu = component.gpu
if not gpu then
  io.stderr:write("ОШИБКА: Видеокарта (GPU) не найдена!\n")
  return
end

-------------------- РАЗРЕШЕНИЕ И ПАЛИТРА --------------------
local maxW, maxH = gpu.maxResolution()
gpu.setResolution(math.min(160, maxW), math.min(50, maxH))
local W, H = gpu.getResolution()

local DATA_FILE = "/home/hyperion_ac.dat"

local C = {
  BG        = 0x0B0E14,
  PANEL     = 0x121722,
  HEADER    = 0x171D2B,
  BORDER    = 0x2A3650,
  BORDER_HI = 0x00E5CC,
  SELECT    = 0x1D2942,
  ACCENT    = 0x00E5CC,
  ACCENT2   = 0x4DA6FF,
  TEXT      = 0xE6ECF8,
  MUTED     = 0x6B7896,
  OK        = 0x2EE58D,
  WARN      = 0xFFB84D,
  ERR       = 0xFF4D6D,
  BTN       = 0x1C2538,
}

-------------------- НАСТРОЙКИ И СОСТОЯНИЕ --------------------
local cfg = {
  scanInterval  = 10,   -- цикл проверки остатков (сек)
  craftInterval = 2,    -- пауза между заказами крафта (сек)
  maxConcurrent = 6,    -- макс. одновременных автокрафтов
  reserveCpus   = 1,    -- сколько ЦП оставлять свободными игроку
  minPowerPct   = 10,   -- мин. заряд МЭ (%) для работы автокрафта
  craftTimeout  = 300,  -- таймаут зависшей задачи (сек)
}

local items = {}
local logs = {}
local running = false
local quitRequested = false
local viewMode = "MONITOR" -- MONITOR (только в работе) | ITEMS (все предметы и настройка)
local activeTab = "АКТИВ"  -- АКТИВ | ВСЕ | МАЛО | ПАУЗА | ЦП
local sortMode = "ПРИОР"   -- ПРИОР | % | ИМЯ
local searchQuery = ""
local selectedIdx = nil
local scroll = 1

local ae = nil
local aeKind = "Отключено"
local aePower = { pct = 100 }
local aeCpus = {}

local scanIdx = 1
local lastStatTime = 0
local lastScanStep = 0
local lastCraftTime = 0

local dirtyFull   = true
local dirtyHeader = true
local dirtyTabs   = true
local dirtyList   = true
local dirtyBtns   = true
local dirtyLogs   = true
local modal       = nil

local lastBgRender  = 0
local forceRender   = true
local rowCache      = {}
local listHdrDrawn  = false
local lastSideKey   = nil
local lastPageSig   = nil
local chromeDrawn   = false

-------------------- УТИЛИТЫ --------------------
local function safe(fn, ...)
  if fn == nil then return nil end
  local ok, a, b = pcall(fn, ...)
  if ok then return a, b end
  return nil
end

local function cleanLabel(str)
  return tostring(str or "")
end

local function freeRamPct()
  local tot = computer.totalMemory()
  if not tot or tot <= 0 then return 100 end
  return math.max(0, math.min(100, math.floor((computer.freeMemory() / tot) * 100 + 0.5)))
end

local function tblLen(t)
  if type(t) ~= "table" then return 0 end
  if type(t.n) == "number" then return t.n end
  local n = 0
  for k in pairs(t) do
    if type(k) == "number" and k > n then n = k end
  end
  return n
end

local function iterTable(t, fn)
  if type(t) ~= "table" then return end
  local len = tblLen(t)
  if len > 0 then
    for i = 1, len do
      if t[i] ~= nil then fn(t[i], i) end
    end
  else
    for k, v in pairs(t) do
      if k ~= "n" then fn(v, k) end
    end
  end
end

local function trunc(str, maxLen)
  str = tostring(str or "")
  if maxLen <= 0 then return "" end
  if unicode.len(str) <= maxLen then return str end
  if maxLen == 1 then return "." end
  return unicode.sub(str, 1, maxLen - 1) .. "~"
end

local function padR(str, len)
  str = trunc(str, len)
  local l = unicode.len(str)
  if l < len then return str .. string.rep(" ", len - l) end
  return str
end

local function fmtNum(n)
  n = math.floor(tonumber(n) or 0)
  if n >= 1000000000 then return string.format("%.1fG", n / 1e9)
  elseif n >= 1000000 then return string.format("%.1fM", n / 1e6)
  elseif n >= 10000 then return string.format("%.1fk", n / 1e3)
  end
  return tostring(n)
end

local function logMsg(txt, lvl)
  lvl = lvl or "INFO"
  local col = C.TEXT
  local tag = "[ИНФО]"
  if lvl == "OK" then col = C.OK; tag = "[ОК]  "
  elseif lvl == "WARN" then col = C.WARN; tag = "[ВНИМ]"
  elseif lvl == "ERR" then col = C.ERR; tag = "[ОШИБ]"
  elseif lvl == "ACC" then col = C.ACCENT; tag = "[СИСТ]"
  end
  table.insert(logs, { tag = tag, text = cleanLabel(txt), color = col })
  if #logs > 8 then table.remove(logs, 1) end
  dirtyLogs = true
end

-------------------- СОХРАНЕНИЕ / ЗАГРУЗКА --------------------
local function saveData()
  local cleanItems = {}
  for _, it in ipairs(items) do
    cleanItems[#cleanItems + 1] = {
      name    = it.name,
      dmg     = it.dmg or 0,
      label   = cleanLabel(it.label),
      customLabel = not not it.customLabel,
      target  = it.target or 64,
      batch   = it.batch or 16,
      prio    = it.prio or 2,
      paused  = not not it.paused,
      current = it.current or 0,
    }
  end
  local f = io.open(DATA_FILE, "w")
  if f then
    f:write(ser.serialize({ cfg = cfg, items = cleanItems, running = running }))
    f:close()
  end
end

local function loadData()
  if not fs.exists(DATA_FILE) then return end
  local f = io.open(DATA_FILE, "r")
  if not f then return end
  local raw = f:read("*a")
  f:close()
  local ok, data = pcall(ser.unserialize, raw)
  if ok and type(data) == "table" then
    if type(data.cfg) == "table" then
      for k, v in pairs(data.cfg) do
        if cfg[k] ~= nil and type(v) == type(cfg[k]) then cfg[k] = v end
      end
    end
    if type(data.items) == "table" then
      items = data.items
      for _, it in ipairs(items) do
        it.dmg = math.floor(tonumber(it.dmg) or 0)
        it.label = cleanLabel(it.label)
        it.prio = it.prio or 2
        it.current = it.current or 0
        it.is_waiting = false
        it.craft_task = nil
        it.warned = false
        it.fallbackChecked = false
        it.qtyDiagLogged = false
        it.nextCheck = 0
      end
    end
    if type(data.running) == "boolean" then
      running = data.running
    end
  end
end

-------------------- ПОДКЛЮЧЕНИЕ К МЭ (АДАПТЕР + ИНТЕРФЕЙС) --------------------
local function connectAE()
  if component.isAvailable("me_interface") then
    ae = component.me_interface
    aeKind = "me_interface"
    return true
  end
  for addr, ctype in component.list() do
    if tostring(ctype):find("me_") then
      local ok, proxy = pcall(component.proxy, addr)
      if ok and proxy then
        ae = proxy
        aeKind = tostring(ctype)
        return true
      end
    end
  end
  ae = nil
  aeKind = "Нет связи"
  return false
end

local function isValidStack(s)
  return type(s) == "table" and (s.name ~= nil or s.id ~= nil)
end

local function extractFullName(s)
  if type(s) ~= "table" then return nil end
  local id = (type(s.id) == "string" and s.id ~= "") and s.id or nil
  local nm = (type(s.name) == "string" and s.name ~= "") and s.name or nil
  if id and id:find(":", 1, true) then return id end
  if nm and nm:find(":", 1, true) then return nm end
  if type(s.mod_id) == "string" and s.mod_id ~= "" then
    local short = nm or id
    if short then return s.mod_id .. ":" .. short end
  end
  return id or nm
end

local function extractDmg(s)
  if type(s) ~= "table" then return 0 end
  return math.floor(tonumber(s.damage or s.dmg or s.meta) or 0)
end

local function parseItemId(rawId)
  rawId = cleanLabel(rawId):match("^%s*(.-)%s*$")
  if not rawId or rawId == "" then return nil, 0 end
  local base, meta = rawId:match("^(.+):(%d+)$")
  if base and base ~= "" and meta then
    return base, math.floor(tonumber(meta) or 0)
  end
  return rawId, 0
end

local function readInterfaceSlot()
  if not ae and not connectAE() then return nil end

  local interfaces = { ae }
  for addr in component.list("me_interface") do
    local ok, proxy = pcall(component.proxy, addr)
    if ok and proxy and proxy ~= ae then
      interfaces[#interfaces + 1] = proxy
    end
  end

  for _, iface in ipairs(interfaces) do
    if iface.getStackInSlot ~= nil then
      for slot = 1, 18 do
        local s = safe(iface.getStackInSlot, slot)
        if isValidStack(s) then return s end
      end
    end
  end

  if component.isAvailable("inventory_controller") then
    local inv = component.inventory_controller
    for side = 0, 5 do
      for slot = 1, 18 do
        local s = safe(inv.getStackInSlot, side, slot)
        if isValidStack(s) then return s end
      end
    end
  end

  return nil
end

-------------------- МОНИТОРИНГ МЭ --------------------
local function refreshPowerAndCpus()
  if not ae then return end

  local stored = tonumber(safe(ae.getStoredPower))
  local maxP   = tonumber(safe(ae.getMaxStoredPower))
  local newPct = 100
  if stored and maxP and maxP > 0 then
    newPct = math.min(100, math.floor((stored / maxP) * 100 + 0.5))
  end

  local rawCpus = safe(ae.getCpus)
  local list = {}
  if type(rawCpus) == "table" then
    iterTable(rawCpus, function(c, idx)
      if type(c) == "table" then
        local cname = (type(c.name) == "string" and c.name ~= "") and c.name or nil
        list[#list + 1] = {
          name = cname or ("ЦП #" .. tostring(idx)),
          rawName = cname,
          busy = not not (c.busy or c.isBusy),
          storage = math.floor(tonumber(c.storage) or 0),
          coprocessors = math.floor(tonumber(c.coprocessors) or 0),
        }
      end
    end)
  end

  local changed = (aePower.pct ~= newPct or #aeCpus ~= #list)
  if not changed then
    for i = 1, #list do
      if aeCpus[i].busy ~= list[i].busy then
        changed = true
        break
      end
    end
  end

  aePower.pct = newPct
  aeCpus = list
  if changed then dirtyHeader = true end
  if activeTab == "ЦП" and changed then dirtyList = true end
end

local function stackMatchesItem(s, it)
  if type(s) ~= "table" then return false end
  local sd = extractDmg(s)
  if sd ~= (it.dmg or 0) then return false end

  local sFull = extractFullName(s)
  if sFull and sFull == it.name then return true end
  if s.id and s.id == it.name then return true end
  if s.name and s.name == it.name then return true end

  if not tostring(it.name):find(":", 1, true) then
    local itShort = tostring(it.name)
    local sShort  = sFull and (tostring(sFull):match(":(.+)$") or tostring(sFull)) or ""
    if sShort ~= "" and sShort == itShort then return true end
  end

  local sLabel = cleanLabel(s.label or s.display_name or s.displayName)
  if it.label and it.label ~= "" and sLabel == it.label then return true end
  return false
end

-------------------- ТОЧЕЧНЫЙ ПОИСК ШАБЛОНА --------------------
local function findCraftObj(it)
  if not ae or ae.getCraftables == nil then return nil end
  if not it.name or it.name == "" then return nil end

  -- Используем ТОЛЬКО валидные ключи OC AE2 (name/damage/label), чтобы не получить весь список из 1000+ схем
  local filters = {
    { name = it.name, damage = it.dmg or 0 },
    { name = it.name },
  }
  if not tostring(it.name):find(":", 1, true) and it.label and it.label ~= "" then
    filters[#filters + 1] = { label = it.label }
  end

  for _, f in ipairs(filters) do
    local res = safe(ae.getCraftables, f)
    if type(res) == "table" then
      local len = math.min(tblLen(res), 50)
      for i = 1, len do
        local c = res[i]
        if (type(c) == "table" or type(c) == "userdata") and c.request ~= nil then
          if f.damage ~= nil then
            return c
          end
          if c.getItemStack ~= nil then
            local ok, st = pcall(c.getItemStack)
            if not ok then ok, st = pcall(c.getItemStack, c) end
            if ok and stackMatchesItem(st, it) then
              return c
            end
          elseif (it.dmg or 0) == 0 then
            return c
          end
        end
      end
    end
  end

  return nil
end

local function queryItemQty(it)
  if not ae or not it then return 0 end
  local name = it.name
  local dmg = it.dmg or 0

  if ae.getItemDetail ~= nil then
    local ok, data = pcall(ae.getItemDetail, { id = name, dmg = dmg })
    if ok and data and data.all ~= nil then
      local ok2, st = pcall(data.all)
      if not ok2 then ok2, st = pcall(data.all, data) end
      if ok2 and type(st) == "table" then
        local q = math.floor(tonumber(st.qty or st.size or st.count) or 0)
        if q > 0 then return q end
      end
    end
  end

  if ae.getItemsInNetwork ~= nil then
    local filters = {
      { name = name, damage = dmg },
      { name = name },
    }
    if not tostring(name):find(":", 1, true) and it.label and it.label ~= "" then
      filters[#filters + 1] = { label = it.label }
    end

    local lastErr = nil
    for _, f in ipairs(filters) do
      local ok, res = pcall(ae.getItemsInNetwork, f)
      if not ok then
        lastErr = tostring(res)
      elseif type(res) == "table" then
        local len = tblLen(res)
        if len > 0 and len <= 200 then
          local qty = 0
          local matched = false
          iterTable(res, function(s)
            if stackMatchesItem(s, it) then
              qty = qty + math.floor(tonumber(s.size or s.qty or s.count) or 0)
              matched = true
            end
          end)
          if matched then return qty end
        end
      end
    end

    if lastErr and not it.qtyDiagLogged then
      it.qtyDiagLogged = true
      logMsg("getItemsInNetwork err: " .. trunc(lastErr, 24), "WARN")
    end
  end

  return 0
end

local function scanOneItem(it)
  if not it or not ae then return end
  local now = computer.uptime()

  if not tostring(it.name):find(":", 1, true) and not it.fallbackChecked then
    findCraftObj(it)
  end

  local qty = queryItemQty(it)
  local changed = false

  if it.current ~= qty then
    it.current = qty
    changed = true
  end

  if it.is_waiting then
    local done = false
    if it.craft_task then
      local ok1, d = pcall(function() return it.craft_task.isDone and it.craft_task.isDone() end)
      local ok2, c = pcall(function() return it.craft_task.isCanceled and it.craft_task.isCanceled() end)
      if (ok1 and d) or (ok2 and c) then
        done = true
      end
    else
      if it.current >= (it.wait_qty or 0) + (it.last_batch or 0) or it.current >= it.target then
        done = true
      end
    end
    if now > (it.wait_timeout or 0) then
      done = true
      logMsg("Сброс таймаута: " .. trunc(it.label, 22), "WARN")
    end
    if done then
      it.is_waiting = false
      it.craft_task = nil
      it.nextCheck = now + 4
      local freshQty = queryItemQty(it)
      if freshQty ~= it.current then it.current = freshQty end
      changed = true
    end
  end

  if changed then
    dirtyList = true
    dirtyTabs = true
    dirtyHeader = true
  end
end

-------------------- ДВИЖОК ЗАКАЗА КРАФТА --------------------
local function dispatchCraft(it, amount, freeCpus)
  if not ae then return false end
  local now = computer.uptime()

  if ae.requestCrafting ~= nil then
    local ok, res = pcall(ae.requestCrafting, { id = it.name, dmg = it.dmg }, amount)
    if ok and res then
      it.warned = false
      it.is_waiting = true
      it.wait_qty = it.current
      it.last_batch = amount
      it.wait_timeout = now + cfg.craftTimeout
      it.craft_task = (type(res) == "table" or type(res) == "userdata") and res or nil
      logMsg(string.format("Заказ +%d %s", amount, trunc(it.label, 24)), "OK")
      dirtyList = true; dirtyHeader = true; dirtyTabs = true
      return true
    end
  end

  local craftObj = findCraftObj(it)
  if craftObj and craftObj.request ~= nil then
    it.warned = false
    local cpuName = freeCpus and freeCpus[1]
    local ok, res, errReason = false, nil, nil
    if cpuName and cpuName ~= "" then
      ok, res, errReason = pcall(function() return craftObj.request(amount, false, cpuName) end)
      if not ok then
        ok, res, errReason = pcall(function() return craftObj:request(amount, false, cpuName) end)
      end
    end
    if not ok or not res then
      ok, res, errReason = pcall(function() return craftObj.request(amount) end)
    end
    if not ok or not res then
      ok, res, errReason = pcall(function() return craftObj:request(amount) end)
    end

    if ok and res then
      if type(res) == "table" or type(res) == "userdata" then
        local okC, canceled = pcall(function() return res.isCanceled and res.isCanceled() end)
        if okC and canceled then
          logMsg("Отмена (нет ресов/ЦП): " .. trunc(it.label, 20), "WARN")
          it.nextCheck = now + 15
          return false
        end
        it.craft_task = res
      else
        it.craft_task = nil
      end
      if cpuName and freeCpus then table.remove(freeCpus, 1) end
      it.is_waiting = true
      it.wait_qty = it.current
      it.last_batch = amount
      it.wait_timeout = now + cfg.craftTimeout
      logMsg(string.format("Заказ +%d %s", amount, trunc(it.label, 24)), "OK")
      dirtyList = true; dirtyHeader = true; dirtyTabs = true
      return true
    else
      local msg = errReason and tostring(errReason) or "нет ресов или занят ЦП"
      logMsg("Отказ (" .. trunc(msg, 18) .. "): " .. trunc(it.label, 18), "WARN")
      it.nextCheck = now + 10
      return false
    end
  end

  if not it.warned then
    logMsg("Нет шаблона в МЭ: " .. trunc(it.label, 22), "ERR")
    it.warned = true
  end
  it.nextCheck = now + 30
  dirtyList = true
  return false
end

local function processCraft()
  if not running or not ae then return end
  if aePower.pct < cfg.minPowerPct then return end

  local activeCount = 0
  for _, it in ipairs(items) do
    if it.is_waiting then activeCount = activeCount + 1 end
  end
  if activeCount >= cfg.maxConcurrent then return end

  local freeCpus = {}
  local freeTotal = 0
  for _, c in ipairs(aeCpus) do
    if not c.busy then
      freeTotal = freeTotal + 1
      if c.rawName then
        freeCpus[#freeCpus + 1] = c.rawName
      end
    end
  end

  if #aeCpus > 0 and (freeTotal - cfg.reserveCpus) <= 0 then return end

  local now = computer.uptime()
  local candidates = {}
  for _, it in ipairs(items) do
    if not it.paused and not it.is_waiting and it.current < it.target and now >= (it.nextCheck or 0) then
      candidates[#candidates + 1] = it
    end
  end
  if #candidates == 0 then return end

  table.sort(candidates, function(a, b)
    local pa, pb = a.prio or 2, b.prio or 2
    if pa ~= pb then return pa < pb end
    local ra = (a.target > 0) and (a.current / a.target) or 1
    local rb = (b.target > 0) and (b.current / b.target) or 1
    return ra < rb
  end)

  local it = candidates[1]
  local need = math.min(it.batch, it.target - it.current)
  if need > 0 then
    dispatchCraft(it, need, freeCpus)
  end
end

-------------------- ФИЛЬТРЫ, СОРТИРОВКА И СТРАНИЦЫ --------------------
local function getCounts()
  local cAll, cAct, cLow, cPau = #items, 0, 0, 0
  for _, it in ipairs(items) do
    if it.is_waiting or (running and not it.paused and it.current < it.target) then cAct = cAct + 1 end
    if it.current < it.target then cLow = cLow + 1 end
    if it.paused then cPau = cPau + 1 end
  end
  return { ["ВСЕ"] = cAll, ["АКТИВ"] = cAct, ["МАЛО"] = cLow, ["ПАУЗА"] = cPau, ["ЦП"] = #aeCpus }
end

local function getFilteredIndices()
  local list = {}
  local q = unicode.lower(searchQuery)
  for idx, it in ipairs(items) do
    local matchTab = true
    if activeTab == "АКТИВ" then
      matchTab = it.is_waiting or (running and not it.paused and it.current < it.target)
    elseif activeTab == "МАЛО" then
      matchTab = it.current < it.target
    elseif activeTab == "ПАУЗА" then
      matchTab = it.paused
    end
    local matchSearch = (q == "") or unicode.lower(it.label):find(q, 1, true) or unicode.lower(it.name):find(q, 1, true)
    if matchTab and matchSearch then
      list[#list + 1] = idx
    end
  end

  table.sort(list, function(ia, ib)
    local a, b = items[ia], items[ib]
    if sortMode == "ПРИОР" then
      if (a.prio or 2) ~= (b.prio or 2) then return (a.prio or 2) < (b.prio or 2) end
      local ra = (a.target > 0) and (a.current / a.target) or 1
      local rb = (b.target > 0) and (b.current / b.target) or 1
      if ra ~= rb then return ra < rb end
    elseif sortMode == "%" then
      local ra = (a.target > 0) and (a.current / a.target) or 1
      local rb = (b.target > 0) and (b.current / b.target) or 1
      if ra ~= rb then return ra < rb end
    elseif sortMode == "ИМЯ" then
      return unicode.lower(a.label) < unicode.lower(b.label)
    end
    return ia < ib
  end)

  return list
end

-------------------- ОТРИСОВКА --------------------
local function drawText(x, y, txt, fg, bg)
  if fg then gpu.setForeground(fg) end
  if bg then gpu.setBackground(bg) end
  gpu.set(x, y, txt)
end

local function fillRect(x, y, w, h, ch, fg, bg)
  if w <= 0 or h <= 0 then return end
  if fg then gpu.setForeground(fg) end
  if bg then gpu.setBackground(bg) end
  gpu.fill(x, y, w, h, ch or " ")
end

local function drawBox(x, y, w, h, title, fg, bg)
  fillRect(x, y, w, h, " ", fg, bg)
  gpu.setForeground(fg or C.BORDER)
  gpu.setBackground(bg or C.PANEL)
  gpu.set(x, y, "╭" .. string.rep("─", w - 2) .. "╮")
  gpu.set(x, y + h - 1, "╰" .. string.rep("─", w - 2) .. "╯")
  for row = y + 1, y + h - 2 do
    gpu.set(x, row, "│")
    gpu.set(x + w - 1, row, "│")
  end
  if title and #title > 0 then
    drawText(x + 2, y, " " .. title .. " ", C.ACCENT, bg or C.PANEL)
  end
end

local function drawProgressBar(x, y, width, pct, fg, bg)
  pct = math.max(0, math.min(100, pct))
  local filled = math.floor((pct / 100) * width + 0.5)
  if filled > 0 then
    drawText(x, y, string.rep("█", filled), fg, bg)
  end
  if filled < width then
    drawText(x + filled, y, string.rep("░", width - filled), C.MUTED, bg)
  end
end

-------------------- ГЕОМЕТРИЯ ИНТЕРФЕЙСА --------------------
local HEADER_H = 3
local TAB_Y    = 4
local LIST_Y   = 6
local LOG_H    = math.min(6, math.max(3, math.floor(H * 0.14)))
local BTN_H    = 3
local LIST_H   = math.max(6, H - LIST_Y - LOG_H - BTN_H - 2)
local BTN_Y    = LIST_Y + LIST_H + 1
local LOG_Y    = BTN_Y + BTN_H + 1

local HAS_SIDEBAR = (W >= 112)
local SIDE_W = HAS_SIDEBAR and 36 or 0
local MAIN_W = HAS_SIDEBAR and (W - SIDE_W - 1) or W

local TABS_MONITOR = { "АКТИВ", "ВСЕ", "ЦП" }
local TABS_ITEMS   = { "ВСЕ", "АКТИВ", "МАЛО", "ПАУЗА", "ЦП" }
local hdrRegions  = {}
local tabRegions  = {}
local btnRegions  = {}
local sideRegions = {}
local lastTotalFiltered = 0

-------------------- ПАНЕЛИ --------------------
local function drawHeader()
  if not chromeDrawn then
    fillRect(1, 1, W, 1, " ", C.TEXT, C.HEADER)
    drawText(1, 3, string.rep("─", W), C.BORDER, C.HEADER)
  end
  fillRect(1, 2, W, 1, " ", C.TEXT, C.HEADER)

  local compact = (W < 104)
  drawText(2, 2, "▎", C.ACCENT, C.HEADER)
  drawText(4, 2, compact and "HYPERION" or "AE2 HYPERION", C.TEXT, C.HEADER)

  local aeCol = ae and C.OK or C.ERR
  drawText(compact and 14 or 18, 2, ae and "[AE2 ОК]" or "[НЕТ AE2]", aeCol, C.HEADER)

  local pwrX = compact and 24 or 28
  drawText(pwrX, 2, "ЭНЕРГ", C.MUTED, C.HEADER)
  if not compact then
    drawProgressBar(pwrX + 6, 2, 6, aePower.pct, aePower.pct < cfg.minPowerPct and C.ERR or C.OK, C.HEADER)
    drawText(pwrX + 13, 2, string.format("%3d%%", aePower.pct), C.TEXT, C.HEADER)
  else
    drawText(pwrX + 6, 2, string.format("%d%%", aePower.pct), aePower.pct < cfg.minPowerPct and C.ERR or C.OK, C.HEADER)
  end

  local busyCpus = 0
  for _, c in ipairs(aeCpus) do if c.busy then busyCpus = busyCpus + 1 end end
  local cpuX = compact and 35 or 47
  drawText(cpuX, 2, string.format("ЦП:%d/%d", busyCpus, #aeCpus), C.ACCENT2, C.HEADER)

  if not compact then
    local waitCount = 0
    for _, it in ipairs(items) do if it.is_waiting then waitCount = waitCount + 1 end end
    drawText(58, 2, string.format("ЗАДАЧ:%d/%d", waitCount, cfg.maxConcurrent), C.TEXT, C.HEADER)
    local ramPct = freeRamPct()
    drawText(71, 2, string.format("СВОБ:%d%%", ramPct), ramPct < 20 and C.ERR or C.MUTED, C.HEADER)
  end

  hdrRegions = {}
  local exitTxt = " ВЫХОД "
  local cfgTxt  = " НАСТРОЙКИ "
  local runTxt  = running and " > РАБОТАЕТ " or " = ОЖИДАНИЕ "
  if running and aePower.pct < cfg.minPowerPct then runTxt = " ! МАЛО ЭН. " end
  local runBg   = (running and aePower.pct >= cfg.minPowerPct) and C.OK or C.ERR
  local refTxt  = " ОБНОВИТЬ "

  local xExit = W - unicode.len(exitTxt)
  local xCfg  = xExit - unicode.len(cfgTxt) - 1
  local xRun  = xCfg - unicode.len(runTxt) - 1
  local xRef  = xRun - unicode.len(refTxt) - 1

  drawText(xRef, 2, refTxt, C.ACCENT, C.BTN)
  hdrRegions[#hdrRegions + 1] = { id = "REFRESH", x1 = xRef, x2 = xRef + unicode.len(refTxt) - 1 }

  drawText(xRun, 2, runTxt, C.BG, runBg)
  hdrRegions[#hdrRegions + 1] = { id = "TOGGLE", x1 = xRun, x2 = xRun + unicode.len(runTxt) - 1 }

  drawText(xCfg, 2, cfgTxt, C.TEXT, C.BTN)
  hdrRegions[#hdrRegions + 1] = { id = "SETTINGS", x1 = xCfg, x2 = xCfg + unicode.len(cfgTxt) - 1 }

  drawText(xExit, 2, exitTxt, C.ERR, C.BTN)
  hdrRegions[#hdrRegions + 1] = { id = "EXIT", x1 = xExit, x2 = xExit + unicode.len(exitTxt) - 1 }
end

local function drawTabBar()
  tabRegions = {}
  local counts = getCounts()
  local tabList = (viewMode == "MONITOR") and TABS_MONITOR or TABS_ITEMS
  drawText(1, TAB_Y, " ", C.TEXT, C.BG)
  local x = 2
  for _, t in ipairs(tabList) do
    local tName = (t == "АКТИВ" and viewMode == "MONITOR") and "В РАБОТЕ" or t
    local label = string.format(" %s (%d) ", tName, counts[t] or 0)
    local active = (activeTab == t)
    local fg = active and C.BG or C.TEXT
    local bg = active and C.ACCENT or C.BTN
    drawText(x, TAB_Y, label, fg, bg)
    tabRegions[#tabRegions + 1] = { tab = t, x1 = x, x2 = x + unicode.len(label) - 1, y = TAB_Y }
    x = x + unicode.len(label)
    drawText(x, TAB_Y, " ", C.TEXT, C.BG)
    x = x + 1
  end

  drawText(x, TAB_Y, " ", C.TEXT, C.BG)
  local sortTxt = " СОРТ:" .. sortMode .. " "
  drawText(x + 1, TAB_Y, sortTxt, C.ACCENT2, C.BTN)
  tabRegions[#tabRegions + 1] = { action = "SORT", x1 = x + 1, x2 = x + unicode.len(sortTxt), y = TAB_Y }
  x = x + unicode.len(sortTxt) + 1
  drawText(x, TAB_Y, " ", C.TEXT, C.BG)
  x = x + 1

  local sW = math.max(1, W - x)
  if sW >= 6 then
    local sTxt = searchQuery == "" and "Поиск (/)..." or ("/" .. searchQuery)
    drawText(x, TAB_Y, padR(sTxt, sW), searchQuery == "" and C.MUTED or C.ACCENT, C.PANEL)
    tabRegions[#tabRegions + 1] = { action = "SEARCH", x1 = x, x2 = x + sW - 1, y = TAB_Y }
  elseif x <= W then
    fillRect(x, TAB_Y, W - x + 1, 1, " ", C.TEXT, C.BG)
  end

  if not chromeDrawn then
    drawText(1, TAB_Y + 1, string.rep("─", W), C.BORDER, C.BG)
  end
end

local function drawSidebar()
  if not HAS_SIDEBAR then return end
  local sx = MAIN_W + 2
  local it = selectedIdx and items[selectedIdx]
  local ramPct = freeRamPct()
  local sideKey = it and string.format("%d|%s|%s|%d|%d|%d|%d|%d|%s|%d|%d",
    selectedIdx, tostring(it.label), tostring(it.name), it.dmg or 0,
    it.current or 0, it.target or 0, it.batch or 0, it.prio or 2,
    aeKind, cfg.reserveCpus, ramPct)
    or string.format("NONE|%s|%d|%d", aeKind, cfg.reserveCpus, ramPct)

  if lastSideKey == sideKey then return end
  lastSideKey = sideKey

  sideRegions = {}
  if not chromeDrawn then
    for y = LIST_Y, LIST_Y + LIST_H - 1 do
      drawText(MAIN_W + 1, y, "│", C.BORDER, C.BG)
    end
  end
  fillRect(sx, LIST_Y, SIDE_W - 1, LIST_H, " ", C.TEXT, C.PANEL)
  drawText(sx + 1, LIST_Y, "▎ ИНСПЕКТОР", C.ACCENT, C.PANEL)
  drawText(sx + 1, LIST_Y + 1, string.rep("─", SIDE_W - 3), C.BORDER, C.PANEL)
  if not it then
    drawText(sx + 1, LIST_Y + 3, "Нажмите на предмет в списке,", C.MUTED, C.PANEL)
    drawText(sx + 1, LIST_Y + 4, "чтобы увидеть подробности", C.MUTED, C.PANEL)
    drawText(sx + 1, LIST_Y + 5, "и быстрые настройки.", C.MUTED, C.PANEL)
  else
    local y = LIST_Y + 2
    drawText(sx + 1, y, trunc(it.label, SIDE_W - 3), C.TEXT, C.PANEL); y = y + 1
    drawText(sx + 1, y, trunc(it.name .. ":" .. (it.dmg or 0), SIDE_W - 3), C.MUTED, C.PANEL); y = y + 2

    local pct = (it.target > 0) and math.min(100, math.floor((it.current / it.target) * 100)) or 100
    drawText(sx + 1, y, string.format("Запас  : %s / %s (%d%%)", fmtNum(it.current), fmtNum(it.target), pct), C.ACCENT, C.PANEL); y = y + 1
    drawProgressBar(sx + 1, y, SIDE_W - 4, pct, pct >= 100 and C.OK or C.ACCENT2, C.PANEL); y = y + 2

    local deficit = math.max(0, it.target - it.current)
    local prioNames = { "ВЫСОКИЙ", "НОРМА", "НИЗКИЙ" }
    drawText(sx + 1, y, string.format("Нужно  : %s", fmtNum(deficit)), C.TEXT, C.PANEL); y = y + 1
    drawText(sx + 1, y, string.format("Пачка  : %d шт.", it.batch), C.ACCENT2, C.PANEL); y = y + 1
    drawText(sx + 1, y, string.format("Приор. : %s", prioNames[it.prio or 2]), C.TEXT, C.PANEL); y = y + 2

    if y + 4 < LIST_Y + LIST_H then
      drawText(sx + 1, y, " [ +50% ЦЕЛЬ ] ", C.OK, C.BTN)
      sideRegions[#sideRegions + 1] = { id = "TGT_UP", x1 = sx + 1, x2 = sx + 15, y = y }
      drawText(sx + 17, y, " [ -25% ЦЕЛЬ ] ", C.WARN, C.BTN)
      sideRegions[#sideRegions + 1] = { id = "TGT_DN", x1 = sx + 17, x2 = sx + 31, y = y }
      y = y + 2
      drawText(sx + 1, y, " [ ПАЧКА x2 ]  ", C.ACCENT, C.BTN)
      sideRegions[#sideRegions + 1] = { id = "BAT_UP", x1 = sx + 1, x2 = sx + 15, y = y }
      drawText(sx + 17, y, " [ ПАЧКА /2 ]  ", C.ACCENT2, C.BTN)
      sideRegions[#sideRegions + 1] = { id = "BAT_DN", x1 = sx + 17, x2 = sx + 31, y = y }
    end
  end

  local sy = LIST_Y + LIST_H - 3
  if sy > LIST_Y + 9 then
    drawText(sx + 1, sy, string.rep("─", SIDE_W - 3), C.BORDER, C.PANEL)
    drawText(sx + 1, sy + 1, string.format("Мост: %s", trunc(aeKind, SIDE_W - 9)), C.MUTED, C.PANEL)
    drawText(sx + 1, sy + 2, string.format("Резерв ЦП:%d  Своб:%d%%", cfg.reserveCpus, freeRamPct()), C.MUTED, C.PANEL)
  end
end

local function drawCpuView()
  rowCache = {}
  listHdrDrawn = false
  fillRect(1, LIST_Y, MAIN_W, LIST_H, " ", C.TEXT, C.BG)
  drawText(3, LIST_Y, padR("ИМЯ ЦП", 26) .. padR("ПАМЯТЬ", 14) .. padR("СОПРОЦ.", 10) .. "СТАТУС", C.MUTED, C.BG)
  for i = 1, math.min(#aeCpus, LIST_H - 2) do
    local c = aeCpus[i]
    local y = LIST_Y + 1 + i
    local st = c.busy and "[ЗАНЯТ]" or "[СВОБОД]"
    local col = c.busy and C.WARN or C.OK
    drawText(3, y, padR(c.name, 26) .. padR(fmtNum(c.storage) .. " B", 14) .. padR(tostring(c.coprocessors), 10), C.TEXT, C.BG)
    drawText(53, y, st, col, C.BG)
  end
  if #aeCpus == 0 then
    drawText(3, LIST_Y + 2, "Процессоры крафта (CPU) в МЭ не найдены.", C.MUTED, C.BG)
  end
  drawSidebar()
end

local function drawItemList()
  if activeTab == "ЦП" then
    lastTotalFiltered = 0
    local pageSig = viewMode .. "|CPU"
    if pageSig ~= lastPageSig then
      lastPageSig = pageSig
      dirtyBtns = true
    end
    drawCpuView()
    return
  end

  local filtered = getFilteredIndices()
  local total = #filtered
  lastTotalFiltered = total
  local rows = math.max(1, LIST_H - 1)
  if scroll > math.max(1, total - rows + 1) then
    scroll = math.max(1, total - rows + 1)
  end

  local totalPages = math.max(1, math.ceil(math.max(1, total) / rows))
  local curPage = math.min(totalPages, math.floor((scroll - 1) / rows) + 1)
  local pageSig = string.format("%s|%d|%d|%d", viewMode, curPage, totalPages, #items)
  if pageSig ~= lastPageSig then
    lastPageSig = pageSig
    dirtyBtns = true
  end

  local nameW = math.max(14, MAIN_W - 58)
  if not listHdrDrawn then
    local hdr = "  " .. padR("ПРИОР", 6) .. padR("ПРЕДМЕТ", nameW) .. padR("ЗАПАС / ЦЕЛЬ", 16) .. padR("ПРОГРЕСС", 12) .. padR("ПАЧКА", 8) .. "СТАТУС"
    drawText(1, LIST_Y, padR(hdr, MAIN_W), C.MUTED, C.BG)
    listHdrDrawn = true
  end

  local prioLabels = { "ВЫС  ", "НОРМ ", "НИЗ  " }
  local prioCols   = { C.ERR, C.ACCENT2, C.MUTED }

  for r = 1, rows do
    local fIdx = scroll + r - 1
    local realIdx = filtered[fIdx]
    local y = LIST_Y + r
    if realIdx and items[realIdx] then
      local it = items[realIdx]
      local isSel = (realIdx == selectedIdx)
      local rKey = string.format("%d|%s|%d|%s|%d|%d|%d|%s|%s|%s|%s",
        realIdx, tostring(isSel), it.prio or 2, tostring(it.label),
        it.current or 0, it.target or 0, it.batch or 0,
        tostring(it.paused), tostring(it.warned), tostring(it.is_waiting), tostring(running))

      if rowCache[r] ~= rKey then
        rowCache[r] = rKey
        local bg = isSel and C.SELECT or C.BG

        drawText(1, y, " ", C.TEXT, bg)
        local x = 2
        local p = it.prio or 2
        drawText(x, y, padR(prioLabels[p] or "НОРМ ", 6), prioCols[p] or C.TEXT, bg)
        x = x + 6

        drawText(x, y, padR(it.label, nameW - 1) .. " ", isSel and C.ACCENT or C.TEXT, bg)
        x = x + nameW

        local ratio = fmtNum(it.current) .. "/" .. fmtNum(it.target)
        local pct = (it.target > 0) and math.min(100, math.floor((it.current / it.target) * 100)) or 100
        local ratioCol = (it.current >= it.target) and C.OK or C.ACCENT
        drawText(x, y, padR(ratio, 16), ratioCol, bg)
        x = x + 16

        drawProgressBar(x, y, 10, pct, (it.current >= it.target) and C.OK or C.ACCENT2, bg)
        drawText(x + 10, y, "  ", C.TEXT, bg)
        x = x + 12

        drawText(x, y, padR(fmtNum(it.batch), 8), C.MUTED, bg)
        x = x + 8

        local st, stCol = "[ГОТОВ] ", C.OK
        if it.paused then st, stCol = "[ПАУЗА] ", C.ERR
        elseif it.warned then st, stCol = "[НЕТ ШАБ]", C.ERR
        elseif it.is_waiting then st, stCol = "[КРАФТ] ", C.WARN
        elseif it.current < it.target then
          st, stCol = running and "[ОЧЕРЕДЬ]" or "[НУЖНО] ", running and C.ACCENT2 or C.MUTED
        end
        local remW = MAIN_W - x + 1
        if remW > 0 then
          drawText(x, y, padR(st, remW), stCol, bg)
        end
      end
    else
      if total == 0 and r == 2 then
        local emptyKey = "EMPTY_MSG|" .. tostring(activeTab) .. "|" .. tostring(#items > 0)
        if rowCache[r] ~= emptyKey then
          rowCache[r] = emptyKey
          local msg = (activeTab == "АКТИВ" and #items > 0)
            and "  Сейчас ничего не крафтится. Нажмите [ ПРЕДМЕТЫ ] внизу, чтобы открыть весь список."
            or  "  Список пуст. Положите предмет в МЭ Интерфейс и нажмите [+ ИНТЕРФЕЙС], или [+ ПО ID]."
          drawText(1, y, padR(msg, MAIN_W), C.MUTED, C.BG)
        end
      elseif rowCache[r] ~= "EMPTY" then
        rowCache[r] = "EMPTY"
        fillRect(1, y, MAIN_W, 1, " ", C.TEXT, C.BG)
      end
    end
  end

  drawSidebar()
end

local function drawButtons()
  fillRect(1, BTN_Y - 1, W, BTN_H + 1, " ", C.TEXT, C.BG)
  drawText(1, BTN_Y - 1, string.rep("─", W), C.BORDER, C.BG)

  local btns
  if viewMode == "MONITOR" then
    btns = {
      { id = "TO_ITEMS", txt = string.format(" ПРЕДМЕТЫ (%d) ", #items), fg = C.BG, bg = C.ACCENT },
      { id = "ADD_SLOT", txt = " + ИНТЕРФЕЙС ", fg = C.OK },
      { id = "ADD_ID",   txt = " + ПО ID ",     fg = C.ACCENT },
    }
  else
    btns = {
      { id = "TO_MON",   txt = " < МОНИТОР ",   fg = C.BG, bg = C.ACCENT },
      { id = "ADD_SLOT", txt = " + ИНТЕРФЕЙС ", fg = C.OK },
      { id = "ADD_ID",   txt = " + ПО ID ",     fg = C.ACCENT },
      { id = "EDIT_NAME",txt = " ИМЯ ",         fg = C.TEXT },
      { id = "EDIT_TGT", txt = " ЦЕЛЬ ",        fg = C.TEXT },
      { id = "EDIT_BAT", txt = " ПАЧКА ",       fg = C.ACCENT2 },
      { id = "CRAFT_1",  txt = " КРАФТ ",       fg = C.OK },
      { id = "PAUSE",    txt = " ПАУЗА ",       fg = C.WARN },
      { id = "PRIO",     txt = " ПРИОР. ",      fg = C.ACCENT2 },
      { id = "DEL",      txt = " УДАЛИТЬ ",     fg = C.ERR },
    }
  end

  btnRegions = {}
  local x = 2
  for _, b in ipairs(btns) do
    local bw = unicode.len(b.txt)
    if x + bw + 1 <= W - 22 then
      drawText(x, BTN_Y + 1, b.txt, b.fg, b.bg or C.BTN)
      btnRegions[#btnRegions + 1] = { id = b.id, x1 = x, x2 = x + bw - 1, y1 = BTN_Y, y2 = BTN_Y + 2 }
      x = x + bw + 1
    end
  end

  -- Блок страниц справа внизу (удобно при 100+ предметах)
  local rows = math.max(1, LIST_H - 1)
  local totalPages = math.max(1, math.ceil(math.max(1, lastTotalFiltered) / rows))
  local curPage = math.min(totalPages, math.floor((scroll - 1) / rows) + 1)
  local pageTxt = string.format(" Стр.%d/%d ", curPage, totalPages)
  local prevTxt = " < "
  local nextTxt = " > "

  local xNext = W - unicode.len(nextTxt) - 1
  local xPage = xNext - unicode.len(pageTxt)
  local xPrev = xPage - unicode.len(prevTxt)

  if xPrev > x then
    drawText(xPrev, BTN_Y + 1, prevTxt, curPage > 1 and C.ACCENT or C.MUTED, C.BTN)
    btnRegions[#btnRegions + 1] = { id = "PAGE_PREV", x1 = xPrev, x2 = xPrev + unicode.len(prevTxt) - 1, y1 = BTN_Y, y2 = BTN_Y + 2 }
    drawText(xPage, BTN_Y + 1, pageTxt, C.TEXT, C.PANEL)
    drawText(xNext, BTN_Y + 1, nextTxt, curPage < totalPages and C.ACCENT or C.MUTED, C.BTN)
    btnRegions[#btnRegions + 1] = { id = "PAGE_NEXT", x1 = xNext, x2 = xNext + unicode.len(nextTxt) - 1, y1 = BTN_Y, y2 = BTN_Y + 2 }
  end
end

local function drawLogs()
  if not chromeDrawn then
    drawText(1, LOG_Y - 1, string.rep("═", W), C.BORDER, C.BG)
  end
  drawText(1, LOG_Y, padR(" ЖУРНАЛ СЕТИ (" .. aeKind .. ")", W), C.MUTED, C.BG)
  local maxShow = math.min(#logs, LOG_H)
  for i = 1, LOG_H do
    local l = (i <= maxShow) and logs[#logs - maxShow + i] or nil
    if l then
      drawText(1, LOG_Y + i, padR(" " .. l.tag .. " " .. trunc(l.text, W - 10), W), l.color, C.BG)
    else
      drawText(1, LOG_Y + i, string.rep(" ", W), C.TEXT, C.BG)
    end
  end
end

-------------------- НЕБЛОКИРУЮЩИЕ ОКНА --------------------
local function drawModal()
  if not modal then return end
  if modal.kind == "PROMPT" then
    local mw = math.min(64, W - 6)
    local mh = 8
    local mx = math.floor((W - mw) / 2)
    local my = math.floor((H - mh) / 2)
    drawBox(mx, my, mw, mh, modal.title, C.BORDER_HI, C.PANEL)
    drawText(mx + 2, my + 2, trunc(modal.label, mw - 4), C.TEXT, C.PANEL)
    fillRect(mx + 2, my + 3, mw - 4, 1, " ", C.ACCENT, C.BG)
    drawText(mx + 3, my + 3, trunc(modal.buf .. "_", mw - 6), C.ACCENT, C.BG)
    drawText(mx + 2, my + 5, " [ ОК ] ", C.BG, C.OK)
    drawText(mx + 12, my + 5, " [ ОТМЕНА ] ", C.ERR, C.BTN)
    drawText(mx + 26, my + 5, "[Enter] Подтвердить", C.MUTED, C.PANEL)
    modal.box = { mx = mx, my = my, mw = mw, mh = mh }
  elseif modal.kind == "SETTINGS" then
    local mw = math.min(62, W - 6)
    local mh = 14
    local mx = math.floor((W - mw) / 2)
    local my = math.floor((H - mh) / 2)
    drawBox(mx, my, mw, mh, "НАСТРОЙКИ HYPERION", C.BORDER_HI, C.PANEL)
    local fields = {
      { key = "scanInterval",  label = "Цикл проверки (сек)",      step = 1,  min = 2 },
      { key = "craftInterval", label = "Интервал заказа (сек)",    step = 1,  min = 1 },
      { key = "maxConcurrent", label = "Макс. крафтов сразу",      step = 1,  min = 1 },
      { key = "reserveCpus",   label = "Резерв ЦП для игрока",     step = 1,  min = 0 },
      { key = "minPowerPct",   label = "Мин. заряд МЭ (%)",        step = 5,  min = 0 },
      { key = "craftTimeout",  label = "Таймаут задачи (сек)",     step = 30, min = 30 },
    }
    modal.fields = fields
    for i, f in ipairs(fields) do
      local y = my + 2 + i
      local sel = (modal.sel == i)
      local bg = sel and C.SELECT or C.PANEL
      fillRect(mx + 2, y, mw - 4, 1, " ", C.TEXT, bg)
      drawText(mx + 3, y, padR(f.label, 32), sel and C.ACCENT or C.TEXT, bg)
      drawText(mx + 38, y, "[-] " .. string.format("%4d", cfg[f.key]) .. " [+]", C.ACCENT2, bg)
    end
    drawText(mx + 2, my + mh - 2, "[Стрелки] или клик [-/+]", C.MUTED, C.PANEL)
    drawText(mx + mw - 23, my + mh - 2, " [ СОХРАНИТЬ И ЗАКР. ] ", C.BG, C.OK)
    modal.box = { mx = mx, my = my, mw = mw, mh = mh }
  end
end

local function renderUI(immediate)
  if modal then
    if dirtyFull then
      fillRect(1, 1, W, H, " ", C.TEXT, C.BG)
      dirtyFull = false
      chromeDrawn = false
      rowCache = {}
      listHdrDrawn = false
      lastSideKey = nil
      lastPageSig = nil
      drawHeader(); drawTabBar(); drawItemList(); drawButtons(); drawLogs()
      chromeDrawn = true
      dirtyHeader = false; dirtyTabs = false; dirtyList = false; dirtyBtns = false; dirtyLogs = false
      drawModal()
    end
    return
  end

  local now = computer.uptime()
  if not immediate and not forceRender and not dirtyFull then
    if now - lastBgRender < 1.0 then return end
  end

  local didDraw = false
  if dirtyFull then
    fillRect(1, 1, W, H, " ", C.TEXT, C.BG)
    dirtyFull = false
    chromeDrawn = false
    rowCache = {}
    listHdrDrawn = false
    lastSideKey = nil
    lastPageSig = nil
    dirtyHeader = true; dirtyTabs = true; dirtyList = true; dirtyBtns = true; dirtyLogs = true
  end
  if dirtyHeader then drawHeader(); dirtyHeader = false; didDraw = true end
  if dirtyTabs   then drawTabBar(); dirtyTabs = false; didDraw = true end
  if dirtyList   then drawItemList(); dirtyList = false; didDraw = true end
  if dirtyBtns   then drawButtons(); dirtyBtns = false; didDraw = true end
  if dirtyLogs   then drawLogs(); dirtyLogs = false; didDraw = true end

  if didDraw then
    chromeDrawn = true
    lastBgRender = now
    forceRender = false
  end
end

-------------------- МОДАЛЬНЫЕ ДИАЛОГИ --------------------
local function openPrompt(title, label, initial, onConfirm)
  modal = {
    kind = "PROMPT",
    title = title,
    label = label,
    buf = tostring(initial or ""),
    onConfirm = onConfirm,
  }
  drawModal()
end

local function addItemFlow(name, dmg, defLabel)
  defLabel = cleanLabel(defLabel)
  for idx, it in ipairs(items) do
    if it.name == name and (it.dmg or 0) == (dmg or 0) then
      selectedIdx = idx
      dirtyList = true
      logMsg("Уже в списке: " .. trunc(it.label, 22), "WARN")
      return
    end
  end
  openPrompt("ДОБАВЛЕНИЕ (1/3)", "Название предмета (Enter = оставить):", defLabel, function(nVal)
    local chosenLabel = cleanLabel(nVal):match("^%s*(.-)%s*$")
    if not chosenLabel or chosenLabel == "" then chosenLabel = defLabel end
    local isCustom = (chosenLabel ~= defLabel)
    openPrompt("ДОБАВЛЕНИЕ (2/3)", "Сколько держать в МЭ (" .. trunc(chosenLabel, 22) .. "):", "64", function(tVal)
      local target = math.max(1, math.floor(tonumber(tVal) or 64))
      openPrompt("ДОБАВЛЕНИЕ (3/3)", "Размер пачки заказа (Batch):", tostring(math.min(16, target)), function(bVal)
        local batch = math.max(1, math.floor(tonumber(bVal) or 16))
        local newIt = {
          name = name, dmg = dmg or 0, label = chosenLabel, customLabel = isCustom,
          target = target, batch = batch, prio = 2, paused = false, current = 0,
          nextCheck = 0, fallbackChecked = false, qtyDiagLogged = false,
        }
        items[#items + 1] = newIt
        selectedIdx = #items
        saveData()
        logMsg("Добавлен: " .. trunc(chosenLabel, 18) .. " [" .. name .. ":" .. (dmg or 0) .. "]", "OK")
        scanOneItem(newIt)
        dirtyList = true; dirtyTabs = true; dirtyBtns = true
      end)
    end)
  end)
end

local function addFromSlot1()
  if not ae and not connectAE() then return logMsg("МЭ не подключена!", "ERR") end
  local stack = readInterfaceSlot()
  if not isValidStack(stack) then
    return logMsg("Интерфейс пуст (положите предмет в слот 1)", "ERR")
  end
  local name = extractFullName(stack)
  if not name or name == "" then
    return logMsg("Не удалось прочитать ID предмета", "ERR")
  end
  local dmg = extractDmg(stack)
  local label = cleanLabel(stack.label or stack.display_name or stack.displayName or name)
  addItemFlow(name, dmg, label)
end

local function addById()
  openPrompt("ДОБАВИТЬ ПО ID", "ID предмета (напр. minecraft:iron_ingot или mod:item:2):", "", function(rawId)
    local name, dmg = parseItemId(rawId)
    if not name or name == "" then return end
    addItemFlow(name, dmg, name)
  end)
end

-------------------- ОБРАБОТКА ВВОДА --------------------
local function handleModalKey(char, code)
  if modal.kind == "PROMPT" then
    if code == 28 then
      local cb = modal.onConfirm
      local val = modal.buf
      modal = nil
      dirtyFull = true
      if cb then cb(val) end
    elseif code == 14 then
      if unicode.len(modal.buf) > 0 then
        modal.buf = unicode.sub(modal.buf, 1, unicode.len(modal.buf) - 1)
        drawModal()
      end
    elseif char >= 32 and char ~= 127 then
      modal.buf = modal.buf .. unicode.char(char)
      drawModal()
    end
  elseif modal.kind == "SETTINGS" then
    if code == 200 then
      modal.sel = math.max(1, (modal.sel or 1) - 1)
      drawModal()
    elseif code == 208 then
      modal.sel = math.min(#modal.fields, (modal.sel or 1) + 1)
      drawModal()
    elseif code == 203 or code == 205 then
      local f = modal.fields[modal.sel or 1]
      local dir = (code == 205) and 1 or -1
      cfg[f.key] = math.max(f.min, cfg[f.key] + dir * f.step)
      drawModal()
    elseif code == 28 then
      saveData()
      modal = nil
      dirtyFull = true
    end
  end
end

local function handleModalTouch(x, y)
  local b = modal.box
  if not b then return end

  if modal.kind == "PROMPT" then
    if x < b.mx or x >= b.mx + b.mw or y < b.my or y >= b.my + b.mh then
      modal = nil; dirtyFull = true; return
    end
    if y == b.my + 5 then
      if x >= b.mx + 2 and x <= b.mx + 9 then
        local cb = modal.onConfirm
        local val = modal.buf
        modal = nil; dirtyFull = true
        if cb then cb(val) end
      elseif x >= b.mx + 12 and x <= b.mx + 23 then
        modal = nil; dirtyFull = true
      end
    end
  elseif modal.kind == "SETTINGS" then
    if x < b.mx or x >= b.mx + b.mw or y < b.my or y >= b.my + b.mh then
      saveData(); modal = nil; dirtyFull = true; return
    end
    if y == b.my + b.mh - 2 and x >= b.mx + b.mw - 23 and x <= b.mx + b.mw - 1 then
      saveData(); modal = nil; dirtyFull = true; return
    end
    local idx = y - (b.my + 2)
    if idx >= 1 and idx <= #modal.fields then
      modal.sel = idx
      local f = modal.fields[idx]
      if x >= b.mx + 37 and x <= b.mx + 41 then
        cfg[f.key] = math.max(f.min, cfg[f.key] - f.step)
      elseif x >= b.mx + 46 and x <= b.mx + 50 then
        cfg[f.key] = cfg[f.key] + f.step
      end
      drawModal()
    end
  end
end

local function triggerAction(id)
  local rows = math.max(1, LIST_H - 1)
  if id == "TO_ITEMS" then
    viewMode = "ITEMS"
    activeTab = "ВСЕ"
    scroll = 1
    dirtyTabs = true; dirtyList = true; dirtyBtns = true
  elseif id == "TO_MON" then
    viewMode = "MONITOR"
    activeTab = "АКТИВ"
    scroll = 1
    dirtyTabs = true; dirtyList = true; dirtyBtns = true
  elseif id == "PAGE_PREV" then
    scroll = math.max(1, scroll - rows)
    dirtyList = true
  elseif id == "PAGE_NEXT" then
    scroll = scroll + rows
    dirtyList = true
  elseif id == "ADD_SLOT" then
    addFromSlot1()
  elseif id == "ADD_ID" then
    addById()
  elseif selectedIdx and items[selectedIdx] then
    local it = items[selectedIdx]
    if id == "EDIT_NAME" then
      openPrompt("ИЗМЕНИТЬ НАЗВАНИЕ", "Новое название (" .. trunc(it.name, 26) .. "):", it.label, function(nVal)
        local lbl = cleanLabel(nVal):match("^%s*(.-)%s*$")
        if lbl and lbl ~= "" then
          it.label = lbl
          it.customLabel = true
          saveData()
          logMsg("Имя: " .. trunc(it.label, 24), "ACC")
          dirtyList = true
        end
      end)
    elseif id == "EDIT_TGT" then
      openPrompt("ИЗМЕНИТЬ ЦЕЛЬ", "Новый лимит (Target) для " .. trunc(it.label, 22) .. ":", tostring(it.target), function(tVal)
        local t = tonumber(tVal)
        if t and t >= 1 then
          it.target = math.floor(t)
          it.nextCheck = 0
          saveData()
          logMsg("Цель: " .. it.target .. "x " .. trunc(it.label, 20), "ACC")
          dirtyList = true; dirtyTabs = true
        end
      end)
    elseif id == "EDIT_BAT" then
      openPrompt("ИЗМЕНИТЬ ПАЧКУ (BATCH)", "Размер пачки для " .. trunc(it.label, 22) .. ":", tostring(it.batch), function(bVal)
        local b = tonumber(bVal)
        if b and b >= 1 then
          it.batch = math.floor(b)
          it.nextCheck = 0
          saveData()
          logMsg("Пачка: " .. it.batch .. "x " .. trunc(it.label, 20), "ACC")
          dirtyList = true
        end
      end)
    elseif id == "CRAFT_1" then
      if ae or connectAE() then
        refreshPowerAndCpus()
        local freeCpus = {}
        for _, c in ipairs(aeCpus) do
          if not c.busy and c.rawName then freeCpus[#freeCpus + 1] = c.rawName end
        end
        it.nextCheck = 0
        it.warned = false
        it.fallbackChecked = false
        dispatchCraft(it, it.batch, freeCpus)
      end
    elseif id == "PAUSE" then
      it.paused = not it.paused
      saveData()
      dirtyList = true; dirtyTabs = true
      logMsg((it.paused and "Пауза: " or "Возобновлен: ") .. trunc(it.label, 22), it.paused and "WARN" or "OK")
    elseif id == "PRIO" then
      it.prio = ((it.prio or 2) % 3) + 1
      saveData()
      dirtyList = true
    elseif id == "DEL" then
      logMsg("Удален: " .. trunc(it.label, 24), "ERR")
      table.remove(items, selectedIdx)
      selectedIdx = nil
      saveData()
      dirtyList = true; dirtyTabs = true; dirtyBtns = true
    end
  end
end

local function handleTouch(x, y)
  if modal then handleModalTouch(x, y); return end

  if y >= 1 and y <= HEADER_H then
    for _, hr in ipairs(hdrRegions) do
      if x >= hr.x1 and x <= hr.x2 then
        if hr.id == "REFRESH" then
          if ae or connectAE() then
            refreshPowerAndCpus()
            for _, it in ipairs(items) do
              it.warned = false
              it.fallbackChecked = false
              it.qtyDiagLogged = false
              it.nextCheck = 0
              scanOneItem(it)
            end
            logMsg("Данные МЭ обновлены (Своб: " .. freeRamPct() .. "%)", "ACC")
            dirtyList = true; dirtyHeader = true; dirtyTabs = true
          end
        elseif hr.id == "TOGGLE" then
          running = not running
          if running then lastCraftTime = 0 end
          saveData()
          logMsg(running and "АВТОКРАФТ ЗАПУЩЕН" or "АВТОКРАФТ ОСТАНОВЛЕН", running and "OK" or "WARN")
          dirtyHeader = true; dirtyList = true; dirtyTabs = true
        elseif hr.id == "SETTINGS" then
          modal = { kind = "SETTINGS", sel = 1 }
          drawModal()
        elseif hr.id == "EXIT" then
          quitRequested = true
        end
        return
      end
    end
    return
  end

  if y == TAB_Y then
    for _, r in ipairs(tabRegions) do
      if x >= r.x1 and x <= r.x2 then
        if r.tab then
          activeTab = r.tab; scroll = 1; dirtyTabs = true; dirtyList = true
        elseif r.action == "SORT" then
          sortMode = (sortMode == "ПРИОР" and "%") or (sortMode == "%" and "ИМЯ") or "ПРИОР"
          dirtyTabs = true; dirtyList = true
        elseif r.action == "SEARCH" then
          openPrompt("ПОИСК", "Название предмета (пусто = сброс):", searchQuery, function(q)
            searchQuery = q or ""
            scroll = 1
            dirtyTabs = true; dirtyList = true
          end)
        end
        return
      end
    end
  end

  if HAS_SIDEBAR and selectedIdx and items[selectedIdx] then
    for _, sr in ipairs(sideRegions) do
      if y == sr.y and x >= sr.x1 and x <= sr.x2 then
        local it = items[selectedIdx]
        if sr.id == "TGT_UP" then
          it.target = math.max(1, math.floor(it.target * 1.5))
        elseif sr.id == "TGT_DN" then
          it.target = math.max(1, math.floor(it.target * 0.75))
        elseif sr.id == "BAT_UP" then
          it.batch = math.max(1, it.batch * 2)
        elseif sr.id == "BAT_DN" then
          it.batch = math.max(1, math.floor(it.batch / 2))
        end
        saveData(); dirtyList = true; dirtyTabs = true
        return
      end
    end
  end

  if activeTab ~= "ЦП" and x <= MAIN_W and y > LIST_Y and y < LIST_Y + LIST_H then
    local filtered = getFilteredIndices()
    local fIdx = scroll + (y - LIST_Y) - 1
    if filtered[fIdx] then
      selectedIdx = filtered[fIdx]
    else
      selectedIdx = nil
    end
    dirtyList = true
    return
  end

  for _, b in ipairs(btnRegions) do
    if x >= b.x1 and x <= b.x2 and y >= b.y1 and y <= b.y2 then
      triggerAction(b.id)
      return
    end
  end
end

-------------------- ГЛАВНЫЙ ЦИКЛ --------------------
local function main()
  term.clear()
  loadData()
  connectAE()
  logMsg("HYPERION ЗАПУЩЕН (" .. aeKind .. ", Своб.ОЗУ " .. freeRamPct() .. "%)", "ACC")
  renderUI(true)

  if ae then
    refreshPowerAndCpus()
    renderUI(true)
  end

  while not quitRequested do
    renderUI(false)

    local ev, _, a, b, c = event.pull(0.1)

    if ev == "touch" then
      forceRender = true
      handleTouch(a, b)
    elseif ev == "scroll" and not modal then
      forceRender = true
      scroll = math.max(1, scroll - c * 2)
      dirtyList = true
    elseif ev == "key_down" then
      forceRender = true
      if modal then
        handleModalKey(a, b)
      else
        if b == 200 then
          scroll = math.max(1, scroll - 1); dirtyList = true
        elseif b == 208 then
          scroll = scroll + 1; dirtyList = true
        elseif b == 201 then
          scroll = math.max(1, scroll - (LIST_H - 2)); dirtyList = true
        elseif b == 209 then
          scroll = scroll + (LIST_H - 2); dirtyList = true
        elseif b == 53 then
          openPrompt("ПОИСК", "Название предмета (пусто = сброс):", searchQuery, function(q)
            searchQuery = q or ""; scroll = 1; dirtyTabs = true; dirtyList = true
          end)
        elseif b == 28 then
          running = not running
          if running then lastCraftTime = 0 end
          saveData()
          logMsg(running and "АВТОКРАФТ ЗАПУЩЕН" or "АВТОКРАФТ ОСТАНОВЛЕН", running and "OK" or "WARN")
          dirtyHeader = true; dirtyList = true; dirtyTabs = true
        end
      end
    elseif ev == "clipboard" and modal and modal.kind == "PROMPT" then
      modal.buf = modal.buf .. tostring(a or "")
      drawModal()
    elseif ev == "interrupted" then
      quitRequested = true
    end

    if quitRequested then break end

    local now = computer.uptime()

    if now - lastStatTime >= 3.0 then
      refreshPowerAndCpus()
      lastStatTime = now
    end

    if #items > 0 then
      local stepDelay = math.max(0.35, cfg.scanInterval / #items)
      if now - lastScanStep >= stepDelay then
        if scanIdx > #items then scanIdx = 1 end
        scanOneItem(items[scanIdx])
        scanIdx = scanIdx + 1
        lastScanStep = now
      end
    end

    if running and (now - lastCraftTime >= cfg.craftInterval) then
      processCraft()
      lastCraftTime = now
    end
  end

  saveData()
  gpu.setBackground(0x000000)
  gpu.setForeground(0xFFFFFF)
  term.clear()
end

local ok, err = xpcall(main, debug.traceback)
if not ok then
  gpu.setBackground(0x000000)
  gpu.setForeground(0xFF4D6D)
  term.clear()
  io.stderr:write("ОШИБКА HYPERION:\n" .. tostring(err) .. "\n")
end
